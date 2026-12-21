import Foundation
import Testing

@testable import AgentWorkspace

@MainActor
struct ReviewCheckpointTests {
    private func controller(_ fixture: GitFixture) -> ReviewController {
        ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
    }

    private func context(_ url: URL) throws -> ReviewContext {
        ReviewContext(task: .change, repository: try LocalRepository(path: url.path))
    }

    private func entry(_ review: ReviewController, _ group: ReviewFile.Group, _ name: String = "tracked")
        throws -> ReviewFile
    {
        try #require(review.snapshot?.files.first { $0.group == group && $0.name == name })
    }

    private func changes(_ review: ReviewController, _ file: ReviewFile) async throws -> ReviewCheckpointDifference {
        try await review.changesSinceViewed(file.id, visit: review.visit)
    }

    @Test func restartRevertAndResetKeepPartialStagingSeparate() async throws {
        let fixture = try GitFixture()
        let checkout = try context(fixture.repository)
        let path = fixture.repository.appendingPathComponent("tracked")
        try Data("index A\n".utf8).write(to: path)
        try fixture.git("add", "tracked")
        try Data("disk A\n".utf8).write(to: path)

        let first = controller(fixture)
        await first.open(checkout)
        await first.setViewed(true, for: try entry(first, .staged).id, visit: first.visit)
        await first.setViewed(true, for: try entry(first, .unstaged).id, visit: first.visit)
        #expect(first.browser.viewedCount == 2)

        let reopened = controller(fixture)
        await reopened.open(checkout)
        #expect(reopened.browser.viewedCount == 2)
        reopened.browser.hideViewed = true
        try Data("disk B\n".utf8).write(to: path)
        try Data("new\n".utf8).write(to: fixture.repository.appendingPathComponent("new"))
        await reopened.checkForChanges(visit: reopened.visit)
        let changed = try entry(reopened, .unstaged)
        #expect(reopened.browser.viewed == [try entry(reopened, .staged).id])
        #expect(reopened.browser.changedSinceViewed == [changed.id])
        #expect(reopened.browser.changeCount == 3 && reopened.browser.changedCount == 1)
        let sides = try await changes(reopened, changed).sides
        #expect(sides[0].patch?.changes.lines.isEmpty == true)
        #expect(sides[1].patch?.changes.lines.contains { $0.sign == "-" && $0.text == "disk A" } == true)
        #expect(sides[1].patch?.changes.lines.contains { $0.sign == "+" && $0.text == "disk B" } == true)

        try Data("disk A\n".utf8).write(to: path)
        await reopened.refresh(visit: reopened.visit)
        #expect(reopened.browser.viewedCount == 2 && reopened.browser.changedSinceViewed.isEmpty)
        try Data("index B\n".utf8).write(to: path)
        try fixture.git("add", "tracked")
        try Data("disk A\n".utf8).write(to: path)
        await reopened.checkForChanges(visit: reopened.visit)
        let indexSides = try await changes(reopened, entry(reopened, .unstaged)).sides
        #expect(indexSides[0].patch?.changes.lines.contains { $0.sign == "-" && $0.text == "index A" } == true)
        #expect(indexSides[1].patch?.changes.lines.isEmpty == true)
        #expect(reopened.browser.changedCount == 2)
        reopened.clearCheckpoints()
        let cleared = controller(fixture)
        await cleared.open(checkout)
        #expect(cleared.browser.viewed.isEmpty && cleared.browser.changedSinceViewed.isEmpty)
    }

