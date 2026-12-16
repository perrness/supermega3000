import SwiftUI
import Testing

@testable import AgentWorkspace

@MainActor
struct ReviewControllerTests {
    private func compare(
        _ review: ReviewController, _ fixture: GitFixture, task: WorkspaceTask = .explore
    ) async throws {
        let repository = try LocalRepository(path: fixture.repository.path)
        await review.open(ReviewContext(task: task, repository: repository))
        try #require(review.snapshot != nil)
    }

    @Test func opensTheSelectedSessionAgainstMainAndCopiesOnlyCurrentLines() async throws {
        let fixture = try GitFixture()
        try fixture.git("branch", "release")
        let tree = try await fixture.create(base: "release")
        let session = WorkspaceSession(
            id: UUID(), task: tree.task, program: .codex, directory: tree.url, worktreeID: tree.id)
        let context = ReviewContext(task: tree.task, repository: tree.repository, managed: tree, session: session)
        let missing = ReviewContext(task: tree.task, repository: tree.repository, session: session)
        #expect(missing.checkout == nil)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let review = ReviewController(
            git: ReviewGit(store: WorkspaceStore(location: fixture.support)), pasteboard: board)
        let path = tree.url.appendingPathComponent("tracked")
        try Data("base\nfirst\n\tsecond\n".utf8).write(to: path)
        await review.open(context)
        #expect(review.snapshot?.base.name == "main")
        #expect(review.snapshot?.target.branch == tree.branch)
        let token = review.visit
        let file = try #require(review.browser.current)
        let patch = try #require(await review.patch(file, visit: token))
        let rows = IndexSet(integersIn: 2...3)
        #expect(review.copyLines(rows, in: patch.changes, file: file, visit: token))
        let copied = "tracked:2-3 (working tree)\n```\nfirst\n\tsecond\n```"
        #expect(board.string(forType: .string) == copied)
        review.leave()
        try Data("base\nlatest\n".utf8).write(to: path)
        try fixture.git("commit", "-qam", "agent work", at: tree.url)
        await review.open(context)
        let current = try #require(review.browser.current)
        #expect(current.group == .branch && current.stats?.added == 1)
        #expect(await review.patch(current, visit: review.visit)?.changes.lines.last?.text == "latest")
        #expect(!review.copyLines(rows, in: patch.changes, file: file, visit: token))
        #expect(board.string(forType: .string) == copied)
        try fixture.git("branch", "-m", "main", "alternative")
        await review.open(context)
        #expect(review.snapshot == nil && review.stale?.contains("local main") == true)
    }

    @Test func additionalRepositoriesKeepIdenticalPathsAndEvidenceSeparate() async throws {
        let primary = try GitFixture()
        let other = try GitFixture()
        let repo = try LocalRepository(path: primary.repository.path)
        let task = WorkspaceTask(repository: repo)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let review = ReviewController(
            git: ReviewGit(store: WorkspaceStore(location: primary.support)), pasteboard: board)
        try Data("session edit\n".utf8).write(to: primary.repository.appendingPathComponent("tracked"))
        try other.git("switch", "-qc", "api-work")
        let file = other.repository.appendingPathComponent("tracked")
        try Data("committed\n".utf8).write(to: file)
        try other.git("commit", "-qam", "API change")
        try Data("staged\n".utf8).write(to: file)
        try other.git("add", "tracked")
        try Data("on disk\n".utf8).write(to: file)
        try Data("new\n".utf8).write(to: other.repository.appendingPathComponent("new"))

        await review.open(ReviewContext(task: task, repository: repo))
        let scope = try #require(review.scope)
        let visit = review.visit
        review.edit(.title, text: "Session PR", visit: visit)
        await review.addRepositories([primary.repository, other.repository, other.repository], visit: visit)
        #expect(review.comparisons.map(\.id) == [repo.path, other.repository.path])
        #expect(review.snapshot?.target.checkout.repository == repo && review.browser.fileCount == 3)
        let extra = try #require(review.selectedComparison?.snapshot)
        #expect(extra.target.branch == "api-work" && extra.base.name == "main")
        #expect(extra.files.map(\.group) == [.branch, .staged, .unstaged, .untracked])
        let local = try #require(extra.files.first { $0.group == .unstaged })
        review.browser.selection = local.id
        let patch = try #require(await review.patch(local, visit: visit))
        let selected = IndexSet(integer: try #require(patch.changes.lines.firstIndex { $0.new == 1 }))
        #expect(review.copyLines(selected, in: patch.changes, file: local, visit: visit))
        let copied = "Repository: \(other.repository.path) (api-work)\ntracked:1 (working tree)\n```\non disk\n```"
        #expect(board.string(forType: .string) == copied)

        try Data("updated\n".utf8).write(to: file)
        await review.checkForChanges(visit: visit)
        #expect(review.selectedComparison?.problem != nil && review.scope == scope)
        #expect(!review.copyLines(selected, in: patch.changes, file: local, visit: visit))
        await review.refresh(visit: visit)
        let latest = try #require(review.browser.current)
        #expect(review.browser.root == other.repository.path && latest.group == .unstaged)
        #expect(await review.patch(latest, visit: visit)?.changes.lines.last?.text == "updated")
        #expect(review.draft?.title == "Session PR" && review.scope == scope)
        review.removeRepository(other.repository.path, visit: visit)
        #expect(review.browser.root == repo.path && review.browser.fileCount == 1)
        #expect(!review.copyLines(selected, in: patch.changes, file: local, visit: visit))
        #expect(board.string(forType: .string) == copied)
        #expect(await review.flush())
    }

    @Test func addedWorktreesReopenOnlyInTheirSessionAndOneUnavailableRepoDoesNotBlockTheOthers() async throws {
        let fixture = try GitFixture()
        let other = try GitFixture()
        try other.git("branch", "-m", "main", "not-main")
        let tree = try await fixture.create()
        let source = tree.url.appendingPathComponent("new")
        try Data("first\n".utf8).write(to: source)
        let repo = tree.repository
        let task = WorkspaceTask(repository: repo)
        func session() -> ReviewContext {
            let pane = WorkspaceSession(id: UUID(), task: task, program: .copilot, directory: repo.url, worktreeID: nil)
            return ReviewContext(task: task, repository: repo, session: pane)
        }
        let original = session()
        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        await review.open(original)
        #expect(review.comparisons.count == 1 && review.browser.current == nil)
        let token = review.visit
        await review.addRepositories([other.repository, tree.url], visit: token)
        #expect(review.comparisons.count == 3)
        #expect(review.comparisons.first { $0.id == other.repository.path }?.problem?.contains("local main") == true)
        #expect(review.selectedComparison?.checkout.managed == tree && review.scope != nil)
        review.leave()
        try Data("second\n".utf8).write(to: source)
        await review.open(session())
        await review.addRepositories([tree.url], visit: token)
        #expect(review.comparisons.count == 1 && review.browser.current == nil)
        await review.open(original)
        let current = try #require(review.browser.current)
        #expect(await review.patch(current, visit: review.visit)?.changes.lines.last?.text == "second")
        review.removeRepository(repo.path, visit: review.visit)
        review.removeRepository(other.repository.path, visit: review.visit)
        await review.open(original)
        #expect(review.comparisons.map(\.id) == [repo.path, tree.path])
    }

    @Test func openingReviewDisplaysTheFirstFileAndStandardCopyIncludesItsLineRange() async throws {
        _ = NSApplication.shared
        let fixture = try GitFixture()
        let repository = try LocalRepository(path: fixture.repository.path)
        let contents = (1...5000).map { "let value\($0) = \($0)\n" }.joined()
        try Data(contents.utf8).write(to: repository.url.appendingPathComponent("Values.swift"))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let controller = ReviewController(
            git: ReviewGit(store: WorkspaceStore(location: fixture.support)), pasteboard: board)
        let context = ReviewContext(task: WorkspaceTask(repository: repository), repository: repository)
        let host = NSHostingView(
            rootView: ReviewView(controller: controller, context: context, area: .constant(.changes)))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 840, height: 620),
            styleMask: [.resizable, .titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        func codeTable(_ view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            for child in view.subviews {
                if let table = codeTable(child) { return table }
            }
            return nil
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while codeTable(host) == nil, ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        let table = try #require(codeTable(host), "\(controller.error ?? "No code table")")
        table.scrollRowToVisible(5000)
        let code = try #require(table.view(atColumn: 1, row: 5000, makeIfNecessary: true) as? NSTextField)
        #expect(code.stringValue == "let value5000 = 5000")
        table.selectRowIndexes(IndexSet(integersIn: 4999...5000), byExtendingSelection: false)
        try #require(window.makeFirstResponder(table))
        #expect(window.firstResponder?.tryToPerform(#selector(NSText.copy(_:)), with: nil) == true)
        #expect(
            board.string(forType: .string) == """
                Values.swift:4999-5000 (working tree)
                ```
                let value4999 = 4999
                let value5000 = 5000
                ```
                """)
    }

    private func addLocal(_ review: ReviewController) throws -> ReviewCriterion {
        review.addCriterion(visit: review.visit)
        let id = try #require(review.criteria.first?.id)
        review.edit(.local(id), text: "Can resume offline", visit: review.visit)
        let item = try #require(review.criteria.first)
        review.edit(.note(item), text: "Reopened twice without a connection", visit: review.visit)
        return item
    }

    @Test func exactCopyRejectsLateChangesAndReopenRetainsOnlyHistoricalDecisions() async throws {
        let fixture = try GitFixture()
        let support = WorkspaceStore(location: fixture.support)
        let git = ReviewGit(store: support)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("original", forType: .string)
        let review = ReviewController(git: git, pasteboard: board)
        let file = fixture.repository.appendingPathComponent("tracked")
        try Data("local one\n".utf8).write(to: file)
        try await compare(review, fixture)
        let item = try addLocal(review)
        let report = fixture.root.appendingPathComponent("test.xml")
        try Data("<testsuite tests='1'><testcase name='PRIVATE_CASE'/></testsuite>".utf8).write(to: report)
        let token = review.visit
        await review.importReport(report, visit: token)
        #expect(review.report?.results.counts.tests == 1)
        #expect(review.draft?.assessment(item).effective(in: review.scope) == .unverified)
        await review.assess(item, as: .met, visit: token)
        #expect(review.draft?.assessment(item).effective(in: review.scope) == .met)
        let body = "## Scope\n\nManual *source* <tag> & literal\n"
        review.edit(.title, text: "Resume offline", visit: token)
        review.edit(.body, text: body, visit: token)
        await review.prepare(visit: token)
        let preview = try #require(review.preview)
        #expect(board.string(forType: .string) == "original")
        await review.copy(title: false, previewID: preview.id, visit: token)
        #expect(board.string(forType: .string)?.utf8.elementsEqual(body.utf8) == true)
        try Data("local two\n".utf8).write(to: file)
        await review.copy(title: true, previewID: preview.id, visit: token)
        #expect(board.string(forType: .string) == body)
        #expect(review.stale != nil && review.preview == nil && review.reportProblem != nil)
        await review.refresh(visit: token)
        #expect(review.stale == nil && review.reportProblem != nil && review.draft?.body == body)
        await review.importReport(nil, visit: token)
        #expect(review.draft?.assessment(item).effective(in: review.scope) == .unverified)
        await review.assess(item, as: .manual, visit: token)
        review.leave()
        #expect(await review.flush())

        let reopened = ReviewController(git: git, pasteboard: board)
        await reopened.open(ReviewContext(task: .explore))
        #expect(reopened.snapshot == nil && reopened.report == nil)
        let saved = try #require(reopened.document?.drafts.first)
        #expect(saved.body == body && reopened.scope == nil)
        try await compare(reopened, fixture)
        let assessment = try #require(reopened.draft?.assessment(item))
        #expect(assessment.decision == .manual && assessment.effective(in: reopened.scope) == .unverified)
        #expect(assessment.note.contains("Reopened") && reopened.draft?.title == "Resume offline")
        let json = try String(
            contentsOf: fixture.support.appendingPathComponent("Reviews-v1/LOCAL-01.json"), encoding: .utf8)
        #expect(!json.contains("PRIVATE_CASE") && !json.contains("test.xml") && !json.contains("local one"))
    }

    @Test func lostReportAndChangedIndexInvalidateEvenWithoutHeadOrWorkingEdits() async throws {
        let fixture = try GitFixture()
        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        let file = fixture.repository.appendingPathComponent("tracked")
        try Data("unstaged".utf8).write(to: file)
        try await compare(review, fixture)
        let report = fixture.root.appendingPathComponent("test.xml")
        try Data("<testsuite tests='1'><testcase name='good'/></testsuite>".utf8).write(to: report)
        await review.importReport(report, visit: review.visit)
        let item = try addLocal(review)
        await review.assess(item, as: .met, visit: review.visit)
        #expect(review.draft?.assessment(item).effective(in: review.scope) == .met)
        try FileManager.default.removeItem(at: report)
        await review.checkForChanges(visit: review.visit)
        #expect(review.reportProblem != nil && review.scope == nil)
        await review.importReport(nil, visit: review.visit)
        #expect(review.draft?.assessment(item).effective(in: review.scope) == .unverified)
        try fixture.git("add", "--", "tracked")
        await review.prepare(visit: review.visit)
        #expect(review.stale != nil && review.preview == nil)
        await review.flush()
    }

    @Test func criterionAndNoteEditsCannotInheritADecision() async throws {
        let fixture = try GitFixture()
        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        try await compare(review, fixture)
        let item = try addLocal(review)
        await review.assess(item, as: .met, visit: review.visit)
        #expect(review.draft?.assessment(item).effective(in: review.scope) == .met)
        review.edit(.note(item), text: "Needs another try", visit: review.visit)
        #expect(review.draft?.assessment(item).effective(in: review.scope) == .unverified)
        await review.assess(item, as: .failed, visit: review.visit)
        #expect(review.draft?.assessment(item).effective(in: review.scope) == .failed)
        review.edit(.local(item.id), text: "Resume a second task", visit: review.visit)
        await review.assess(item, as: .met, visit: review.visit)
        let edited = try #require(review.criteria.first)
        #expect(review.draft?.assessment(edited).effective(in: review.scope) == .unverified)
        #expect(review.draft?.assessment(edited).note == "Needs another try")
        await review.flush()
    }

    @Test func mappedCriteriaStaySeparateFromInlineTextAndNeverSilentlyTruncate() {
        let field = CriteriaField.mapped("customfield_42")
        let text = "First\n\nSecond"
        let details = JiraDetails(
            description: JiraText(String(repeating: "x", count: 33 * 1024)), criteria: JiraText(text))
        let issue = ReviewIssue(field: field, details: details)
        #expect(issue.description == nil && issue.criteria.map(\.text) == ["First", "Second"])
        #expect(ReviewIssue(field: .ambiguous, details: details).criteria.isEmpty)
        let oversized = ReviewIssue(
            field: field,
            details: JiraDetails(
                description: JiraText("Inline"), criteria: JiraText(String(repeating: "Check\n", count: 65)))
        )
        #expect(oversized.criteriaProblem != nil && oversized.criteria.isEmpty && oversized.description == "Inline")
    }

    @Test func forgedVerificationCannotDecideAndSelectedVersionsExpireIndependentlyOfWorkflowSelection() async throws {
        let fixture = try GitFixture()
        let support = WorkspaceStore(location: fixture.support)
        let store = WorkflowStore(support: support)
        let definition = try #require(try store.library().definitions.first { $0.id == "structured" })
        var doc = try store.save(store.open(.explore), change: .start(definition))
        for name in ["investigation", "plan", "implementation", "verification"] {
            try doc.run?.edit(.output(name), text: "PRIVATE_RESULT: all tests passed")
            doc = try store.save(doc, change: .stage(.submit))
            if name == "plan" { doc = try store.save(doc, change: .stage(.approve)) }
            if name != "verification" { doc = try store.save(doc, change: .stage(.advance)) }
        }
        let first = try #require(doc.run)
        doc = try store.save(doc, change: .start(definition))
        let review = ReviewController(git: ReviewGit(store: support))
        try await compare(review, fixture)
        #expect(review.workflow == nil && review.criteria.isEmpty)
        let selection = try #require(review.versions.first { $0.id == first.id })
        await review.selectWorkflow(selection, visit: review.visit)
        let plan = try #require(review.workflow?.run.accepted[1])
        #expect(plan.approval != nil && plan.result("plan") != nil)
        #expect(review.workflow?.run.current.result("verification")?.contains("all tests passed") == true)
        let criterion = try #require(review.criteria.last)
        #expect(review.report == nil && review.draft?.assessment(criterion).effective(in: review.scope) == .unverified)
        #expect(review.draft?.body.contains("PRIVATE_RESULT") == false)
        review.edit(.note(criterion), text: "Check hardware", visit: review.visit)
        await review.assess(criterion, as: .manual, visit: review.visit)
        #expect(review.draft?.assessment(criterion).effective(in: review.scope) == .manual)
        #expect(try store.open(.explore).revision == doc.revision)
        #expect(try store.open(.explore).run?.id == doc.run?.id)
        let artifact = try #require(plan.artifacts["plan"])
        let url = fixture.support.appendingPathComponent("Workflow Runs/LOCAL-01")
            .appendingPathComponent(artifact.filename(attempt: plan.id, name: "plan"))
        let bytes = try Data(contentsOf: url)
        try Data("replaced".utf8).write(to: url)
        await review.checkForChanges(visit: review.visit)
        #expect(review.workflow?.run.unavailable?.id == plan.id && review.scope == nil)
        try bytes.write(to: url)
        doc = try store.save(doc, change: .select(first.id))
        doc = try store.save(doc, change: .stage(.retry))
        await review.refresh(visit: review.visit)
        #expect(review.workflowProblem != nil && review.workflow == nil)
        let next = try #require(review.versions.first { $0.id == first.id })
        #expect(next.attempt != selection.attempt)
        await review.selectWorkflow(next, visit: review.visit)
        let nextItem = try #require(review.criteria.last)
        #expect(nextItem.id != criterion.id && review.workflow?.run.current.state == .editing)
        #expect(review.draft?.assessment(criterion).note == "Check hardware")
        #expect(review.draft?.assessment(nextItem).effective(in: review.scope) == .unverified)
        #expect(try store.open(.explore).revision == doc.revision)
        await review.flush()
    }

    @Test func lateRefreshCannotCrossTasksAndCompetingSavesPreserveUnsavedEdits() async throws {
        let fixture = try GitFixture()
        try fixture.git("branch", "other")
        let git = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let review = ReviewController(git: git)
        try await compare(review, fixture)
        let visit = review.visit
        review.edit(.title, text: "First comparison", visit: visit)
        let refresh = Task { await review.refresh(visit: visit) }
        await Task.yield()
        await review.open(ReviewContext(task: .investigate))
        await refresh.value
        #expect(review.snapshot == nil && review.task == .investigate)
        #expect(!review.edit(.title, text: "Late title", visit: visit))
        try await compare(review, fixture, task: .investigate)
        #expect(review.draft?.title == "")
        try fixture.git("switch", "-q", "other")
        try await compare(review, fixture)
        #expect(review.draft?.title == "")
        let managed = try await fixture.create()
        await review.open(ReviewContext(task: .explore, managed: managed))
        #expect(review.draft?.title == "")
        review.edit(.title, text: "Worktree only", visit: review.visit)
        try fixture.git("switch", "-q", "main")
        try await compare(review, fixture)
        #expect(review.draft?.title == "First comparison")
        let store = ReviewStore(support: git.store)
        var saved = try store.open(.explore)
        saved.drafts[0].title = "Other writer"
        _ = try store.save(saved)
        review.edit(.title, text: "Unsaved here", visit: review.visit)
        #expect(!(await review.flush()))
        await review.open(ReviewContext(task: .investigate))
        #expect(review.dirty && review.saveProblem != nil)
        #expect(review.document?.drafts.first?.title == "Unsaved here")
        #expect(try store.open(.explore).drafts.first?.title == "Other writer")
        await review.open(ReviewContext(task: .explore), discard: true)
        #expect(!review.dirty && review.document?.drafts.first?.title == "Other writer")
    }
}
