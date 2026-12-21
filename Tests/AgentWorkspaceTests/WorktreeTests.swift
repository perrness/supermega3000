import Foundation
import Testing

@testable import AgentWorkspace

final class GitFixture: Sendable {
    let root = URL(fileURLWithPath: "/private/tmp/aw-git-\(UUID())", isDirectory: true)
    var repository: URL { root.appendingPathComponent("-original repo ; #()", isDirectory: true) }
    var support: URL { root.appendingPathComponent("App Support", isDirectory: true) }
    var environment: [String: String] {
        [
            "HOME": root.path, "TMUX_TMPDIR": root.path, "SHELL": "/bin/sh",
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_ALLOW_PROTOCOL": "",
        ]
    }

    init() throws {
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try git("init", "-q", "-b", "main", repository.path, at: root)
        try Data("base\n".utf8).write(to: repository.appendingPathComponent("tracked"))
        try Data("ignored/\n".utf8).write(to: repository.appendingPathComponent(".gitignore"))
        try git("add", "--", "tracked", ".gitignore")
        try git("commit", "-qm", "base")
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func manager(_ git: GitClient = GitClient(), environment: [String: String]? = nil) -> SessionManager {
        SessionManager(environment: environment ?? self.environment, store: WorkspaceStore(location: support), git: git)
    }

    @discardableResult
    func git(_ arguments: String..., at directory: URL? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.environment = environment
        process.arguments =
            [
                "--no-pager", "-c", "core.hooksPath=/dev/null", "-c", "user.name=Fixture",
                "-c", "user.email=fixture@example.invalid", "-C", (directory ?? repository).path,
            ] + arguments
        let timeout = 15
        let output: CommandOutput
        do {
            output = try CommandOutput(process, timeout: TimeInterval(timeout))
        } catch CommandOutput.Failure.timeout {
            throw WorkspaceError("Disposable git \(arguments.first ?? "") timed out after \(timeout) seconds.")
        }
        try #require(output.status == 0, "Disposable git \(arguments.first ?? "") failed")
        return String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    func script(_ path: URL, _ contents: String) throws {
        try Data("#!/bin/sh\n\(contents)\n".utf8).write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
    }

    func create(_ task: WorkspaceTask = .explore, base name: String = "main") async throws -> ManagedWorktree {
        let manager = manager()
        let plan = try await manager.preview(task: task, at: repository)
        let base = try #require(plan.bases.first { $0.name == name })
        let saved = try await manager.create(plan, from: base)
        return try #require(saved.workspace(for: task))
    }
}

struct WorktreeTests {
    @Test func usesCommittedBaseAndStableTaskAcrossRelaunchWithoutTouchingTheOriginal() async throws {
        let fixture = try GitFixture()
        let manager = fixture.manager()
        let alias = fixture.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.repository)
        try fixture.git("branch", "release/v1")
        let tracked = fixture.repository.appendingPathComponent("tracked")
        try Data("new main\n".utf8).write(to: tracked)
        try fixture.git("commit", "-qam", "advance main")
        try Data("staged\n".utf8).write(to: tracked)
        try fixture.git("add", "tracked")
        try Data("unstaged\n".utf8).write(to: tracked)
        try Data("private\n".utf8).write(to: fixture.repository.appendingPathComponent("untracked"))
        try fixture.script(fixture.repository.appendingPathComponent(".git/hooks/post-checkout"), "exit 42")

        let task = WorkspaceTask(cloudID: UUID(), issueID: 123)
        let plan = try await manager.preview(task: task, at: alias)
        #expect(plan.task.source == task && plan.task.belongs(to: plan.repository))
        #expect(plan.repository.path == fixture.repository.path)
        #expect(plan.branch == "aw/jira-\(task.id.suffix(20))")
        #expect(plan.path == fixture.root.path + "/original-repo-jira-\(task.id.suffix(20))")
        #expect(!plan.path.hasPrefix(fixture.repository.path + "/"))
        #expect(try fixture.git("worktree", "list", "--porcelain").components(separatedBy: "worktree ").count == 2)
        let base = try #require(plan.bases.first { $0.name == "release/v1" })
        let saved = try await manager.create(plan, from: base)
        let tree = try #require(saved.workspace(for: task))
        let reopened = fixture.manager()
        let reused = try await reopened.create(plan, from: base)
        #expect(reused.worktrees == [tree])
        #expect(try await reopened.inspect(tree).integrated == true)
        #expect(try fixture.git("symbolic-ref", "--short", "HEAD", at: tree.url) == plan.branch)
        #expect(try fixture.git("rev-parse", "HEAD", at: tree.url) == base.tip)
        #expect(try String(contentsOf: tree.url.appendingPathComponent("tracked"), encoding: .utf8) == "base\n")
        #expect(try fixture.git("symbolic-ref", "--short", "HEAD") == "main")
        #expect(try fixture.git("status", "--porcelain") == "MM tracked\n?? untracked")
        #expect(try fixture.git("show", ":tracked") == "staged")
        #expect(try String(contentsOf: tracked, encoding: .utf8) == "unstaged\n")
    }

    @Test func refusesInvalidOrChangedBasesOccupiedPathsAndBranchesAlreadyInUse() async throws {
        let fixture = try GitFixture()
        let manager = fixture.manager()
        let plan = try await manager.preview(task: .explore, at: fixture.repository)
        let initial = try #require(plan.bases.first)
        await #expect(throws: WorkspaceError.changed) {
            try await manager.create(plan, from: LocalBranch(name: "--orphan", tip: initial.tip))
        }
        try fixture.git("commit", "--allow-empty", "-qm", "advanced")
        await #expect(throws: WorkspaceError.changed) { try await manager.create(plan, from: initial) }
        let fresh = try await manager.preview(task: .explore, at: fixture.repository)
        let base = try #require(fresh.bases.first)
        let destination = URL(fileURLWithPath: fresh.path, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        await #expect(throws: WorkspaceError.self) { try await manager.create(fresh, from: base) }
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: fixture.repository)
        await #expect(throws: WorkspaceError.self) { try await manager.create(fresh, from: base) }
        #expect(try fixture.git("branch", "--list", plan.branch).isEmpty)
        try FileManager.default.removeItem(at: destination)
        let other = fixture.root.appendingPathComponent("someone else's tree")
        try fixture.git("worktree", "add", "-qb", fresh.branch, "--", other.path, base.tip)
        await #expect(throws: WorkspaceError.self) { try await manager.create(fresh, from: base) }
        #expect(try fixture.git("rev-parse", "HEAD", at: other) == base.tip)
        #expect(try await manager.catalog().worktrees.isEmpty)
        try fixture.git("branch", "aw/03-TRY-A-CHANGE")
        let numbered = try await manager.preview(task: .change, at: fixture.repository)
        #expect(numbered.branch == "aw/03-try-a-change-2")
        #expect(!FileManager.default.fileExists(atPath: numbered.path))
    }

