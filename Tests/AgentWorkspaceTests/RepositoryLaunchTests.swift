import Foundation
import Testing

@testable import AgentWorkspace

struct RepositoryLaunchTests {
    @Test func taskNamesAreReadableBoundedSingleComponents() throws {
        let jira = WorkspaceTask(cloudID: UUID(), issueID: 123)
        #expect(jira.suggestedName(key: "API-53", title: "Fix / login: På nytt…") == "api-53-fix-login-pa-nytt")
        let remote = try #require(GitHubRepository(remote: "git@github.com:team/repo"))
        let task = WorkspaceTask(github: remote, number: 42)
        #expect(task.suggestedName(key: "#42", title: "../../ 🐞 Fix! $(Test); 'Bad'") == "42-fix-test-bad")
        #expect(WorkspaceTask.explore.suggestedName() == "01-explore-the-codebase")
        let longName = task.suggestedName(key: "#42", title: String(repeating: "/long ", count: 1000))
        #expect(longName.hasPrefix("42-long-") && longName.utf8.count <= 80 && !longName.hasSuffix("-"))
        for invalid in ["", "..", "/outside", "a/b", "foo\n", "xyz.lock", "foo--bar", "x-"] {
            #expect(!GitName.valid(invalid))
        }
    }

    @MainActor @Test func remembersRepoAcrossTasksAndRelaunchAndScopesWorktreesToEachCheckout() async throws {
        let a = try GitFixture()
        let b = try GitFixture()
        let manager = a.manager()
        let terminal = TerminalController(manager: manager)
        let task = WorkspaceTask(cloudID: UUID(), issueID: 82)
        terminal.select(task)
        #expect(terminal.directory == nil)
        #expect(throws: WorkspaceError.self) { try terminal.plan() }
        await terminal.selectRepository(at: a.repository)
        let first = try #require(terminal.repository)
        #expect(first.path == a.repository.path)
        #expect(terminal.directory?.path == a.repository.path)
        let firstTask = terminal.task
        #expect(firstTask.source == task && firstTask.belongs(to: first))
        #expect(terminal.checkout?.current?.name == "main")
        #expect(terminal.launchMode == .current)
        terminal.launchMode = .worktree
        guard case .worktree(let preview, let base) = try terminal.plan(suggestedName: "api-82-login") else {
            Issue.record("Expected an automatic worktree preview")
            return
        }
        #expect(preview.path == a.root.path + "/original-repo-api-82-login")
        #expect(preview.branch == "aw/api-82-login" && base.name == "main")
        #expect(!FileManager.default.fileExists(atPath: preview.path))
        terminal.applyCatalog(try await manager.create(preview, from: base))
        let firstTree = try #require(terminal.launchWorkspace)
        terminal.launchMode = .current
        #expect(terminal.launchWorkspace == nil && terminal.directory?.path == a.repository.path)
        terminal.select(.explore)
        #expect(terminal.directory?.path == a.repository.path)
        terminal.select(task)
        #expect(terminal.directory?.path == firstTree.path)
        await terminal.selectRepository(at: b.repository)
        let second = try #require(terminal.repository)
        #expect(terminal.task != firstTask && terminal.task.source == task && terminal.task.belongs(to: second))
        #expect(terminal.launchWorkspace == nil)
        #expect(terminal.directory?.path == second.path)
        let secondPlan = try await manager.preview(task: terminal.task, at: second.url, name: "api-82-login")
        let secondBase = try #require(secondPlan.bases.first)
        terminal.applyCatalog(try await manager.create(secondPlan, from: secondBase))
        let secondTree = try #require(terminal.launchWorkspace)
        #expect(secondTree.id != firstTree.id)
        #expect(terminal.catalog.workspace(for: task) == nil)
        #expect(try await manager.inspect(firstTree).workspace == firstTree)
        #expect(try await manager.inspect(secondTree).workspace == secondTree)
        let restored = TerminalController(manager: a.manager())
        await restored.reloadWorkspaces()
        #expect(restored.repository == second && restored.catalog.repositories == [second, first])
        restored.select(task)
        #expect(restored.directory?.path == secondTree.path)
        await restored.selectRepository(at: first.url, expecting: first)
        #expect(restored.launchWorkspace == firstTree)
        let remote = try #require(GitHubRepository(remote: "git@github.com:team/repo"))
        let issue = WorkspaceTask(github: remote, number: 2)
        restored.select(issue)
        let firstIssue = restored.task
        let firstLocal = restored.contextualTask(.explore)
        await restored.selectRepository(at: second.url, expecting: second)
        #expect(restored.task == WorkspaceTask(repository: second))
        #expect(restored.task != WorkspaceTask(repository: first))
        #expect(WorkspaceTask(metadata: restored.task.id) == restored.task)
        restored.select(issue)
        #expect(restored.task != firstIssue && restored.task.source == firstIssue.source)
        #expect(restored.contextualTask(.explore) != firstLocal)
        #expect(restored.contextualTask(.explore).suggestedName() == firstLocal.suggestedName())
        #expect(WorkspaceTask(metadata: firstLocal.id) == firstLocal)
        await restored.selectRepository(at: nil)
        #expect(restored.repository == nil)
        #expect(try await manager.catalog().activeRepository == nil)
        #expect(try await manager.forget(firstTree).worktrees == [secondTree])
    }

