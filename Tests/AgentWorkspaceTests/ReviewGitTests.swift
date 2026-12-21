import Foundation
import Testing

@testable import AgentWorkspace

extension ReviewPatch {
    fileprivate var unified: String { changes.lines.map { $0.sign + $0.text + "\n" }.joined() }
}

extension ReviewGit {
    fileprivate func patch(_ file: ReviewFile, in snapshot: ReviewSnapshot) throws -> ReviewPatch {
        try #require(try patches([file.id], in: snapshot)[file.id])
    }
}

struct ReviewGitTests {
    @Test func branchReviewPinsDivergentRemoteBaseAndDetachedHead() async throws {
        let fixture = try GitFixture()
        let common = try fixture.git("rev-parse", "HEAD")
        let tree = try await fixture.create()
        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let checkout = ReviewCheckout(task: tree.task, repository: tree.repository, managed: tree)
        try Data("topic\n".utf8).write(to: tree.url.appendingPathComponent("tracked"))
        try fixture.git("mv", "--", ".gitignore", "-renamed", at: tree.url)
        try fixture.git("commit", "-qam", "topic commit", at: tree.url)
        try fixture.git("switch", "--detach", at: tree.url)
        let head = try fixture.git("rev-parse", "HEAD", at: tree.url)
        try Data("main only\n".utf8).write(to: fixture.repository.appendingPathComponent("base-only"))
        try fixture.git("add", "base-only")
        try fixture.git("commit", "-qm", "divergent base")
        try fixture.git("update-ref", "refs/remotes/upstream/stable", "main")
        let request = ReviewBranchRequest(ref: Data("refs/remotes/upstream/stable".utf8))
        #expect(try reader.baseRefs(checkout).contains(request.ref))
        #expect(try reader.read(checkout).files.isEmpty)
        let snapshot = try reader.read(checkout, branch: request)
        #expect(snapshot.target.branch == nil)
        #expect(snapshot.branch?.head == head && snapshot.branch?.mergeBase == common)
        #expect(snapshot.files.allSatisfy { $0.group == .committed })
        #expect(Set(snapshot.files.map(\.name)) == ["tracked", "-renamed"])
        #expect(snapshot.files.first { $0.name == "-renamed" }?.oldName == ".gitignore")
        let tracked = try #require(snapshot.files.first { $0.name == "tracked" })
        let patch = try reader.patch(tracked, in: snapshot)
        #expect(patch.unified.hasSuffix("-base\n+topic\n"))
        let reference = patch.changes.excerpt(
            IndexSet(integersIn: patch.changes.lines.indices), file: tracked, includeCode: false)
        #expect(reference == "tracked:1 (commit \(common)) → tracked:1 (commit \(head))")

        try fixture.git("commit", "--allow-empty", "-qm", "move base while preserving merge base")
        try fixture.git("update-ref", "refs/remotes/upstream/stable", "main")
        #expect(throws: WorkspaceError.changed) { try reader.patch(tracked, in: snapshot) }
        let moved = try reader.read(checkout, branch: request, reusing: snapshot)
        #expect(moved.branch?.mergeBase == common && moved.digest != snapshot.digest)
        #expect(Set(moved.files.map(\.id)).isDisjoint(with: snapshot.files.map(\.id)))

        try fixture.git("commit", "--allow-empty", "-qm", "move HEAD", at: tree.url)
        #expect(throws: WorkspaceError.changed) { try reader.patches(Set(moved.files.map(\.id)), in: moved) }
        let nextHead = try reader.read(checkout, branch: request, reusing: moved)
        #expect(nextHead.branch?.head != moved.branch?.head)
        #expect(Set(nextHead.files.map(\.id)).isDisjoint(with: moved.files.map(\.id)))

        try fixture.git("update-ref", "-d", "refs/remotes/upstream/stable")
        let missing = WorkspaceError(
            "Base ref refs/remotes/upstream/stable is unavailable locally. Choose another base.")
        #expect(throws: missing) { try reader.read(checkout, branch: request) }
        #expect(throws: missing) { try reader.patches(Set(nextHead.files.map(\.id)), in: nextHead) }
    }