    @Test func leavesPartialAddForManualRecoveryAndNeverAdoptsIt() async throws {
        let fixture = try GitFixture()
        let wrapper = fixture.root.appendingPathComponent("fail after add")
        try fixture.script(
            wrapper,
            """
            /usr/bin/git "$@" || exit $?
            for arg do
              if [ "$arg" = add ]; then exit 1; fi
            done
            """)
        let manager = fixture.manager(GitClient(executable: wrapper))
        let plan = try await manager.preview(task: .change, at: fixture.repository)
        let base = try #require(plan.bases.first)
        await #expect(throws: WorkspaceError.self) { try await manager.create(plan, from: base) }
        let folder = URL(fileURLWithPath: plan.path)
        #expect(try fixture.git("symbolic-ref", "--short", "HEAD", at: folder) == plan.branch)
        await #expect(throws: WorkspaceError.self) { try await fixture.manager().create(plan, from: base) }
        #expect(try await manager.catalog().worktrees.isEmpty)
        #expect(try fixture.git("rev-parse", "HEAD", at: folder) == base.tip)
    }

    @Test func refusesMovedReplacedOrForeignResourcesAndPreservesStaleRecords() async throws {
        let fixture = try GitFixture()
        let manager = fixture.manager()
        let tree = try await fixture.create()
        let moved = fixture.root.appendingPathComponent("moved")
        try fixture.git("worktree", "move", "--", tree.path, moved.path)
        await #expect(throws: WorkspaceError.self) { try await manager.inspect(tree) }
        #expect(!FileManager.default.fileExists(atPath: tree.path))
        try FileManager.default.createSymbolicLink(at: tree.url, withDestinationURL: fixture.repository)
        await #expect(throws: WorkspaceError.self) { try await manager.inspect(tree) }
        try FileManager.default.removeItem(at: tree.url)
        let other = try GitFixture()
        try other.git("worktree", "add", "-qb", tree.branch, "--", tree.path, "main")
        await #expect(throws: WorkspaceError.self) { try await manager.inspect(tree) }
        try FileManager.default.moveItem(at: fixture.repository, to: fixture.root.appendingPathComponent("old"))
        try fixture.git("init", "-q", "-b", "main", fixture.repository.path, at: fixture.root)
        await #expect(throws: WorkspaceError.stale) {
            try await manager.preview(task: .change, at: fixture.repository, expecting: tree.repository)
        }
        #expect(try await fixture.manager().catalog().worktrees == [tree])
        #expect(try await manager.forget(tree).worktrees.isEmpty)
        #expect(try other.git("symbolic-ref", "--short", "HEAD", at: tree.url) == tree.branch)
    }

    @Test func rejectsConfiguredCommandsAndStoresInsideTheOriginal() async throws {
        let fixture = try GitFixture()
        let nested = SessionManager(
            environment: fixture.environment,
            store: WorkspaceStore(location: fixture.repository.appendingPathComponent("Support")))
        await #expect(throws: WorkspaceError.self) { try await nested.preview(task: .change, at: fixture.repository) }
        #expect(try fixture.git("status", "--porcelain").isEmpty)
        try fixture.git("config", "hook.fixture.command", "/usr/bin/false")
        try fixture.git("config", "hook.fixture.event", "post-checkout")
        await #expect(throws: WorkspaceError.self) {
            try await fixture.manager().preview(task: .change, at: fixture.repository)
        }
    }

    @Test func refusesRemovalWhenSessionsOrCatalogCannotBeVerified() async throws {
        let fixture = try GitFixture()
        let tree = try await fixture.create()
        let clean = try await fixture.manager().inspect(tree)
        var unavailable = fixture.environment
        unavailable["PATH"] = fixture.root.path
        unavailable["SHELL"] = fixture.root.appendingPathComponent("missing").path
        await #expect(throws: WorkspaceError.sessions) {
            try await fixture.manager(environment: unavailable).remove(clean)
        }
        let file = fixture.support.appendingPathComponent("workspaces-v1.json")
        let damaged = Data("{".utf8)
        try damaged.write(to: file)
        await #expect(throws: WorkspaceError.self) { try await fixture.manager().remove(clean) }
        #expect(try Data(contentsOf: file) == damaged)
        #expect(try fixture.git("symbolic-ref", "--short", "HEAD", at: tree.url) == tree.branch)
    }

    @Test(.enabled(if: PrivateTmux.available))
    func protectsNestedGitHistoryEvenWhenTheOuterStatusIsClean() async throws {
        let fixture = try GitFixture()
        let folder = "tracked folder"
        let subdirectory = fixture.repository.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: false)
        try Data("base".utf8).write(to: subdirectory.appendingPathComponent("one"))
        try FileManager.default.createSymbolicLink(
            at: subdirectory.appendingPathComponent("alias"), withDestinationURL: fixture.repository)
        try fixture.git("add", "--", folder)
        try fixture.git("commit", "-qm", "track the subdirectory")
        let tree = try await fixture.create()
        let manager = fixture.manager()
        let clean = try await manager.inspect(tree)
        let inner = tree.url.appendingPathComponent(folder)
        try fixture.git("init", "-q", "-b", "inner", at: inner)
        try fixture.git("add", "--", "one", at: inner)
        try fixture.git("commit", "-qm", "only in the nested repository", at: inner)
        let tip = try fixture.git("rev-parse", "HEAD", at: inner)
        #expect(try await manager.inspect(tree) == clean)
        await #expect(throws: WorkspaceError.self) { try await manager.remove(clean) }
        #expect(try fixture.git("rev-parse", "HEAD", at: inner) == tip)
        try FileManager.default.moveItem(
            at: inner.appendingPathComponent(".git"), to: fixture.root.appendingPathComponent("saved inner repo"))
        #expect(try await manager.remove(clean).worktrees.isEmpty)
        #expect(try fixture.git("symbolic-ref", "--short", "HEAD") == "main")
    }

    @Test(.enabled(if: PrivateTmux.available))
    func refreshesIgnoredStagedUntrackedUnstagedAndHiddenChangesAfterConfirmation() async throws {
        let fixture = try GitFixture()
        let manager = fixture.manager()
        let tree = try await fixture.create()
        let clean = try await manager.inspect(tree)
        #expect(clean.removalBlock == nil)
        let ignored = tree.url.appendingPathComponent("ignored")
        try FileManager.default.createDirectory(at: ignored, withIntermediateDirectories: false)
        let file = ignored.appendingPathComponent("local")
        try Data("keep".utf8).write(to: file)
        #expect(try fixture.git("status", "--porcelain", at: tree.url).isEmpty)
        #expect(try await manager.inspect(tree).changes == ["Ignored"])
        await #expect(throws: WorkspaceError.self) { try await manager.remove(clean) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "keep")
        try FileManager.default.removeItem(at: ignored)
        let tracked = tree.url.appendingPathComponent("tracked")
        try fixture.git("update-index", "--assume-unchanged", "tracked", at: tree.url)
        try Data("hidden".utf8).write(to: tracked)
        await #expect(throws: WorkspaceError.self) { try await manager.remove(clean) }
        try fixture.git("update-index", "--no-assume-unchanged", "tracked", at: tree.url)
        try fixture.git("add", "tracked", at: tree.url)
        try Data("unstaged".utf8).write(to: tracked)
        try Data().write(to: tree.url.appendingPathComponent("-a\nb"))
        #expect(try await manager.inspect(tree).changes == ["Untracked", "Staged", "Unstaged"])
        await #expect(throws: WorkspaceError.self) { try await manager.remove(clean) }
        #expect(try String(contentsOf: tracked, encoding: .utf8) == "unstaged")
    }

    @Test(.enabled(if: PrivateTmux.available))
    func removalRequiresActualAncestryUnchangedTipsAndAnUnlockedOriginalBranch() async throws {
        let fixture = try GitFixture()
        let manager = fixture.manager()
        try fixture.git("branch", "integration")
        let tree = try await fixture.create(base: "integration")
        let before = try await manager.inspect(tree)
        try fixture.git("worktree", "lock", "--reason", "in use\nelsewhere", tree.path)
        await #expect(throws: WorkspaceError.self) { try await manager.remove(before) }
        try fixture.git("worktree", "unlock", tree.path)
        try fixture.git("branch", "-m", "renamed", at: tree.url)
        let renamed = try await manager.inspect(tree)
        #expect(renamed.actualBranch == "renamed" && renamed.removalBlock != nil)
        await #expect(throws: WorkspaceError.self) { try await manager.remove(before) }
        try fixture.git("branch", "-m", tree.branch, at: tree.url)
        try fixture.git("commit", "-qm", "only in tree", "--allow-empty", at: tree.url)
        let ahead = try await manager.inspect(tree)
        #expect(ahead.changes.isEmpty && ahead.integrated == false)
        await #expect(throws: WorkspaceError.self) { try await manager.remove(before) }
        await #expect(throws: WorkspaceError.self) { try await manager.remove(ahead) }
        try fixture.git("update-ref", "refs/heads/integration", ahead.tip, tree.base.tip)
        await #expect(throws: WorkspaceError.changed) { try await manager.remove(before) }
        let safe = try await manager.inspect(tree)
        #expect(safe.integrated == true)
        #expect(try await manager.remove(safe).worktrees.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: tree.path))
        #expect(try fixture.git("rev-parse", "refs/heads/" + tree.branch) == ahead.tip)
        #expect(try await manager.preview(task: tree.task, at: fixture.repository).branch == tree.branch + "-2")
    }

    @Test(.enabled(if: PrivateTmux.available))
    @MainActor func restoresLaunchChoicesAndProtectsDetachedShellsAcrossFailedRestarts() async throws {
        let fixture = try GitFixture()
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        var inherited = tmux.environment
        inherited["GIT_DIR"] = fixture.repository.appendingPathComponent(".git").path
        inherited["GIT_WORK_TREE"] = fixture.repository.path
        inherited["GIT_CONFIG_GLOBAL"] = "/dev/null"
        inherited["GIT_CONFIG_NOSYSTEM"] = "1"
        let manager = fixture.manager(environment: inherited)
        let tree = try await fixture.create(WorkspaceTask(cloudID: UUID(), issueID: 88))
        let clean = try await manager.inspect(tree)
        let terminal = TerminalController(manager: manager)
        defer { terminal.detach() }
        await terminal.reloadWorkspaces()
        await terminal.selectRepository(at: fixture.repository)
        terminal.select(tree.task)
        #expect(terminal.directory?.path == tree.path)
        terminal.resize(to: tmux.size, for: terminal.connectionID)
        await terminal.start(terminal.launchRequest())
        let first = try #require(terminal.selected)
        let pid = try tmux.pid(first)
        #expect(first.worktreeID == tree.id)
        #expect(try tmux.command(first.socket, ["display-message", "-p", "#{pane_current_path}"]) == tree.path)
        try tmux.command(first.socket, ["send-keys", "-t", "=workspace:", "git branch --show-current", "Enter"])
        try await waitUntil {
            (try? tmux.command(first.socket, ["capture-pane", "-pt", "=workspace:"]))?.contains(tree.branch) == true
        }
        terminal.select(.explore)
        #expect(terminal.directory == fixture.repository && terminal.launchWorkspace == nil)
        await #expect(throws: WorkspaceError.inUse) { try await manager.remove(clean) }

        let missing = GitClient(executable: fixture.root.appendingPathComponent("no-git"))
        let offline = fixture.manager(missing, environment: tmux.environment)
        let restored = try #require(try await offline.discover().first)
        _ = try await offline.attachment(to: restored)
        await #expect(throws: WorkspaceError.self) {
            try await offline.restart(restored, size: tmux.size, observe: false)
        }
        try fixture.git("branch", "-m", "changed", at: tree.url)
        await #expect(throws: WorkspaceError.self) {
            try await manager.restart(restored, size: tmux.size, observe: false)
        }
        #expect(try tmux.pid(first) == pid)
        try fixture.git("branch", "-m", tree.branch, at: tree.url)
        let second = try await manager.start(task: restored.task, program: .shell, plan: .saved(tree), size: tmux.size)
        #expect(second.id != first.id)
        try await manager.stop(restored)
        await #expect(throws: WorkspaceError.inUse) { try await manager.remove(clean) }
        try await manager.stop(second)
        let manual = try await tmux.startLegacy(.change, in: tree.url)
        await #expect(throws: WorkspaceError.inUse) { try await manager.remove(clean) }
        try await tmux.manager.stop(manual)
        #expect(try await manager.remove(clean).worktrees.isEmpty)
    }
}
