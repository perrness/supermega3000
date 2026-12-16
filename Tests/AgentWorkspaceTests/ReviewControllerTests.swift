import SwiftUI
import Testing

@testable import AgentWorkspace

@MainActor
struct ReviewControllerTests {
    private func load(_ review: ReviewController) async {
        await review.loadPreviews(visit: review.visit, request: review.browser.loadRequest)
    }

    @Test(arguments: [false, true])
    func openPageAutomaticallyClearsCommittedChangesAndReadsTheNextEdit(managed: Bool) async throws {
        _ = NSApplication.shared
        let fixture = try GitFixture()
        let tree = managed ? try await fixture.create() : nil
        if tree == nil { try fixture.git("switch", "-qc", "feature") }
        let repo = try LocalRepository(path: fixture.repository.path)
        let checkout = tree?.url ?? repo.url
        let context = ReviewContext(task: tree?.task ?? WorkspaceTask(repository: repo), repository: repo, managed: tree)
        let controller = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        let path = checkout.appendingPathComponent("tracked")
        try Data("first edit\n".utf8).write(to: path)
        let host = NSHostingView(rootView: ReviewView(controller: controller, context: context)
            .environment(\.scenePhase, .active))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 500),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        func waitForPage(_ updated: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while !updated(), ContinuousClock.now < deadline {
                window.layoutIfNeeded()
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
            }
            try #require(updated(), "\(controller.stale ?? "Review did not update")")
        }
        try await waitForPage { controller.browser.diff.matches("first edit").count == 1 }
        let visit = controller.visit
        try fixture.git("commit", "-qam", "feature work", at: checkout)
        try await waitForPage { controller.snapshot?.files.isEmpty == true && controller.browser.diff.count == 0 }
        try Data("second edit\n".utf8).write(to: path)
        try await waitForPage { controller.browser.diff.matches("second edit").count == 1 }
        #expect(controller.visit == visit && controller.browser.fileCount == 1)
        let lines = try #require(controller.browser.diff.sections.first?.display.lines)
        #expect(lines.suffix(2).map { $0.sign + $0.text } == ["-first edit", "+second edit"])