    @Test func branchWorkingTreeNetsIndexAndDiskAndUsesRealIndexAttributes() throws {
        let fixture = try GitFixture()
        func write(_ name: String, _ text: String) throws {
            try Data(text.utf8).write(to: fixture.repository.appendingPathComponent(name))
        }
        try write("legacy", "legacy\r\n")
        try write("migrated", "legacy index\r\n")
        try write("rename", "move me\n")
        try write("delete", "delete me\n")
        try write("cancel", "base cancellation\n")
        // Inject a legacy CRLF blob into the base under text=auto by first committing without the rule.
        try fixture.git("add", "--", "legacy", "migrated", "rename", "delete", "cancel")
        try write(".gitattributes", "tracked text=auto\nlegacy text=auto\nmigrated text=auto\n")
        try fixture.git("add", ".gitattributes")
        try fixture.git("commit", "-qm", "base files")
        try fixture.git("switch", "-qc", "feature")
        try write("tracked", "committed\n")
        try write("cancel", "committed cancellation\n")
        try fixture.git("commit", "-qam", "topic")
        try write("tracked", "staged\n")
        try write("cancel", "staged cancellation\n")
        try write("temporary", "staged then removed\n")
        try write("migrated", "new index\n")
        try fixture.git("add", "--", "tracked", "cancel", "temporary", "migrated")
        try write("migrated", "new index\r\n")
        try write("tracked", "final\r\n")
        try write("cancel", "base cancellation\n")
        try write("legacy", "working legacy\r\n")
        try fixture.git("mv", "rename", "renamed")
        try fixture.git("rm", "delete")
        try FileManager.default.removeItem(at: fixture.repository.appendingPathComponent("temporary"))
        try write("extra", "untracked\n")
        try write("intent", "intent\n")
        try fixture.git("add", "-N", "intent")
        let nested = fixture.repository.appendingPathComponent("nested")
        try fixture.git("init", "-q", nested.path)

        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let checkout = try reader.checkout(at: fixture.repository)
        let request = ReviewBranchRequest(ref: Data("refs/heads/main".utf8), includeWorkingTree: true)
        let state = try fixture.git("status", "--porcelain=v1")
        let index = fixture.repository.appendingPathComponent(".git/index")
        let indexBefore = try Data(contentsOf: index)
        let snapshot = try reader.read(checkout, branch: request)
        #expect(!snapshot.complete)
        #expect(
            Set(snapshot.files.map(\.name)) == [
                "tracked", "legacy", "migrated", "renamed", "delete", "extra", "intent", "nested",
            ])
        let tracked = try #require(snapshot.files.first { $0.name == "tracked" })
        #expect(tracked.group == .workingTree && tracked.afterReference == "working tree")
        #expect(try reader.patch(tracked, in: snapshot).unified.hasSuffix("-base\n+final\n"))
        let legacy = try #require(snapshot.files.first { $0.name == "legacy" })
        #expect(legacy.disk?.normalizeCRLF == false)
        let migrated = try #require(snapshot.files.first { $0.name == "migrated" })
        #expect(migrated.disk?.normalizeCRLF == true)
        #expect(try reader.patch(migrated, in: snapshot).changes.lines.last?.text == "new index")
        let rename = try #require(snapshot.files.first { $0.name == "renamed" })
        #expect(rename.oldName == "rename" && rename.stats == .init(added: 0, removed: 0))
        let deletion = try #require(snapshot.files.first { $0.name == "delete" })
        #expect(try reader.patch(deletion, in: snapshot).unified.hasSuffix("-delete me\n"))
        #expect(snapshot.files.first { $0.name == "extra" }?.group == .untracked)
        #expect(snapshot.files.first { $0.name == "nested" }?.problem != nil)
        #expect(try Data(contentsOf: index) == indexBefore)
        #expect(try fixture.git("status", "--porcelain=v1") == state)