    @Test func branchCheckpointsSurviveUnrelatedHeadChangesAndRespectMergeBaseAndClone() async throws {
        let fixture = try GitFixture()
        let checkout = try context(fixture.repository)
        try fixture.git("switch", "-qc", "topic")
        try Data("topic one\n".utf8).write(to: fixture.repository.appendingPathComponent("tracked"))
        try fixture.git("commit", "-qam", "topic")
        let request = ReviewBranchRequest(ref: Data("refs/heads/main".utf8))
        func openBranch(_ review: ReviewController, _ context: ReviewContext) async throws {
            await review.open(context)
            let target = try #require(review.primaryCheckout)
            await review.chooseComparison(request, at: target, visit: review.visit)
        }
        let first = controller(fixture)
        try await openBranch(first, checkout)
        await first.setViewed(true, for: try entry(first, .committed).id, visit: first.visit)
        let base = first.snapshot?.branch?.mergeBase
        let head = first.snapshot?.target.head
        try Data("unrelated\n".utf8).write(to: fixture.repository.appendingPathComponent("unrelated"))
        try fixture.git("add", "unrelated")
        try fixture.git("commit", "-qm", "unrelated")

        let reopened = controller(fixture)
        try await openBranch(reopened, checkout)
        #expect(reopened.snapshot?.target.head != head)
        #expect(reopened.browser.viewed == [try entry(reopened, .committed).id])
        let clone = fixture.root.appendingPathComponent("clone")
        try FileManager.default.copyItem(at: fixture.repository, to: clone)
        let duplicate = controller(fixture)
        try await openBranch(duplicate, context(clone))
        #expect(
            duplicate.snapshot?.branch?.mergeBase == base
                && duplicate.snapshot?.target.head == reopened.snapshot?.target.head)
        #expect(duplicate.browser.viewed.isEmpty && duplicate.browser.changedSinceViewed.isEmpty)

