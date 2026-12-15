import AppKit
import Testing

@testable import AgentWorkspace

@MainActor
struct ReviewControllerTests {
    private func compare(
        _ review: ReviewController, _ fixture: GitFixture, task: WorkspaceTask = .explore, base: String = "main"
    ) async throws {
        await review.open(task)
        await review.inspect(.folder(fixture.repository), visit: review.visit)
        let branch = try #require(review.target?.bases.first { $0.name == base })
        await review.compare(branch, visit: review.visit)
        try #require(review.snapshot != nil)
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
        await reopened.open(.explore)
        #expect(reopened.snapshot == nil && reopened.report == nil)
        let saved = try #require(reopened.document?.drafts.first)
        reopened.recover(saved.id, visit: reopened.visit)
        #expect(reopened.draft?.body == body && reopened.scope == nil)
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
        await review.open(.investigate)
        await refresh.value
        #expect(review.snapshot == nil && review.task == .investigate)
        #expect(!review.edit(.title, text: "Late title", visit: visit))
        try await compare(review, fixture, task: .investigate)
        #expect(review.draft?.title == "")
        try await compare(review, fixture, base: "other")
        #expect(review.draft?.title == "")
        let managed = try await fixture.create()
        await review.inspect(.managed(managed), visit: review.visit)
        let base = try #require(review.target?.bases.first { $0.name == "main" })
        await review.compare(base, visit: review.visit)
        #expect(review.draft?.title == "")
        review.edit(.title, text: "Worktree only", visit: review.visit)
        try await compare(review, fixture)
        #expect(review.draft?.title == "First comparison")
        let store = ReviewStore(support: git.store)
        var saved = try store.open(.explore)
        saved.drafts[0].title = "Other writer"
        _ = try store.save(saved)
        review.edit(.title, text: "Unsaved here", visit: review.visit)
        #expect(!(await review.flush()))
        await review.open(.investigate)
        #expect(review.dirty && review.saveProblem != nil)
        #expect(review.document?.drafts.first?.title == "Unsaved here")
        #expect(try store.open(.explore).drafts.first?.title == "Other writer")
        await review.open(.explore, discard: true)
        #expect(!review.dirty && review.document?.drafts.first?.title == "Other writer")
    }
}