        try write("tracked", "edited after snapshot\n")
        #expect(throws: WorkspaceError.changed) { try reader.patch(tracked, in: snapshot) }
        let refreshed = try reader.read(checkout, branch: request, reusing: snapshot)
        #expect(refreshed.digest != snapshot.digest)
        #expect(refreshed.files.first { $0.name == "tracked" }?.id != tracked.id)
        #expect(refreshed.files.first { $0.name == "delete" }?.id == deletion.id)
    }

    @Test func branchReviewReportsUnbornUnrelatedAndUnsafeCheckouts() throws {
        let fixture = try GitFixture()
        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let checkout = try reader.checkout(at: fixture.repository)
        let request = ReviewBranchRequest(ref: Data("refs/heads/main".utf8))
        try fixture.git("switch", "--orphan", "unrelated")
        #expect(throws: WorkspaceError("Branch Review requires a commit at HEAD.")) {
            try reader.read(checkout, branch: request)
        }
        try fixture.git("commit", "--allow-empty", "-qm", "unrelated history")
        #expect(throws: WorkspaceError("The base ref and HEAD have no local common ancestor.")) {
            try reader.read(checkout, branch: request)
        }
        try FileManager.default.moveItem(at: fixture.repository, to: fixture.root.appendingPathComponent("moved"))
        #expect(throws: WorkspaceError.self) { try reader.read(checkout, branch: request) }
    }

    @Test(arguments: [false, true])
    func readsPinnedExternalCoreWorktreeWithoutChangingConfig(worktreeConfig: Bool) throws {
        let fixture = try GitFixture()
        let sibling = fixture.root.appendingPathComponent("agent's worktree")
        try fixture.git("worktree", "add", "--detach", sibling.path)
        try fixture.git("config", "extensions.worktreeConfig", String(worktreeConfig))
        let common = fixture.repository.appendingPathComponent(".git")
        let admin = URL(fileURLWithPath: try fixture.git("rev-parse", "--absolute-git-dir", at: sibling))
        let config = admin.appendingPathComponent("config.worktree")
        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let repository = try LocalRepository(path: fixture.repository.path)
        let (identity, _) = try reader.linkedIdentity(at: sibling.path, repository: repository)
        let checkout = ReviewCheckout(
            task: WorkspaceTask(repository: repository), repository: repository, managed: nil,
            linked: identity)
        try Data("provider edit\n".utf8).write(to: sibling.appendingPathComponent("tracked"))
        let allowed = Data("[core]\n\tworktree = \"\(sibling.path)\"\n".utf8)
        try allowed.write(to: config)
        let commonConfig = common.appendingPathComponent("config")
        let commonBefore = try Data(contentsOf: commonConfig)
        let snapshot = try reader.read(checkout)
        #expect(snapshot.target.branch == nil)
        let file = try #require(snapshot.files.first { $0.name == "tracked" })
        #expect(try reader.patch(file, in: snapshot).unified.contains("+provider edit"))
        #expect(try Data(contentsOf: config) == allowed)
        #expect(try Data(contentsOf: commonConfig) == commonBefore)

        for value in ["", "../agent's worktree", fixture.repository.path, sibling.path + "/."] {
            try Data("[core]\n\tworktree = \"\(value)\"\n".utf8).write(to: config)
            #expect(throws: WorkspaceError.self) { try reader.read(checkout) }
        }
        for additional in [
            allowed, Data("[include]\n\tpath = /dev/null\n".utf8),
            Data("[filter \"demo\"]\n\tclean = /bin/false\n".utf8),
            Data("[hook \"demo\"]\n\tcommand = /bin/false\n".utf8),
        ] {
            try (allowed + additional).write(to: config)
            #expect(throws: WorkspaceError.self) { try reader.read(checkout) }
        }
        try FileManager.default.removeItem(at: config)
        for file in [
            admin.appendingPathComponent("config"), common.appendingPathComponent("config.worktree"), commonConfig,
        ] {
            let previous = try? Data(contentsOf: file)
            try ((previous ?? Data()) + allowed).write(to: file)
            #expect(throws: WorkspaceError.self) { try reader.read(checkout) }
            if let previous { try previous.write(to: file) } else { try FileManager.default.removeItem(at: file) }
        }
        let outside = fixture.root.appendingPathComponent("outside-config")
        try allowed.write(to: outside)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: outside)
        #expect(throws: WorkspaceError.self) { try reader.read(checkout) }
        try FileManager.default.removeItem(at: config)
        try FileManager.default.linkItem(at: outside, to: config)
        #expect(throws: WorkspaceError.self) { try reader.read(checkout) }
    }

    @Test func excludesCommittedHistoryAndSeparatesIndexDiskAndUntrackedWithoutTouchingGit() async throws {
        let fixture = try GitFixture()
        let tree = try await fixture.create()
        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let checkout = ReviewCheckout(task: tree.task, repository: tree.repository, managed: tree)
        let path = tree.url.appendingPathComponent("tracked")
        func write(_ text: String) throws { try Data("one\n\(text)\nthree\n".utf8).write(to: path) }
        try write("branch")
        let odd = ":(exclude)*\n\t-x"
        try fixture.git("commit", "-qam", "topic", at: tree.url)
        try fixture.git("mv", "--", ".gitignore", odd, at: tree.url)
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
        let snapshot = try reader.read(checkout)
        #expect(snapshot.complete && snapshot.target.branch == tree.branch)
        #expect(snapshot.files.count == 4)
        #expect(!snapshot.files.contains { $0.name == "base-only" })
        let rename = try #require(snapshot.files.first { $0.oldName == ".gitignore" })
        #expect(rename.name == odd && rename.label.hasSuffix("\\n\\t-x") && rename.stats?.added == 0)
        func patch(_ group: ReviewFile.Group) throws -> String {
            let file = try #require(snapshot.files.first { $0.group == group && $0.oldName == nil })
            return try reader.patch(file, in: snapshot).unified
        }
        #expect(try patch(.staged).contains(" one\n-branch\n+staged\n three"))
        #expect(try patch(.unstaged).contains(" one\n-staged\n+local1\n three"))
        #expect(try patch(.untracked).contains("+outside"))
        #expect(try state() == before)

        let date = try #require(try path.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        try write("local2")
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path.path)
        let changed = try reader.read(checkout, reusing: snapshot)
        #expect(changed.digest != snapshot.digest)
        #expect(throws: WorkspaceError.changed) { try patch(.unstaged) }
        try Data("outside2\n".utf8).write(to: untracked)
        let disk = try reader.read(checkout, reusing: snapshot)
        #expect(disk.digest != changed.digest)
        try fixture.git("commit", "-qm", "base moved", "--allow-empty")
        let moved = try reader.read(checkout, reusing: disk)
        #expect(moved.digest == disk.digest && moved.files.map(\.id) == disk.files.map(\.id))
        #expect(moved.target.head == snapshot.target.head)
        try fixture.git("branch", "-m", "main", "different")
        #expect(try reader.read(checkout).digest == moved.digest)
        let managedConfig = URL(fileURLWithPath: admin + "/config.worktree")
        try Data("[core]\n\tworktree = \"\(tree.path)\"\n".utf8).write(to: managedConfig)
        #expect(throws: WorkspaceError.self) { try reader.read(checkout) }
    }

    @Test func repositoryTextLineEndingsUseIndexFormForComparisonAndPatches() throws {
        let fixture = try GitFixture()
        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let checkout = try reader.checkout(at: fixture.repository)
        let script = "script.cmd"
        let plain = "name\twith-tab.txt"
        let forcedLF = "forced-lf.txt"
        let raw = "raw.txt"
        let binary = "binary.txt"
        let automatic = "auto.txt"
        let autoBinary = "auto-binary.txt"
        let legacy = "legacy.txt"
        func write(_ name: String, _ text: String) throws {
            try Data(text.utf8).write(to: fixture.repository.appendingPathComponent(name))
        }
        try write(legacy, "one\r\ntwo\r\nthree\r\n")
        try fixture.git("add", "--", legacy)
        try write(
            ".gitattributes",
            "script.cmd text eol=crlf\n*.txt text\nforced-lf.txt text eol=lf\n"
                + "raw.txt !text\nbinary.txt -text\nauto*.txt text=auto eol=crlf\nlegacy.txt text=auto\n")
        for name in [script, plain, forcedLF, raw, binary, automatic] {
            try write(name, "one\ntwo\nthree\n")
        }
        try write(autoBinary, "a\0b\n")
        try fixture.git("add", "--", ".gitattributes", script, plain, forcedLF, raw, binary, automatic, autoBinary)
        try fixture.git("commit", "-qm", "add line-ending fixtures")
        let lf = try reader.read(checkout)
        let scriptURL = fixture.repository.appendingPathComponent(script)
        try FileManager.default.removeItem(at: scriptURL)
        try fixture.git("checkout-index", "--index", "--", script)
        #expect(try Data(contentsOf: scriptURL) == Data("one\r\ntwo\r\nthree\r\n".utf8))
        #expect(try fixture.git("status", "--porcelain").isEmpty)
        for name in [plain, forcedLF, automatic] { try write(name, "one\r\ntwo\r\nthree\r\n") }
        let clean = try reader.read(checkout, reusing: lf)
        #expect(clean.complete && clean.files.isEmpty)
        #expect(clean.digest != lf.digest)

        for name in [script, raw, binary, automatic] { try write(name, "one\r\nchanged\r\nthree\r\n") }
        try write(autoBinary, "a\0b\r\n")
        try write(legacy, "one\r\nchanged\r\nthree\r\n")
        try write("untracked.txt", "new\r\n")
        let changed = try reader.read(checkout, reusing: clean)
        #expect(
            Set(changed.files.map(\.name)) == [script, raw, binary, automatic, autoBinary, legacy, "untracked.txt"])
        let untracked = try #require(changed.files.first { $0.group == .untracked && $0.name == "untracked.txt" })
        #expect(try reader.patch(untracked, in: changed).unified.contains("+new\r\n"))
        let file = try #require(changed.files.first { $0.name == script })
        let patch = try reader.patch(file, in: changed)
        let oneLineEdit = ReviewFile.Stats(added: 1, removed: 1)
        #expect(patch.unified == "@@ -1,3 +1,3 @@\n one\n-two\n+changed\n three\n")
        #expect(patch.stats == oneLineEdit)
        #expect(try reader.patches([file.id], in: changed, statsOnly: true)[file.id]?.stats == oneLineEdit)
        let autoFile = try #require(changed.files.first { $0.name == automatic })
        #expect(try reader.patch(autoFile, in: changed).unified == patch.unified)
        let autoBinaryFile = try #require(changed.files.first { $0.name == autoBinary })
        #expect(try reader.patch(autoBinaryFile, in: changed).message?.contains("Binary") == true)
        let legacyFile = try #require(changed.files.first { $0.name == legacy })
        #expect(try reader.patch(legacyFile, in: changed).unified.contains("-two\r\n+changed\r\n"))
        for name in [raw, binary] {
            let control = try #require(changed.files.first { $0.name == name })
            #expect(try reader.patch(control, in: changed).stats == ReviewFile.Stats(added: 3, removed: 3))
        }

        try write(script, "one\nchanged\nthree\n")
        #expect(throws: WorkspaceError.changed) { try reader.patch(file, in: changed) }
        let samePatch = try reader.read(checkout, reusing: changed)
        #expect(samePatch.digest != changed.digest)
        #expect(samePatch.files.first { $0.name == script }?.id != file.id)

        try write(script, "one\r\ntwo\r\nthree\r\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        let modeOnly = try reader.read(checkout, reusing: samePatch)
        let executable = try #require(modeOnly.files.first { $0.name == script })
        #expect(executable.before?.mode == "100644" && executable.after?.mode == "100755")
        #expect(try reader.patch(executable, in: modeOnly).stats == ReviewFile.Stats(added: 0, removed: 0))

        try write(".git/info/attributes", "auto.txt -text\n")
        let rawAuto = try reader.read(checkout, reusing: modeOnly)
        let rawAutoFile = try #require(rawAuto.files.first { $0.name == automatic })
        #expect(rawAuto.digest != modeOnly.digest && rawAutoFile.id != autoFile.id)
        #expect(try reader.patch(rawAutoFile, in: rawAuto).stats == ReviewFile.Stats(added: 3, removed: 3))
    }

    @Test func keepsRawComparisonWhenOtherGitConversionsApply() throws {
        let fixture = try GitFixture()
        func write(_ name: String, _ text: String) throws {
            try Data(text.utf8).write(to: fixture.repository.appendingPathComponent(name))
        }
        try write("tracked", "café\n")
        try write("identifier", "$Id: literal $\n")
        try write("unencoded", "café\n")
        try fixture.git("add", "--", "tracked", "identifier", "unencoded")
        try fixture.git("commit", "-qm", "create UTF-8 index contents")
        let attributes =
            "tracked text eol=crlf working-tree-encoding=CP1252\n"
            + "identifier text eol=crlf ident\n"
            + "unencoded text eol=crlf -working-tree-encoding -ident\n"
        try Data(attributes.utf8)
            .write(to: fixture.repository.appendingPathComponent(".git/info/attributes"))
        try write("tracked", "café\r\n")
        try write("identifier", "$Id: literal $\r\n")
        try write("unencoded", "café\r\n")
        let status = try fixture.git("status", "--porcelain")
        #expect(status.contains("M tracked") && status.contains("M identifier"))

        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let snapshot = try reader.read(reader.checkout(at: fixture.repository))
        #expect(snapshot.complete && Set(snapshot.files.map(\.name)) == ["tracked", "identifier"])
        let file = try #require(snapshot.files.first { $0.group == .unstaged && $0.name == "tracked" })
        #expect(try reader.patch(file, in: snapshot).unified.contains("-café\n+café\r\n"))
        let identifier = try #require(snapshot.files.first { $0.group == .unstaged && $0.name == "identifier" })
        #expect(try reader.patch(identifier, in: snapshot).unified.contains("-$Id: literal $\n+$Id: literal $\r\n"))
    }

    @Test func firstCommitOnAnUnbornBranchClearsStagedFiles() throws {
        let fixture = try GitFixture()
        try fixture.git("switch", "--orphan", "new-history")
        try Data("first\n".utf8).write(to: fixture.repository.appendingPathComponent("first"))
        try fixture.git("add", "first")
        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let checkout = try reader.checkout(at: fixture.repository)
        let before = try reader.read(checkout)
        #expect(before.target.unborn && before.files.map(\.group) == [.staged])
        try fixture.git("commit", "-qm", "initial")
        let after = try reader.read(checkout, reusing: before)
        #expect(!after.target.unborn && after.files.isEmpty)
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
        let checkout = try reader.checkout(at: repo)
        let snapshot = try reader.read(checkout)
        #expect(snapshot.target.branch == nil)
        let link = try #require(snapshot.files.first { $0.name == "link" })
        let binary = try #require(snapshot.files.first { $0.name == "binary" })
        let staged = try #require(snapshot.files.first { $0.name == "tracked" })
        #expect(try reader.patch(link, in: snapshot).message?.contains("Target not opened") == true)
        #expect(try reader.patch(binary, in: snapshot).message?.contains("Binary") == true)
        #expect(try reader.patch(staged, in: snapshot).unified.contains("+staged"))
        #expect(snapshot.files.filter { $0.name == "intent" }.map(\.group) == [.unstaged])
        try fixture.git("config", "filter.demo.clean", driver.path)
        #expect(throws: WorkspaceError.self) { try reader.read(checkout) }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        try fixture.git("config", "--unset", "filter.demo.clean")
        try fixture.git("config", "include.path", driver.path)
        #expect(throws: WorkspaceError.self) { try reader.read(checkout) }
    }

    @Test func stagedDeletionDoesNotHideTheSameUntrackedPathOrOversizedPreview() throws {
        let fixture = try GitFixture()
        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        try fixture.git("rm", "--cached", "--", "tracked")
        try Data("new disk bytes\n".utf8).write(to: fixture.repository.appendingPathComponent("tracked"))
        try Data(repeating: 65, count: 300 * 1024).write(to: fixture.repository.appendingPathComponent("large"))
        try fixture.git("add", "--", "large")
        let snapshot = try reader.read(reader.checkout(at: fixture.repository))
        let deleted = try #require(snapshot.files.first { $0.group == .staged && $0.name == "tracked" })
        let local = try #require(snapshot.files.first { $0.group == .untracked && $0.name == "tracked" })
        let added = try #require(snapshot.files.first { $0.group == .staged && $0.name == "large" })
        #expect(try reader.patch(deleted, in: snapshot).unified == "@@ -1,1 +0,0 @@\n-base\n")
        #expect(try reader.patch(local, in: snapshot).unified == "@@ -0,0 +1,1 @@\n+new disk bytes\n")
        #expect(try reader.patch(added, in: snapshot).message == ReviewPatch.tooLarge.localizedDescription)
    }

    @Test func unknownAndOversizedEntriesNeverLookClean() throws {
        let fixture = try GitFixture()
        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let checkout = try reader.checkout(at: fixture.repository)
        let base = try fixture.git("rev-parse", "main")
        try fixture.git("update-index", "--assume-unchanged", "--", "tracked")
        try fixture.git("update-index", "--add", "--cacheinfo", "160000,\(base),module")
        let huge = fixture.repository.appendingPathComponent("huge")
        try Data(repeating: 42, count: 16 * 1024 * 1024 + 1).write(to: huge)
        let snapshot = try reader.read(checkout)
        #expect(!snapshot.complete)
        #expect(Set(snapshot.files.filter { $0.problem != nil }.map(\.name)) == ["tracked", "module", "huge"])
        #expect(throws: WorkspaceError.self) { try ReviewFile.changes(Data(":100644".utf8), group: .staged) }
        #expect(throws: WorkspaceError.self) { try ReviewFile.path(Data("../outside".utf8)) }
    }

    @Test func acceptsUnrelatedHistoriesAndRejectsRedirectedOrBusyTargets() throws {
        let fixture = try GitFixture()
        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let alias = fixture.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.repository)
        #expect(throws: WorkspaceError.self) { try reader.checkout(at: alias) }
        let other = try fixture.git("commit-tree", "HEAD^{tree}", "-m", "independent root")
        try fixture.git("switch", "-qc", "unrelated", other)
        let checkout = try reader.checkout(at: fixture.repository)
        let unrelated = try reader.read(checkout)
        #expect(unrelated.target.branch == "unrelated" && unrelated.files.isEmpty)
        let lock = fixture.repository.appendingPathComponent(".git/index.lock")
        try Data().write(to: lock)
        #expect(throws: WorkspaceError.self) { try reader.read(checkout) }
        try FileManager.default.removeItem(at: lock)
        let pointer = fixture.repository.appendingPathComponent(".git/commondir")
        try Data("../elsewhere\n".utf8).write(to: pointer)
        #expect(throws: WorkspaceError.stale) { try reader.read(checkout) }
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
        let snapshot = try reader.read(reader.checkout(at: fixture.repository))
        #expect(!snapshot.complete)
        #expect(snapshot.files.contains { $0.name == "tracked" && $0.problem?.contains("conflict") == true })
    }

    @Test func hunksKeepContextEmptyLinesAndByteDistinctUnicode() throws {
        let middle = String(repeating: "same\n", count: 11)
        let patch = try ReviewPatch(
            Data(("é\n\n" + middle + "end\n").utf8), Data(("e\u{301}\n\n" + middle + "end").utf8)
        ).unified
        #expect(patch.components(separatedBy: "@@ -").count == 3)
        #expect(patch.contains("-é\n+e\u{301}\n \n"))
        #expect(patch.hasSuffix("-end\n+end\n\\ No newline at end of file\n"))
        #expect(throws: ReviewPatch.tooLarge) { try ReviewPatch(Data(), Data(repeating: 10, count: 65_000)) }
    }

    @Test func largePatchesKeepOriginalLineNumbersAndDistinctHunkReferences() throws {
        let source = (1...10_000).map { "line \($0)\n" }.joined()
        let changed = source.replacingOccurrences(of: "line 8\n", with: "first\nsecond\n")
            .replacingOccurrences(of: "line 9999\n", with: "last\n")
        let patch = try ReviewPatch(Data(source.utf8), Data(changed.utf8))
        #expect(patch.stats.added == 3 && patch.stats.removed == 2)
        #expect(patch.changes.hunks.count == 2 && patch.changes.lines.count < 30)
        #expect(patch.fullFile?.lines.first?.text == "line 1")
        let file = ReviewFile(group: .staged, change: "Renamed", name: "new file", oldName: "old file")
        let display = patch.changes
        let first = try #require(display.lines.firstIndex { $0.old == 8 })
        let last = try #require(display.lines.firstIndex { $0.new == 10_000 })
        #expect(display.matches("LAST") == [last])
        #expect(display.matches("@@").isEmpty)
        #expect(display.matches("line 5678").isEmpty)
        let full = try #require(patch.fullFile)
        #expect(full.matches("line 5678").map { full.lines[$0].new } == [5679])
        let old = display.excerpt(IndexSet(integer: first), file: file)
        #expect(old == "old file:8 (HEAD)\n```\nline 8\n```")
        var rows = IndexSet(integersIn: first...(first + 2))
        rows.insert(last)
        let mixed = try #require(display.excerpt(rows, file: file))
        #expect(mixed.contains("old file:8 (HEAD) → new file:8-9 (index)"))
        #expect(mixed.contains("```diff\n-line 8\n+first\n+second\n```"))
        #expect(mixed.hasSuffix("new file:10000 (index)\n```\nlast\n```"))
        #expect(display.excerpt(IndexSet(integer: 0), file: file) == nil)
        let rewrite = try ReviewPatch(Data(source.utf8), Data(String(repeating: "new\n", count: 5000).utf8))
        #expect(rewrite.stats.removed == 10_000 && rewrite.changes.lines.last?.new == 5000)
    }

    @Test func fileNavigationFiltersBothSidesOfRenamesAndRetainsTheLayerOnRefresh() {
        var browser = ReviewFileBrowser()
        let rename = ReviewFile(group: .staged, change: "Renamed", name: "next.swift", oldName: "prior.swift")
        let unstaged = ReviewFile(group: .unstaged, change: "Modified", name: "next.swift")
        browser.load([("client", [rename, unstaged])])
        browser.query = "PRIOR"
        #expect(browser.matches.count == 1 && browser.current?.id == rename.id)
        browser.query = "next"
        browser.step(-1)
        #expect(browser.current?.id == unstaged.id)
        let refreshed = ReviewFile(group: .unstaged, change: "Modified", name: "next.swift")
        let duplicate = ReviewFile(group: .unstaged, change: "Modified", name: "next.swift")
        browser.load([("api", [duplicate]), ("client", [rename, refreshed])])
        #expect(browser.current?.id == refreshed.id)
        #expect(browser.fileCount == 2)
        browser.query = "api/next"
        #expect(browser.current?.id == duplicate.id && browser.root == "api" && !browser.shows("client"))
        browser.query = "missing"
        #expect(browser.current == nil)
    }
}
