import SwiftUI
import Testing

@testable import AgentWorkspace

@MainActor
struct ReviewControllerTests {
    @Test func selectedHealthCheckoutOnlyOverridesItsOriginatingSession() async throws {
        let fixture = try GitFixture()
        let repository = try LocalRepository(path: fixture.repository.path)
        let task = WorkspaceTask(repository: repository)
        func context() -> ReviewContext {
            let session = WorkspaceSession(
                id: UUID(), task: task, program: .codex, directory: fixture.repository,
                worktreeID: nil)
            return ReviewContext(task: task, repository: repository, session: session)
        }
        let originating = context()
        let later = context()
        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        var suggested = [UUID?]()
        await review.open(originating, selectedCheckoutContext: originating) { _ in
            suggested.append(originating.sessionID)
            return nil
        }
        #expect(suggested.isEmpty && review.primaryCheckout == originating.checkout)
        await review.open(later, selectedCheckoutContext: originating) { _ in
            suggested.append(later.sessionID)
            return nil
        }
        #expect(suggested == [later.sessionID])
    }

    private func load(_ review: ReviewController) async {
        await review.loadPreviews(visit: review.visit, request: review.browser.loadRequest)
    }

    @Test func branchModeIsScopedToOneCheckoutAndLosesStaleViewedState() async throws {
        let fixture = try GitFixture()
        let extra = try GitFixture()
        let repository = try LocalRepository(path: fixture.repository.path)
        let task = WorkspaceTask(repository: repository)
        let context = ReviewContext(task: task, repository: repository)
        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        try fixture.git("switch", "-qc", "feature")
        let path = fixture.repository.appendingPathComponent("tracked")
        try Data("topic\n".utf8).write(to: path)
        try fixture.git("commit", "-qam", "topic")
        try Data("local\n".utf8).write(to: path)
        try Data("extra\n".utf8).write(to: extra.repository.appendingPathComponent("extra"))
        await review.open(context)
        await review.addRepositories([extra.repository], visit: review.visit)
        let checkout = try #require(review.primaryCheckout)
        let local = try #require(review.snapshot?.files.first)
        let other = try #require(review.comparisons.last?.snapshot?.files.first)
        await review.setViewed(true, for: local.id, visit: review.visit)
        await review.setViewed(true, for: other.id, visit: review.visit)
        #expect(local.group == .unstaged && review.snapshot?.branch == nil)

        let request = ReviewBranchRequest(ref: Data("refs/heads/main".utf8))
        await review.chooseComparison(request, at: checkout, visit: review.visit)
        await load(review)
        let committed = try #require(review.snapshot?.files.first)
        #expect(committed.group == .committed)
        #expect(review.browser.current?.id == committed.id)
        #expect(review.browser.viewed == [other.id])
        #expect(review.selectedLineTotals == .ready(.init(added: 1, removed: 1), unavailable: 0))
        let diff = review.browser.diff
        let section = try #require(diff.sections.first { $0.file.id == committed.id })
        let reference = review.selectionText(
            IndexSet(integersIn: section.lines), in: diff, visit: review.visit, includeCode: false)
        let branch = try #require(review.snapshot?.branch)
        #expect(reference?.contains("commit " + branch.mergeBase) == true)
        #expect(reference?.contains("commit " + branch.head) == true)

        await review.setViewed(true, for: committed.id, visit: review.visit)
        await review.chooseComparison(nil, at: checkout, visit: review.visit)
        let restoredLocal = try #require(review.snapshot?.files.first)
        #expect(review.browser.viewed.contains(restoredLocal.id))
        review.leave()
        await review.open(context)
        #expect(review.snapshot?.branch == nil)
        let reopenedLocal = try #require(review.snapshot?.files.first)
        #expect(review.browser.viewed.contains(reopenedLocal.id))
        await review.chooseComparison(request, at: checkout, visit: review.visit)
        let reopenedBranch = try #require(review.snapshot?.files.first)
        let reopenedOther = try #require(review.comparisons.last?.snapshot?.files.first)
        #expect(review.browser.viewed == [reopenedBranch.id, reopenedOther.id])
        await load(review)
        let reopenedDiff = review.browser.diff
        let reopenedSection = try #require(reopenedDiff.sections.first { $0.file.id == reopenedBranch.id })
        #expect(!reopenedSection.lines.isEmpty)

        try fixture.git("branch", "-D", "main")
        await review.refresh(visit: review.visit)
        #expect(review.stale?.contains("unavailable locally") == true)
        #expect(review.browser.matches.map(\.file.id) == [reopenedOther.id])
        #expect(
            review.selectionText(
                IndexSet(integersIn: reopenedSection.lines), in: reopenedDiff, visit: review.visit,
                includeCode: true) == nil)
        await review.chooseComparison(nil, at: checkout, visit: review.visit)
        #expect(review.stale == nil && review.snapshot?.files.first?.group == .unstaged)
        let currentLocal = try #require(review.snapshot?.files.first)
        #expect(review.browser.viewed == [currentLocal.id, reopenedOther.id])
    }

    @Test func refreshInvalidatesPreviewsWhenUnreadableAndReadablePathsSwap() async throws {
        let fixture = try GitFixture()
        let repository = try LocalRepository(path: fixture.repository.path)
        let context = ReviewContext(task: WorkspaceTask(repository: repository), repository: repository)
        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        let first = fixture.repository.appendingPathComponent("first")
        let second = fixture.repository.appendingPathComponent("second")
        let temporary = fixture.root.appendingPathComponent("swap")
        try Data().write(to: first)
        let handle = try FileHandle(forWritingTo: first)
        try handle.truncate(atOffset: 16 * 1024 * 1024 + 1)
        try handle.close()
        try Data("small edit\n".utf8).write(to: second)
        await review.open(context)
        await load(review)
        let prior = try #require(review.snapshot)
        let oldPreview = try #require(review.browser.diff.sections.first { $0.file.name == "second" })
        #expect(oldPreview.display.lines.contains { $0.text == "small edit" })
        #expect(prior.files.first { $0.name == "first" }?.problem != nil)

        let manager = FileManager.default
        try manager.moveItem(at: first, to: temporary)
        try manager.moveItem(at: second, to: first)
        try manager.moveItem(at: temporary, to: second)
        await review.refresh(visit: review.visit)
        await load(review)
        let current = try #require(review.snapshot)
        #expect(current.digest != prior.digest)
        #expect(current.files.first { $0.name == "second" }?.problem != nil)
        let preview = try #require(review.browser.diff.sections.first { $0.file.name == "first" })
        #expect(preview.display.lines.contains { $0.text == "small edit" })
    }

    @Test func promotingMainFromAnIssueWorktreePreservesViewedStateAndRepositoryActions() async throws {
        let fixture = try GitFixture()
        let issue = WorkspaceTask(cloudID: UUID(), issueID: 42)
        let tree = try await fixture.create(issue)
        let task = tree.task
        let session = WorkspaceSession(
            id: UUID(), task: task, program: .codex, directory: tree.url, worktreeID: tree.id)
        let context = ReviewContext(task: task, repository: tree.repository, managed: tree, session: session)
        let manager = fixture.manager()
        let catalog = try await manager.catalog()
        let inventory = await manager.sessionBranches([session], in: catalog)
        let main = try #require(inventory.locations[session.id]?.checkouts.first { $0.id == fixture.repository.path })
        let git = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let review = ReviewController(git: git)
        try Data("main edit\n".utf8).write(to: fixture.repository.appendingPathComponent("tracked"))
        await review.open(context)
        await review.addRepositories([fixture.repository], visit: review.visit)
        let path = fixture.repository.path
        func mainFile() throws -> UUID {
            try #require(review.comparisons.first { $0.id == path }?.snapshot?.files.first?.id)
        }
        #expect(review.canRemoveRepository(path) && !review.canRemoveRepository(tree.path))
        #expect(main.checkout == (try git.checkout(at: fixture.repository)))
        await review.setViewed(true, for: try mainFile(), visit: review.visit)
        await review.chooseSessionCheckout(main, visit: review.visit)
        #expect(review.primaryCheckout == main.checkout && review.context == context)
        #expect(!review.canRemoveRepository(path) && !review.canRemoveRepository(tree.path))
        #expect(review.excludedRepositoryPaths == Set([path, tree.path]))
        #expect(review.browser.viewed.contains(try mainFile()))
        review.removeRepository(path, visit: review.visit)
        await review.addRepositories([tree.url, fixture.repository], visit: review.visit)
        #expect(review.comparisons.map(\.id) == [path])
        await review.setViewed(false, for: try mainFile(), visit: review.visit)
        await review.chooseSessionCheckout(nil, visit: review.visit)
        #expect(review.comparisons.map(\.id) == [tree.path, path])
        #expect(!review.browser.viewed.contains(try mainFile()))
        review.leave()
        await review.open(context)
        #expect(review.comparisons.map(\.id) == [tree.path, path])
        #expect(!review.browser.viewed.contains(try mainFile()))
    }

    @Test func initialChoiceFailureReadsLaunchAndRetainsAdditionalComparisons() async throws {
        let fixture = try GitFixture()
        let extra = try GitFixture()
        let sibling = fixture.root.appendingPathComponent("suggested")
        try fixture.git("worktree", "add", "-b", "feature/suggested", sibling.path)
        try Data("edit\n".utf8).write(to: fixture.repository.appendingPathComponent("launch-only.txt"))
        try Data("edit\n".utf8).write(to: sibling.appendingPathComponent("sibling-only.txt"))
        try Data("edit\n".utf8).write(to: extra.repository.appendingPathComponent("extra-only.txt"))
        let manager = fixture.manager()
        let catalog = try await manager.selectRepository(at: fixture.repository)
        let repository = try #require(catalog.activeRepository)
        let task = WorkspaceTask(repository: repository)
        let session = WorkspaceSession(
            id: UUID(), task: task, program: .codex, directory: repository.url, worktreeID: nil)
        let context = ReviewContext(task: task, repository: repository, session: session)
        let fresh = await manager.sessionBranches([session], in: catalog)
        let suggestion = try #require(fresh.locations[session.id]?.checkouts.first { $0.id == sibling.path })
        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        await review.open(context)
        await review.addRepositories([extra.repository], visit: review.visit)
        let originalExtra = try #require(review.comparisons.last?.snapshot?.files.first?.id)
        await review.setViewed(true, for: originalExtra, visit: review.visit)
        await review.open(context) { _ in suggestion }
        #expect(review.snapshot?.files.map(\.name) == ["sibling-only.txt"])
        #expect(review.comparisons.last?.snapshot?.files.map(\.name) == ["extra-only.txt"])
        #expect(review.browser.viewed.contains(try #require(review.comparisons.last?.snapshot?.files.first?.id)))

        try fixture.git("switch", "-c", "feature/changed", at: sibling)
        await review.open(context) { _ in suggestion }
        #expect(review.snapshot?.files.map(\.name) == ["launch-only.txt"])
        #expect(review.comparisons.last?.snapshot?.files.map(\.name) == ["extra-only.txt"])
        #expect(review.error?.contains("changed branches") == true)
        #expect(!review.busy)
        await review.open(ReviewContext(task: task, repository: repository)) { _ in
            Issue.record("A task review sampled session activity.")
            return suggestion
        }
        #expect(review.primaryCheckout?.path == repository.path)
    }

    @Test func aCancelledOpeningCannotReplaceANewerVisit() async throws {
        let fixture = try GitFixture()
        let repository = try LocalRepository(path: fixture.repository.path)
        let task = WorkspaceTask(repository: repository)
        let session = WorkspaceSession(
            id: UUID(), task: task, program: .codex, directory: repository.url, worktreeID: nil)
        let context = ReviewContext(task: task, repository: repository, session: session)
        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        var release: CheckedContinuation<Void, Never>?
        let opening = Task {
            await review.open(context) { current in
                await withCheckedContinuation { release = $0 }
                #expect(!current())
                return nil
            }
        }
        try await waitUntil { release != nil }
        #expect(review.busy && review.snapshot == nil)
        opening.cancel()
        let next = ReviewContext(task: task, repository: repository)
        await review.open(next)
        let visit = review.visit
        release?.resume()
        await opening.value
        #expect(review.context == next && review.visit == visit)
        #expect(review.snapshot?.target.checkout.path == repository.path && !review.busy && review.error == nil)
    }

    @Test(arguments: [false, true])
    func openPageAutomaticallyClearsCommittedChangesAndReadsTheNextEdit(managed: Bool) async throws {
        _ = NSApplication.shared
        let fixture = try GitFixture()
        let tree = managed ? try await fixture.create() : nil
        if tree == nil { try fixture.git("switch", "-qc", "feature") }
        let repo = try LocalRepository(path: fixture.repository.path)
        let checkout = tree?.url ?? repo.url
        let context = ReviewContext(
            task: tree?.task ?? WorkspaceTask(repository: repo), repository: repo, managed: tree)
        let controller = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        let path = checkout.appendingPathComponent("tracked")
        try Data("first edit\n".utf8).write(to: path)
        let host = NSHostingView(
            rootView: ReviewView(controller: controller, context: context)
                .environment(\.scenePhase, .active))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 500),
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
        #expect(controller.selectedLineTotals == .ready(.init(added: 1, removed: 1), unavailable: 0))
        let visit = controller.visit
        try fixture.git("commit", "-qam", "feature work", at: checkout)
        try await waitForPage { controller.snapshot?.files.isEmpty == true && controller.browser.diff.count == 0 }
        #expect(controller.selectedLineTotals == .ready(.init(added: 0, removed: 0), unavailable: 0))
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
        #expect(
            review.selectionText(last, in: next, visit: token, includeCode: false)
                == "tracked:3 (index) → tracked:3 (working tree)")
        review.leave()
        await review.open(context)
        #expect(!review.copyLines(last, in: next, visit: token))
        #expect(board.string(forType: .string) == copied)
    }

    @Test func viewedChangesFollowTheSessionAndReopenWhenEitherSideChanges() async throws {
        let fixture = try GitFixture()
        let repo = try LocalRepository(path: fixture.repository.path)
        let task = WorkspaceTask(repository: repo)
        let session = WorkspaceSession(id: UUID(), task: task, program: .shell, directory: repo.url, worktreeID: nil)
        let context = ReviewContext(task: task, repository: repo, session: session)
        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        let tracked = repo.url.appendingPathComponent("tracked")
        let extra = repo.url.appendingPathComponent("notes")
        try Data("staged\n".utf8).write(to: tracked)
        try fixture.git("add", "tracked")
        try Data("disk A\n".utf8).write(to: tracked)
        try Data("notes\n".utf8).write(to: extra)

        await review.open(context)
        await load(review)
        let original = review.browser.diff
        try #require(original.sections.count == 3)
        let totals = ReviewFileBrowser.LineTotals.ready(.init(added: 3, removed: 2), unavailable: 0)
        #expect(review.selectedLineTotals == totals)
        for section in original.sections { await review.setViewed(true, for: section.file.id, visit: review.visit) }
        review.browser.hideViewed = true
        await review.refresh(visit: review.visit)
        #expect(review.browser.viewedCount == 3 && review.browser.diff.count == 0)
        #expect(review.selectedLineTotals == totals)
        try Data("disk B\n".utf8).write(to: tracked)
        await review.checkForChanges(visit: review.visit)
        await load(review)
        #expect(review.browser.viewedCount == 2 && review.browser.changeCount == 3)
        #expect(review.browser.diff.matches("disk B").count == 1 && review.browser.current?.group == .unstaged)
        await review.setViewed(true, for: try #require(review.browser.selection), visit: review.visit)

        await review.open(ReviewContext(task: task, repository: repo))
        #expect(review.browser.viewedCount == 0)
        await review.open(context)
        #expect(review.browser.viewedCount == 3 && review.browser.diff.sections.allSatisfy(\.collapsed))
        #expect(review.browser.nextBatch == nil && review.browser.previews.isEmpty)
        review.browser.query = "notes"
        await load(review)
        #expect(review.selectedLineTotals == totals)
        #expect(review.browser.previews.isEmpty)
        review.leave()
        // Change just the index while away, leaving the same bytes on disk.
        try Data("new index\n".utf8).write(to: tracked)
        try fixture.git("add", "tracked")
        try Data("disk B\n".utf8).write(to: tracked)
        await review.open(context)
        #expect(review.browser.diff.sections.map(\.collapsed) == [false, false, true])
        #expect(review.browser.viewedCount == 1)
        try fixture.git("commit", "-qm", "partial commit")
        await review.checkForChanges(visit: review.visit)
        #expect(review.browser.diff.sections.map(\.collapsed) == [false, true])
        try fixture.git("switch", "-qc", "different-branch")
        await review.checkForChanges(visit: review.visit)
        #expect(review.browser.viewed.isEmpty && review.browser.diff.sections.allSatisfy { !$0.collapsed })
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
        let primaryID = try #require(review.browser.selection)
        await review.addRepositories([primary.repository, other.repository, other.repository], visit: visit)
        #expect(review.comparisons.map(\.id) == [repo.path, other.repository.path])
        #expect(review.snapshot?.target.checkout.repository == repo && review.browser.fileCount == 3)
        let extra = try #require(review.selectedComparison?.snapshot)
        #expect(extra.target.branch == "api-work")
        #expect(extra.files.map(\.group) == [.staged, .unstaged, .untracked])
        await load(review)
        let diff = review.browser.diff
        #expect(diff.sections.map(\.file.group) == [.unstaged, .unstaged, .staged, .untracked])
        #expect(review.selectedLineTotals == .ready(.init(added: 3, removed: 2), unavailable: 0))
        let extraID = try #require(review.browser.selection)
        review.browser.track(primaryID)
        #expect(review.selectedLineTotals == .ready(.init(added: 1, removed: 1), unavailable: 0))
        review.browser.jump(to: extraID)
        #expect(review.selectedLineTotals == .ready(.init(added: 3, removed: 2), unavailable: 0))
        let selected = IndexSet(integer: try #require(diff.matches("on disk").first))
        #expect(review.copyLines(selected, in: diff, visit: visit))
        let copied = "Repository: \(other.repository.path) (api-work)\ntracked:1 (working tree)\n```\non disk\n```"
        #expect(board.string(forType: .string) == copied)
        let references = review.selectionText(
            selected.union(IndexSet(integer: try #require(diff.matches("session edit").first))),
            in: diff, visit: visit, includeCode: false)
        #expect(
            references
                == "\(repo.path) (main) / tracked:1 (working tree), \(other.repository.path) (api-work) / tracked:1 (working tree)"
        )

        try Data("updated\n".utf8).write(to: file)
        await review.checkForChanges(visit: visit)
        #expect(review.selectedComparison?.problem == nil && review.browser.root == other.repository.path)
        #expect(!review.copyLines(selected, in: diff, visit: visit))
        #expect(review.browser.current?.group == .unstaged && review.browser.matches.first?.file.id == primaryID)
        await load(review)
        #expect(review.browser.diff.matches("updated").count == 1)
        let otherID = try #require(review.browser.selection)
        await review.setViewed(true, for: otherID, visit: review.visit)
        let lock = other.repository.appendingPathComponent(".git/index.lock")
        try Data().write(to: lock)
        await review.checkForChanges(visit: visit)
        #expect(review.comparisons.last?.problem != nil && review.browser.selection == primaryID)
        #expect(review.browser.viewed.isEmpty)
        try FileManager.default.removeItem(at: lock)
        await review.checkForChanges(visit: visit)
        #expect(review.comparisons.last?.problem == nil && review.browser.fileCount == 3)
        #expect(review.browser.viewed == [otherID])
        review.removeRepository(other.repository.path, visit: visit)
        #expect(review.browser.root == repo.path && review.browser.fileCount == 1 && review.browser.viewed.isEmpty)
        #expect(board.string(forType: .string) == copied)
    }

    @Test func checkoutTotalsDistinguishModeChangesFromUnavailableLinesEvenWithNoMatches() async throws {
        let fixture = try GitFixture()
        let repo = try LocalRepository(path: fixture.repository.path)
        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        let empty = repo.url.appendingPathComponent("empty")
        try Data().write(to: empty)
        try fixture.git("add", "empty")
        try fixture.git("commit", "-qm", "empty file")
        try FileManager.default.removeItem(at: empty)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: repo.path + "/tracked")
        try Data([0]).write(to: repo.url.appendingPathComponent("binary"))
        try Data("one\ntwo".utf8).write(to: repo.url.appendingPathComponent("notes"))
        await review.open(ReviewContext(task: WorkspaceTask(repository: repo), repository: repo))
        review.browser.group = .staged
        await load(review)
        #expect(review.browser.matches.isEmpty && review.browser.previews.isEmpty)
        #expect(review.selectedLineTotals == .ready(.init(added: 2, removed: 0), unavailable: 1))

        try Data().write(to: repo.url.appendingPathComponent(".git/index.lock"))
        await review.checkForChanges(visit: review.visit)
        #expect(review.stale != nil && review.selectedLineTotals == nil)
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

    @Test func markingViewedFromInsideAWrappedLineKeepsTheNextFileInView() async throws {
        _ = NSApplication.shared
        let review = ReviewController()
        let first = ReviewFile(group: .untracked, change: "Added", name: "long.txt")
        let second = ReviewFile(group: .untracked, change: "Added", name: "next.txt")
        review.browser.load([("project", [first, second])])
        review.browser.apply([
            first.id: try ReviewPatch(Data(), Data(String(repeating: "word ", count: 1000).utf8)),
            second.id: try ReviewPatch(Data(), Data(String(repeating: "next\n", count: 200).utf8)),
        ])
        let position = ReviewPosition()
        func document() -> ReviewCodeTable {
            ReviewCodeTable(
                controller: review, diff: review.browser.diff, navigation: review.browser.navigation,
                position: position, width: 500, wrap: true, copy: { _ in }, ask: nil)
        }
        let host = NSHostingView(rootView: document())
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        let table = try #require(position.table)
        let line = table.rect(ofRow: 2)
        try #require(line.height > table.visibleRect.height)
        table.scroll(NSPoint(x: 0, y: line.midY))
        try #require(table.visibleRect.minY >= line.midY - 1)
        review.browser.setViewed(true, for: first.id)
        host.rootView = document()
        try await waitUntil { table.numberOfRows == review.browser.diff.count }
        #expect(table.visibleRect.minY == 0 && table.visibleRect.intersects(table.rect(ofRow: 1)))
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
        let session = WorkspaceSession(
            id: UUID(), task: task, program: .codex, directory: repository.url, worktreeID: nil)
        let context = ReviewContext(task: task, repository: repository, session: session)
        var inserted: String?
        var waitForSelectionChange = false
        var pasteGate: CheckedContinuation<Void, Never>?
        var passedGuard: Bool?
        let chat = ReviewChat(sessionID: session.id, isAvailable: { true }) { text, isCurrent in
            if waitForSelectionChange {
                await withCheckedContinuation { pasteGate = $0 }
                passedGuard = isCurrent()
            }
            guard isCurrent() else { return false }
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
        #expect(inserted == "[Values.swift:4999-5000 (working tree), Z.txt:1 (working tree)] ")
        let key = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "L", charactersIgnoringModifiers: "L", isARepeat: false, keyCode: 37))
        let menu = try #require(table.keyboardSelectionMenu(for: key))
        #expect(
            menu.items.filter { !$0.isSeparatorItem }.map(\.title)
                == ReviewIntent.allCases.map(\.rawValue) + ["Add to Chat", "Copy with Line Numbers"])
        let prompt = try #require(
            controller.selectionPrompt(
                .explain, rows: table.selectedRowIndexes, in: controller.browser.diff,
                visit: controller.visit, source: nil, task: nil))
        #expect(prompt.contains("after \"Values.swift\" (working tree)"))
        #expect(prompt.contains("lines 4999-5000"))
        #expect(prompt.contains("[2,null,1,\"second file\"]"))

        #expect(board.string(forType: .string) == copied)
        waitForSelectionChange = true
        inserted = nil
        table.addToChat(nil)
        try await waitUntil { pasteGate != nil }
        let originalRows = table.selectedRowIndexes
        table.deselectAll(nil)
        table.selectRowIndexes(originalRows, byExtendingSelection: false)
        pasteGate?.resume()
        try await waitUntil { passedGuard != nil }
        #expect(passedGuard == false && inserted == nil)
        controller.browser.jump(to: controller.browser.matches[0].file.id)
        try await waitUntil { table.visibleRect.minY == 0 }
        #expect(table.selectedRowIndexes.isEmpty)
        let first = try #require(controller.browser.selection)
        table.coordinator?.reveal(3000, selecting: true)
        await controller.setViewed(true, for: first, visit: controller.visit)
        try await waitUntil { table.numberOfRows == 4 && table.selectedRowIndexes.isEmpty }
        #expect(table === codeTable(host) && table.visibleRect.intersects(table.rect(ofRow: 3)))
        await controller.setViewed(false, for: first, visit: controller.visit)
        try await waitUntil { table.numberOfRows == 5005 }
        #expect(table.visibleRect.intersects(table.rect(ofRow: 0)))
        func advance() throws {
            let key = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            try #require(window.performKeyEquivalent(with: key))
        }
        try advance()
        try await waitUntil { table.numberOfRows == 4 && controller.browser.current?.name == "Z.txt" }
        try advance()
        try await waitUntil { table.numberOfRows == 2 && controller.browser.viewedCount == 2 }
    }
}
