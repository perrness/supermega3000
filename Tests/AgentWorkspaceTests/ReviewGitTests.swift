import Foundation
import Testing

@testable import AgentWorkspace

struct ReviewGitTests {
    @Test func separatesDivergedBranchIndexDiskAndUntrackedWithoutTouchingGit() async throws {
        let fixture = try GitFixture()
        let tree = try await fixture.create()
        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let checkout = ReviewCheckout(task: tree.task, repository: tree.repository, managed: tree)
        let path = tree.url.appendingPathComponent("tracked")
        func write(_ text: String) throws { try Data("one\n\(text)\nthree\n".utf8).write(to: path) }
        try write("branch")
        let odd = ":(exclude)*\n\t-x"
        try fixture.git("mv", "--", ".gitignore", odd, at: tree.url)
        try fixture.git("commit", "-qam", "topic", at: tree.url)
        try Data("other".utf8).write(to: fixture.repository.appendingPathComponent("base-only"))
        try fixture.git("add", "--", "base-only")
        try fixture.git("commit", "-qm", "advanced")
        try write("staged")
        try fixture.git("add", "tracked", at: tree.url)
        try write("local1")
        let untracked = tree.url.appendingPathComponent("-local\t\n")
        try Data("outside\n".utf8).write(to: untracked)

        let admin = try fixture.git("rev-parse", "--absolute-git-dir", at: tree.url)
        func state() throws -> [Data] {
            [
                Data(try fixture.git("show-ref").utf8),
                try Data(contentsOf: URL(fileURLWithPath: admin + "/index")),
                Data(try fixture.git("ls-files", "--stage", "-z", at: tree.url).utf8),
                try Data(contentsOf: path), try Data(contentsOf: untracked),
            ]
        }
        let before = try state()
        let target = try reader.inspect(checkout)
        let base = try #require(target.bases.first { $0.name == "main" })
        let snapshot = try reader.read(target, base: base)
        #expect(snapshot.complete && snapshot.mergeBase == tree.base.tip && base.tip != tree.base.tip)
        #expect(!snapshot.files.contains { $0.name == "base-only" })
        let rename = try #require(snapshot.files.first { $0.oldName == ".gitignore" })
        #expect(rename.name == odd && rename.label.hasSuffix("\\n\\t-x"))
        func patch(_ group: ReviewFile.Group) throws -> String {
            let file = try #require(snapshot.files.first { $0.group == group && $0.oldName == nil })
            return try reader.patch(file, in: snapshot)
        }
        #expect(try patch(.branch).contains("-base\n+one\n+branch\n+three"))
        #expect(try patch(.staged).contains(" one\n-branch\n+staged\n three"))
        #expect(try patch(.unstaged).contains(" one\n-staged\n+local1\n three"))
        #expect(try patch(.untracked).contains("+outside"))
        #expect(try state() == before)

        let date = try #require(try path.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        try write("local2")
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path.path)
        let changed = try reader.read(target, base: base)
        #expect(changed.digest != snapshot.digest)
        #expect(throws: WorkspaceError.changed) { try patch(.unstaged) }
        try Data("outside2\n".utf8).write(to: untracked)
        #expect(try reader.read(target, base: base).digest != changed.digest)
        try fixture.git("commit", "-qm", "base moved", "--allow-empty")
        #expect(throws: WorkspaceError.changed) { try reader.read(target, base: base) }
        let moved = try reader.read(target, base: base, refresh: true)
        #expect(moved.mergeBase == snapshot.mergeBase && moved.base != base && moved.digest != snapshot.digest)
        try fixture.git("branch", "-m", "main", "different")
        #expect(throws: WorkspaceError.self) { try reader.read(target, base: base, refresh: true) }
    }

    @Test func literalDiskReadsNeverFollowLinksOrRunConfiguredTools() throws {
        let fixture = try GitFixture()
        let repo = fixture.repository
        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        try fixture.git("switch", "-q", "--detach")
        let marker = fixture.root.appendingPathComponent("ran")
        let driver = fixture.root.appendingPathComponent("driver")
        try fixture.script(driver, "touch '\(marker.path)'")
        try fixture.git("config", "diff.external", driver.path)
        try fixture.git("config", "diff.custom.textconv", driver.path)
        try Data("tracked diff=custom\n".utf8).write(to: repo.appendingPathComponent(".gitattributes"))
        try Data("staged\n".utf8).write(to: repo.appendingPathComponent("tracked"))
        try fixture.git("add", "--", "tracked")
        try Data([0, 1, 2]).write(to: repo.appendingPathComponent("binary"))
        try FileManager.default.createSymbolicLink(at: repo.appendingPathComponent("link"), withDestinationURL: driver)
        try Data("not staged".utf8).write(to: repo.appendingPathComponent("intent"))
        try fixture.git("add", "-N", "intent")
        let target = try reader.inspect(repo, task: .explore)
        #expect(target.branch == nil)
        let base = try #require(target.bases.first)
        let snapshot = try reader.read(target, base: base)
        let link = try #require(snapshot.files.first { $0.name == "link" })
        let binary = try #require(snapshot.files.first { $0.name == "binary" })
        let staged = try #require(snapshot.files.first { $0.name == "tracked" })
        #expect(try reader.patch(link, in: snapshot).contains("Target not opened"))
        #expect(throws: WorkspaceError.self) { try reader.patch(binary, in: snapshot) }
        #expect(try reader.patch(staged, in: snapshot).contains("+staged"))
        #expect(snapshot.files.filter { $0.name == "intent" }.map(\.group) == [.unstaged])
        try fixture.git("config", "filter.demo.clean", driver.path)
        #expect(throws: WorkspaceError.self) { try reader.inspect(repo, task: .explore) }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        try fixture.git("config", "--unset", "filter.demo.clean")
        try fixture.git("config", "include.path", driver.path)
        #expect(throws: WorkspaceError.self) { try reader.inspect(repo, task: .explore) }
    }

    @Test func stagedDeletionDoesNotHideTheSameUntrackedPathOrOversizedPreview() throws {
        let fixture = try GitFixture()
        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        try fixture.git("rm", "--cached", "--", "tracked")
        try Data("new disk bytes\n".utf8).write(to: fixture.repository.appendingPathComponent("tracked"))
        try Data(repeating: 65, count: 300 * 1024).write(to: fixture.repository.appendingPathComponent("large"))
        try fixture.git("add", "--", "large")
        let target = try reader.inspect(fixture.repository, task: .explore)
        let snapshot = try reader.read(target, base: #require(target.bases.first))
        let deleted = try #require(snapshot.files.first { $0.group == .staged && $0.name == "tracked" })
        let local = try #require(snapshot.files.first { $0.group == .untracked && $0.name == "tracked" })
        let added = try #require(snapshot.files.first { $0.group == .staged && $0.name == "large" })
        #expect(try reader.patch(deleted, in: snapshot) == "@@ -1,1 +0,0 @@\n-base\n")
        #expect(try reader.patch(local, in: snapshot) == "@@ -0,0 +1,1 @@\n+new disk bytes\n")
        #expect(throws: ReviewPatch.tooLarge) { try reader.patch(added, in: snapshot) }
    }

    @Test func unknownAndOversizedEntriesNeverLookClean() throws {
        let fixture = try GitFixture()
        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let target = try reader.inspect(fixture.repository, task: .change)
        let base = try #require(target.bases.first)
        try fixture.git("update-index", "--assume-unchanged", "--", "tracked")
        try fixture.git("update-index", "--add", "--cacheinfo", "160000,\(base.tip),module")
        let huge = fixture.repository.appendingPathComponent("huge")
        try Data(repeating: 42, count: 16 * 1024 * 1024 + 1).write(to: huge)
        let snapshot = try reader.read(target, base: base)
        #expect(!snapshot.complete)
        #expect(Set(snapshot.files.filter { $0.problem != nil }.map(\.name)) == ["tracked", "module", "huge"])
        #expect(throws: WorkspaceError.self) { try ReviewFile.changes(Data(":100644".utf8), group: .staged) }
        #expect(throws: WorkspaceError.self) { try ReviewFile.path(Data("../outside".utf8)) }
    }

    @Test func rejectsRedirectedOrBusyTargetsAndUnrelatedHistories() throws {
        let fixture = try GitFixture()
        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let alias = fixture.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.repository)
        #expect(throws: WorkspaceError.self) { try reader.inspect(alias, task: .explore) }
        let other = try fixture.git("commit-tree", "HEAD^{tree}", "-m", "independent root")
        try fixture.git("branch", "unrelated", other)
        let target = try reader.inspect(fixture.repository, task: .explore)
        let base = try #require(target.bases.first { $0.name == "unrelated" })
        #expect(throws: WorkspaceError("No unique merge base. Choose another local comparison.")) {
            try reader.read(target, base: base)
        }
        let lock = fixture.repository.appendingPathComponent(".git/index.lock")
        try Data().write(to: lock)
        #expect(throws: WorkspaceError.self) { try reader.inspect(fixture.repository, task: .explore) }
        try FileManager.default.removeItem(at: lock)
        let pointer = fixture.repository.appendingPathComponent(".git/commondir")
        try Data("../elsewhere\n".utf8).write(to: pointer)
        #expect(throws: WorkspaceError.stale) { try reader.inspect(fixture.repository, task: .explore) }
    }

    @Test func conflictDoesNotInventAStagedBlob() throws {
        let fixture = try GitFixture()
        let path = fixture.repository.appendingPathComponent("tracked")
        let seed = try fixture.git("rev-parse", "HEAD")
        try fixture.git("branch", "feature")
        try Data("one\n".utf8).write(to: path)
        try fixture.git("commit", "-qam", "one")
        try fixture.git("switch", "-q", "feature")
        try Data("two\n".utf8).write(to: path)
        try fixture.git("commit", "-qam", "two")
        try fixture.git("read-tree", "-m", seed, "feature", "main")
        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let target = try reader.inspect(fixture.repository, task: .explore)
        let base = try #require(target.bases.first { $0.name == "main" })
        let snapshot = try reader.read(target, base: base)
        #expect(!snapshot.complete)
        #expect(snapshot.files.contains { $0.name == "tracked" && $0.problem?.contains("conflict") == true })
    }

    @Test func hunksKeepContextEmptyLinesAndByteDistinctUnicode() throws {
        let middle = String(repeating: "same\n", count: 11)
        let patch = try ReviewPatch.render(
            Data(("é\n\n" + middle + "end\n").utf8), Data(("e\u{301}\n\n" + middle + "end").utf8))
        #expect(patch.components(separatedBy: "@@ -").count == 3)
        #expect(patch.contains("-é\n+e\u{301}\n \n"))
        #expect(patch.hasSuffix("-end\n+end\n\\ No newline at end of file\n"))
        #expect(throws: ReviewPatch.tooLarge) { try ReviewPatch.render(Data(), Data(repeating: 10, count: 2500)) }
    }
}