        try fixture.git("branch", "-f", "main", "HEAD~1")
        try Data("topic two\n".utf8).write(to: fixture.repository.appendingPathComponent("tracked"))
        try fixture.git("commit", "-qam", "topic two")
        await reopened.refresh(visit: reopened.visit)
        #expect(reopened.snapshot?.branch?.mergeBase != base)
        #expect(reopened.browser.viewed.isEmpty && reopened.browser.changedSinceViewed.isEmpty)
    }

    @Test func renameMetadataAndRemovalAppearOnTheirRespectiveSides() async throws {
        let fixture = try GitFixture()
        let checkout = try context(fixture.repository)
        try fixture.git("mv", "tracked", "renamed")
        let review = controller(fixture)
        await review.open(checkout)
        let renamed = try entry(review, .staged, "renamed")
        #expect(renamed.oldName == "tracked")
        await review.loadPreviews(visit: review.visit, request: review.browser.loadRequest)
        #expect(review.canMarkViewed(renamed.id))
        await review.setViewed(true, for: renamed.id, visit: review.visit)
        try fixture.git("update-index", "--chmod=+x", "renamed")
        await review.refresh(visit: review.visit)
        let mode = try await changes(review, entry(review, .staged, "renamed"))
        #expect(mode.sides[0].previousPath == Data("tracked".utf8))
        #expect(mode.sides[1].currentPath == Data("renamed".utf8))
        #expect(mode.sides[1].previous?.mode == "100644" && mode.sides[1].current?.mode == "100755")
        #expect(mode.sides[1].patch?.changes.lines.isEmpty == true)

        try fixture.git("reset", "--hard", "HEAD")
        let path = fixture.repository.appendingPathComponent("tracked")
        try Data("to remove\n".utf8).write(to: path)
        await review.refresh(visit: review.visit)
        await review.setViewed(true, for: try entry(review, .unstaged).id, visit: review.visit)
        try FileManager.default.removeItem(at: path)
        await review.refresh(visit: review.visit)
        let deletion = try await changes(review, entry(review, .unstaged))
        #expect(deletion.sides[1].current == nil)
        #expect(deletion.sides[1].patch?.changes.lines.contains { $0.sign == "-" && $0.text == "to remove" } == true)
    }

    @Test func oversizedOldDiskSideFallsBackAndMalformedCatalogCanBeCleared() async throws {
        let fixture = try GitFixture()
        let checkout = try context(fixture.repository)
        let path = fixture.repository.appendingPathComponent("tracked")
        try Data(String(repeating: "previous disk\n", count: 6000).utf8).write(to: path)
        let review = controller(fixture)
        await review.open(checkout)
        await review.setViewed(true, for: try entry(review, .unstaged).id, visit: review.visit)
        #expect(review.browser.viewedCount == 1)
        try Data("current disk\n".utf8).write(to: path)
        await review.refresh(visit: review.visit)
        let sides = try await changes(review, entry(review, .unstaged)).sides
        #expect(sides[0].patch != nil && sides[1].patch == nil)

        let location = fixture.support.appendingPathComponent("ReviewCheckpoints-v1/checkpoints.json")
        try Data("{\"version\":99,\"entries\":[]}".utf8).write(to: location)
        let reopened = controller(fixture)
        await reopened.open(checkout)
        #expect(reopened.browser.viewed.isEmpty && reopened.browser.changedSinceViewed.isEmpty)
        #expect(reopened.error?.contains("checkpoints could not be read") == true)
        reopened.clearCheckpoints()
        #expect(reopened.error == nil)
        await reopened.setViewed(true, for: try entry(reopened, .unstaged).id, visit: reopened.visit)
        #expect(reopened.browser.viewedCount == 1)
    }

    @Test func incompleteComparisonPreservesExistingMarksButRejectsNewOnes() async throws {
        let fixture = try GitFixture()
        let checkout = try context(fixture.repository)
        let review = controller(fixture)
        try Data("reviewed edit\n".utf8).write(to: fixture.repository.appendingPathComponent("tracked"))
        await review.open(checkout)
        await review.setViewed(true, for: try entry(review, .unstaged).id, visit: review.visit)
        let oversized = fixture.repository.appendingPathComponent("oversized")
        try Data().write(to: oversized)
        let handle = try FileHandle(forWritingTo: oversized)
        try handle.truncate(atOffset: 16 * 1024 * 1024 + 1)
        try handle.close()
        try Data("new edit\n".utf8).write(to: fixture.repository.appendingPathComponent("new"))
        await review.refresh(visit: review.visit)
        #expect(review.snapshot?.complete == false)
        #expect(review.browser.viewed == [try entry(review, .unstaged).id])
        #expect(review.browser.changedSinceViewed.isEmpty)
        await review.setViewed(true, for: try entry(review, .untracked, "new").id, visit: review.visit)
        #expect(review.browser.viewedCount == 1)
    }

    @Test func lineEndingAttributeChangeComparesEffectiveContentWithIdenticalRawDiskBytes() async throws {
        let fixture = try GitFixture()
        let checkout = try context(fixture.repository)
        let path = fixture.repository.appendingPathComponent("tracked")
        let attributes = fixture.repository.appendingPathComponent(".git/info/attributes")
        try Data("tracked text=auto\n".utf8).write(to: attributes)
        try Data("edited\r\n".utf8).write(to: path)
        let review = controller(fixture)
        await review.open(checkout)
        let normalized = try entry(review, .unstaged)
        await review.setViewed(true, for: normalized.id, visit: review.visit)
        #expect(review.browser.viewed.contains(normalized.id))
        try Data("tracked -text\n".utf8).write(to: attributes)
        await review.refresh(visit: review.visit)
        let raw = try entry(review, .unstaged)
        #expect(normalized.after == raw.after)
        #expect(review.browser.changedSinceViewed == [raw.id])
        let side = try #require(try await changes(review, raw).sides.last)
        #expect(side.viewedLineEndings == "Normalize CRLF to LF for text files")
        #expect(side.currentLineEndings == "Preserve disk bytes")
        #expect(side.patch?.changes.lines.contains { $0.sign == "-" && $0.text == "edited" } == true)
        #expect(side.patch?.changes.lines.contains { $0.sign == "+" && $0.text == "edited\r" } == true)
    }

    @Test func unavailablePreviewAndAnOutdatedSelectionCannotBecomeViewed() async throws {
        let fixture = try GitFixture()
        let checkout = try context(fixture.repository)
        let path = fixture.repository.appendingPathComponent("tracked")
        let review = controller(fixture)
        try Data([0, 1, 2]).write(to: path)
        await review.open(checkout)
        await review.setViewed(true, for: try entry(review, .unstaged).id, visit: review.visit)
        #expect(review.browser.viewed.isEmpty)

        try Data("first edit\n".utf8).write(to: path)
        await review.refresh(visit: review.visit)
        let outdated = try entry(review, .unstaged)
        try Data("new edit\n".utf8).write(to: path)
        await review.setViewed(true, for: outdated.id, visit: review.visit)
        #expect(review.browser.viewed.isEmpty)
        let visit = review.visit
        await review.refresh(visit: visit)
        let updated = try entry(review, .unstaged)
        #expect(review.browser.selection == updated.id && updated.id != outdated.id)
        await review.markViewedAndAdvance(outdated.id, visit: visit)
        #expect(review.browser.viewed.isEmpty && review.browser.changedSinceViewed.isEmpty)
    }
}