    @Test(.enabled(if: PrivateTmux.available))
    @MainActor func legacyPanesCanResumeButRestartMustIdentifyARealRepository() async throws {
        let fixture = try GitFixture()
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let manager = fixture.manager(environment: tmux.environment)
        let task = WorkspaceTask(cloudID: UUID(), issueID: 314)
        let old = try await tmux.startLegacy(task, in: fixture.repository)
        let manual = try await tmux.startLegacy(.explore)
        let pid = try tmux.pid(manual)
        let terminal = TerminalController(manager: manager)
        defer { terminal.detach() }
        await terminal.reloadWorkspaces()
        await terminal.refresh()
        terminal.resume(manual)
        await #expect(throws: WorkspaceError.self) {
            try await manager.restart(manual, size: tmux.size, observe: false)
        }
        #expect(try tmux.pid(manual) == pid)
        let upgraded = try await manager.restart(old, size: tmux.size, observe: false)
        await terminal.reloadWorkspaces()
        await terminal.refresh()
        terminal.resume(upgraded)
        #expect(terminal.repository?.path == fixture.repository.path)
        #expect(upgraded.task.source == task && upgraded.task.repositoryID == terminal.repositoryTask?.id)
        #expect(upgraded.task != task && upgraded.id != old.id)
        let tree = try await fixture.create(task)
        let linked = try await tmux.startLegacy(task, in: tree.url, worktreeID: tree.id)
        let restarted = try await manager.restart(linked, size: tmux.size, observe: false)
        #expect(restarted.task == upgraded.task && restarted.worktreeID == tree.id)
        #expect(restarted.directory.path == tree.path)
        #expect(try tmux.pid(upgraded) != tmux.pid(restarted))
    }

    @Test func preservesOldCatalogAndLegacyRegisteredCheckoutAndRejectsEscapedDestinations() async throws {
        let fixture = try GitFixture()
        let manager = fixture.manager()
        let repository = try LocalRepository(path: fixture.repository.path)
        let parent = fixture.support.appendingPathComponent("Worktrees")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let url = parent.appendingPathComponent("local-01", isDirectory: true)
        try fixture.git("worktree", "add", "-qb", "aw/local-01", "--", url.path, "main")
        let base = LocalBranch(name: "main", tip: try fixture.git("rev-parse", "HEAD"))
        let old = try ManagedWorktree(
            id: UUID(), task: .explore, repository: repository, base: base, branch: "aw/local-01",
            path: url.path, directory: DirectoryID(url.path),
            admin: DirectoryID(fixture.git("rev-parse", "--absolute-git-dir", at: url)))
        let file = fixture.support.appendingPathComponent("workspaces-v1.json")
        let oldData = try JSONEncoder().encode(WorkspaceCatalog(worktrees: [old]))
        try oldData.write(to: file)
        #expect(try await manager.catalog().worktrees == [old])
        _ = try await manager.selectRepository(at: fixture.repository)
        #expect(try await manager.inspect(old).integrated == true)
        let escaped = ManagedWorktree(
            id: old.id, task: old.task, repository: repository, base: base, branch: old.branch,
            path: fixture.root.path + "/original-repo-../local-01", directory: old.directory, admin: old.admin)
        try JSONEncoder().encode(WorkspaceCatalog(worktrees: [escaped])).write(to: file)
        await #expect(throws: WorkspaceError.self) { try await manager.catalog() }
        #expect(try fixture.git("branch", "--show-current", at: url) == "aw/local-01")
    }

    @Test(.enabled(if: PrivateTmux.available))
    @MainActor func agentRunsInRepoThenOnNewBranchThenInNamedSiblingAndResumesAcrossRepoSwitch() async throws {
        let fixture = try GitFixture()
        let other = try GitFixture()
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        var env = tmux.environment
        env["PATH"] = tmux.folder.path + ":" + (env["PATH"] ?? "")
        env["GIT_DIR"] = other.repository.appendingPathComponent(".git").path
        env["GIT_WORK_TREE"] = other.repository.path
        for tool in ["codex", "copilot"] {
            try fixture.script(
                tmux.folder.appendingPathComponent(tool),
                """
                test -z "$GIT_DIR" && test -z "$GIT_WORK_TREE" || exit 1
                echo "stub-$0:$(/usr/bin/git branch --show-current)"
                exec /bin/cat
                """)
        }
        let manager = fixture.manager(environment: env)
        let terminal = TerminalController(manager: manager)
        defer { terminal.detach() }
        let repo = try LocalRepository(path: fixture.repository.path)
        let remote = try #require(GitHubRepository(remote: "git@github.com:team/repo"))
        let task = WorkspaceTask(github: remote, number: 42)
        let name = task.suggestedName(key: "#42", title: "Fix login")
        await terminal.selectRepository(at: fixture.repository)
        terminal.select(task)
        terminal.program = .codex
        terminal.resize(to: tmux.size, for: terminal.connectionID)
        await terminal.start(terminal.launchRequest(suggestedName: name))
        let main = try #require(terminal.selected, "\(terminal.errorMessage ?? "")")
        let pid = try tmux.pid(main)
        #expect(main.directory.path == repo.path && main.worktreeID == nil)
        #expect(main.task.belongs(to: repo) && main.task.source == task)
        #expect(try tmux.command(main.socket, ["display-message", "-p", "#{pane_current_path}"]) == repo.path)
        #expect(try fixture.git("branch", "--show-current") == "main")
        terminal.select(task)
        terminal.launchMode = .branch
        let tracked = fixture.repository.appendingPathComponent("tracked")
        try Data("staged edit\n".utf8).write(to: tracked)
        try fixture.git("add", "tracked")
        try Data("unstaged edit\n".utf8).write(to: tracked)
        terminal.resize(to: tmux.size, for: terminal.connectionID)
        await terminal.start(terminal.launchRequest(suggestedName: name))
        let branch = try #require(terminal.selected, "\(terminal.errorMessage ?? "")")
        #expect(branch.directory.path == repo.path && branch.worktreeID == nil)
        #expect(try fixture.git("branch", "--show-current") == "aw/42-fix-login")
        #expect(try fixture.git("show", ":tracked") == "staged edit")
        #expect(try String(contentsOf: tracked, encoding: .utf8) == "unstaged edit\n")
        #expect(try fixture.git("worktree", "list", "--porcelain").components(separatedBy: "worktree ").count == 2)
        terminal.select(task)
        terminal.launchMode = .worktree
        terminal.program = .copilot
        terminal.launchBase = try #require(terminal.checkout?.branches.first { $0.name == "main" })
        terminal.resize(to: tmux.size, for: terminal.connectionID)
        await terminal.start(terminal.launchRequest(suggestedName: name))
        let linked = try #require(terminal.selected, "\(terminal.errorMessage ?? "")")
        let tree = try #require(terminal.workspace)
        #expect(linked.directory.path == fixture.root.path + "/original-repo-42-fix-login")
        #expect(linked.worktreeID == tree.id)
        #expect(try tmux.command(linked.socket, ["display-message", "-p", "#{pane_current_path}"]) == tree.path)
        #expect(try fixture.git("branch", "--show-current", at: tree.url) == "aw/42-fix-login-2")
        #expect(try fixture.git("branch", "--show-current") == "aw/42-fix-login")
        #expect(try String(contentsOf: tree.url.appendingPathComponent("tracked"), encoding: .utf8) == "base\n")
        #expect(try await manager.discover().count == 3)
        terminal.select(task)
        #expect(terminal.launchMode == .worktree && terminal.launchWorkspace == tree)
        terminal.resize(to: tmux.size, for: terminal.connectionID)
        await terminal.start(terminal.launchRequest(suggestedName: "42-new-title"))
        #expect(terminal.selected?.worktreeID == tree.id)
        #expect(try await manager.catalog().worktrees == [tree])
        await terminal.selectRepository(at: other.repository)
        #expect(terminal.selected == nil && terminal.directory?.path == other.repository.path)
        #expect(!terminal.belongsToRepository(linked) && !terminal.belongsToRepository(main))
        terminal.resume(main)
        #expect(terminal.repository == repo && terminal.task == main.task)
        #expect(terminal.selected?.id == main.id && terminal.selected?.directory.path == repo.path)
        #expect(terminal.reviewContext.checkout?.path == repo.path)
        #expect(try tmux.pid(main) == pid)
        terminal.resume(linked)
        #expect(terminal.workspace?.id == tree.id)
        #expect(terminal.reviewContext.checkout?.managed == tree)
        let status = try await manager.inspect(tree)
        await #expect(throws: WorkspaceError.inUse) { try await manager.remove(status) }
    }

    @Test(.enabled(if: PrivateTmux.available))
    @MainActor func noMutationOnMissingToolsOrStaleBranchAndNoFallbackForReplacedRepo() async throws {
        let fixture = try GitFixture()
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        var env = tmux.environment
        let path = try #require(TerminalLaunch.find("tmux", in: env["PATH"] ?? ""))
        try FileManager.default.createSymbolicLink(atPath: tmux.folder.path + "/tmux", withDestinationPath: path)
        env["PATH"] = tmux.folder.path
        env["SHELL"] = "/missing/shell"
        let manager = fixture.manager(environment: tmux.environment)
        let terminal = TerminalController(manager: manager)
        await terminal.selectRepository(at: fixture.repository)
        let repository = try #require(terminal.repository)
        let task = terminal.task
        await #expect(throws: WorkspaceError.changed) {
            try await manager.start(task: .explore, program: .shell, plan: .checkout(repository), size: tmux.size)
        }
        let broken = fixture.manager(environment: env)
        for mode in [TerminalController.LaunchMode.branch, .worktree] {
            terminal.launchMode = mode
            let plan = try terminal.plan()
            await #expect(throws: LaunchError.self) {
                try await broken.start(task: task, program: .codex, plan: plan, size: tmux.size)
            }
        }
        terminal.launchMode = .branch
        let stalePlan = try terminal.plan()
        try fixture.git("commit", "--allow-empty", "-qm", "new head")
        await #expect(throws: WorkspaceError.changed) {
            try await manager.start(task: task, program: .shell, plan: stalePlan, size: tmux.size)
        }
        #expect(try fixture.git("branch", "--list") == "* main")
        #expect(try await manager.catalog().worktrees.isEmpty)
        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        await review.open(terminal.reviewContext)
        #expect(review.snapshot?.target.checkout.repository == repository)
        try FileManager.default.moveItem(at: fixture.repository, to: fixture.root.appendingPathComponent("moved"))
        try fixture.git("init", "-q", "-b", "main", fixture.repository.path, at: fixture.root)
        await review.open(terminal.reviewContext)
        #expect(review.snapshot == nil && review.stale != nil)
        await #expect(throws: WorkspaceError.stale) {
            try await manager.start(task: task, program: .shell, plan: .checkout(repository), size: tmux.size)
        }
        #expect(try await manager.discover().isEmpty)
    }
}