        // A partial commit changes only index/ref metadata, which is outside a linked worktree.
        try fixture.git("add", "tracked", at: checkout)
        try Data("third edit\n".utf8).write(to: path)
        try await waitForPage {
            controller.browser.diff.sections.map(\.file.group) == [.unstaged, .staged]
                && controller.browser.diff.matches("third edit").count == 1
        }
        try fixture.git("commit", "-qm", "only the staged edit", at: checkout)
        try await waitForPage {
            controller.browser.diff.sections.map(\.file.group) == [.unstaged]
                && controller.browser.diff.matches("third edit").count == 1
        }
        let remaining = try #require(controller.browser.diff.sections.first?.display.lines)
        #expect(remaining.suffix(2).map { $0.sign + $0.text } == ["-second edit", "+third edit"])
    }

    @Test func followsWorktreeCommitsWithoutMainAndDoesNotCopyStaleSelections() async throws {
        let fixture = try GitFixture()
        try fixture.git("branch", "-m", "main", "release")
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
        await load(review)
        #expect(review.snapshot?.target.branch == tree.branch)
        let token = review.visit
        let diff = review.browser.diff
        let rows = IndexSet(integersIn: 3...4)
        #expect(review.copyLines(rows, in: diff, visit: token))
        let copied = "tracked:2-3 (working tree)\n```\nfirst\n\tsecond\n```"
        #expect(board.string(forType: .string) == copied)
        #expect(review.selectionText(rows, in: diff, visit: token, includeCode: false) == "tracked:2-3 (working tree)")
        await review.checkForChanges(visit: token)
        #expect(review.browser.diff.id == diff.id)
        try fixture.git("add", "tracked", at: tree.url)
        await review.checkForChanges(visit: token)
        #expect(review.browser.current?.group == .staged)
        #expect(!review.copyLines(rows, in: diff, visit: token))

        try fixture.git("commit", "-qm", "agent work", at: tree.url)
        await review.checkForChanges(visit: token)
        #expect(review.snapshot?.files.isEmpty == true && review.stale == nil)
        #expect(review.browser.diff.count == 0 && review.browser.current == nil)
        try Data("base\nfirst\nthird\n".utf8).write(to: path)
        await review.checkForChanges(visit: token)
        await load(review)
        let next = review.browser.diff
        #expect(next.sections.count == 1 && next.sections.first?.file.group == .unstaged)
        #expect(next.sections.first?.display.lines.suffix(2).map(\.text) == ["\tsecond", "third"])
        let last = IndexSet(integersIn: (next.count - 2)..<next.count)
        #expect(review.selectionText(last, in: next, visit: token, includeCode: false)
            == "tracked:3 (index) → tracked:3 (working tree)")
        review.leave()
        await review.open(context)
        #expect(!review.copyLines(last, in: next, visit: token))
        #expect(board.string(forType: .string) == copied)
    }

    @Test func additionalRepositoriesKeepIdenticalPathsSeparateAndRecoverAfterTransientErrors() async throws {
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
        let visit = review.visit
        let primaryID = review.browser.selection
        await review.addRepositories([primary.repository, other.repository, other.repository], visit: visit)
        #expect(review.comparisons.map(\.id) == [repo.path, other.repository.path])
        #expect(review.snapshot?.target.checkout.repository == repo && review.browser.fileCount == 3)
        let extra = try #require(review.selectedComparison?.snapshot)
        #expect(extra.target.branch == "api-work")
        #expect(extra.files.map(\.group) == [.staged, .unstaged, .untracked])
        await load(review)
        let diff = review.browser.diff
        #expect(diff.sections.map(\.file.group) == [.unstaged, .unstaged, .staged, .untracked])
        let selected = IndexSet(integer: try #require(diff.matches("on disk").first))
        #expect(review.copyLines(selected, in: diff, visit: visit))
        let copied = "Repository: \(other.repository.path) (api-work)\ntracked:1 (working tree)\n```\non disk\n```"
        #expect(board.string(forType: .string) == copied)
        let references = review.selectionText(
            selected.union(IndexSet(integer: try #require(diff.matches("session edit").first))),
            in: diff, visit: visit, includeCode: false)
        #expect(references == "\(repo.path) (main) / tracked:1 (working tree), \(other.repository.path) (api-work) / tracked:1 (working tree)")

        try Data("updated\n".utf8).write(to: file)
        await review.checkForChanges(visit: visit)
        #expect(review.selectedComparison?.problem == nil && review.browser.root == other.repository.path)
        #expect(!review.copyLines(selected, in: diff, visit: visit))
        #expect(review.browser.current?.group == .unstaged && review.browser.matches.first?.file.id == primaryID)
        await load(review)
        #expect(review.browser.diff.matches("updated").count == 1)
        let lock = other.repository.appendingPathComponent(".git/index.lock")
        try Data().write(to: lock)
        await review.checkForChanges(visit: visit)
        #expect(review.comparisons.last?.problem != nil && review.browser.selection == primaryID)
        try FileManager.default.removeItem(at: lock)
        await review.checkForChanges(visit: visit)
        #expect(review.comparisons.last?.problem == nil && review.browser.fileCount == 3)
        review.removeRepository(other.repository.path, visit: visit)
        #expect(review.browser.root == repo.path && review.browser.fileCount == 1)
        #expect(board.string(forType: .string) == copied)
    }

    @Test func addedWorktreesAndLateReadsStayInTheirOwnSession() async throws {
        let fixture = try GitFixture()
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
        await review.addRepositories([tree.url], visit: token)
        #expect(review.comparisons.count == 2 && review.selectedComparison?.checkout.managed == tree)
        let refresh = Task { await review.checkForChanges(visit: token) }
        await Task.yield()
        let another = session()
        await review.open(another)
        await refresh.value
        try Data("second\n".utf8).write(to: source)
        await review.addRepositories([tree.url], visit: token)
        #expect(review.context == another && review.comparisons.count == 1 && review.browser.current == nil)
        await review.open(original)
        await load(review)
        #expect(review.browser.diff.matches("second").count == 1)
        review.removeRepository(repo.path, visit: review.visit)
        await review.open(original)
        #expect(review.comparisons.map(\.id) == [repo.path, tree.path])
    }

    @Test func continuousReviewNavigatesFilesAndCopiesTheRightLinesWithoutReplacingTheTable() async throws {
        _ = NSApplication.shared
        let fixture = try GitFixture()
        let repository = try LocalRepository(path: fixture.repository.path)
        let contents = (1...5000).map { "let value\($0) = \($0)\n" }.joined()
        try Data(contents.utf8).write(to: repository.url.appendingPathComponent("Values.swift"))
        try Data("second file\n".utf8).write(to: repository.url.appendingPathComponent("Z.txt"))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let controller = ReviewController(
            git: ReviewGit(store: WorkspaceStore(location: fixture.support)), pasteboard: board)
        let task = WorkspaceTask(repository: repository)
        let session = WorkspaceSession(id: UUID(), task: task, program: .codex, directory: repository.url, worktreeID: nil)
        let context = ReviewContext(task: task, repository: repository, session: session)
        var inserted: String?
        let chat = ReviewChat(sessionID: session.id) { text in
            inserted = text
            return true
        }
        let host = NSHostingView(rootView: ReviewView(controller: controller, context: context, chat: chat))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 620),
            styleMask: [.resizable, .titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        func codeTable(_ view: NSView) -> ReviewCodeTable.Table? {
            if let table = view as? ReviewCodeTable.Table { return table }
            for child in view.subviews {
                if let table = codeTable(child) { return table }
            }
            return nil
        }
        let deadline = ContinuousClock.now + .seconds(15)
        while codeTable(host)?.numberOfRows != 5005, ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        let table = try #require(codeTable(host), "\(controller.error ?? "No code table")")
        try #require(table.numberOfRows == 5005)
        #expect(controller.browser.diff.sections.map(\.header) == [0, 5002])
        #expect(table.numberOfColumns == 2 && table.floatsGroupRows)
        controller.browser.step(1)
        try await waitUntil { table.visibleRect.minY > 1000 }
        #expect(table === codeTable(host))
        #expect(table.visibleRect.intersects(table.rect(ofRow: 5004)))
        #expect(controller.browser.current?.name == "Z.txt")
        table.scroll(table.rect(ofRow: 200).origin)
        try await waitUntil { controller.browser.current?.name == "Values.swift" }
        #expect(table.visibleRect.minY > 1000)
        table.scroll(table.rect(ofRow: 5004).origin)
        try await waitUntil { controller.browser.current?.name == "Z.txt" }
        table.coordinator?.reveal(5001, selecting: true)
        #expect(table.selectedRow == 5001 && controller.browser.current?.name == "Values.swift")
        table.coordinator?.reveal(5003, selecting: false)
        #expect(table.selectedRow == -1 && controller.browser.current?.name == "Z.txt")
        let code = try #require(table.view(atColumn: 1, row: 5001, makeIfNecessary: true) as? NSTextField)
        #expect(code.stringValue == "let value5000 = 5000")
        table.selectRowIndexes(IndexSet(integersIn: 5000...5001), byExtendingSelection: false)
        try #require(window.makeFirstResponder(table))
        #expect(window.firstResponder?.tryToPerform(#selector(NSText.copy(_:)), with: nil) == true)
        let copied = "Values.swift:4999-5000 (working tree)\n```\nlet value4999 = 4999\nlet value5000 = 5000\n```"
        #expect(board.string(forType: .string) == copied)
        #expect(inserted == nil)
        table.selectRowIndexes(IndexSet(integer: 5004), byExtendingSelection: true)
        table.addToChat(nil)
        try await waitUntil { inserted != nil }
        #expect(inserted == "Values.swift:4999-5000 (working tree), Z.txt:1 (working tree)")
        #expect(board.string(forType: .string) == copied)
        controller.browser.jump(to: controller.browser.matches[0].file.id)
        try await waitUntil { table.visibleRect.minY == 0 }
        #expect(table.selectedRowIndexes.isEmpty)
    }
}
