import Foundation
import Testing

@testable import AgentWorkspace

@MainActor
struct SidebarTasksTests {
    @Test func runningSessionsUseIssueKeysFromTheMatchingProvider() throws {
        let repo = try #require(GitHubRepository(remote: "https://github.com/team/app"))
        let other = try #require(GitHubRepository(remote: "https://github.com/another/app"))
        let issue = GitHubIssue(repository: repo, number: 42, title: "Test", body: "")
        let assignment = JiraIssue(
            id: WorkspaceTask(cloudID: UUID(), issueID: 42), number: 42, key: "DEV-7",
            summary: "Test", status: "Open", project: nil)
        let checkout = try #require(WorkspaceTask(metadata: "repo-v1-" + String(repeating: "a", count: 64)))
        func key(_ task: WorkspaceTask) -> String? {
            task.scoped(to: checkout).issueKey(jira: [assignment], github: [issue])
        }
        #expect(key(issue.id) == "#42")
        #expect(key(assignment.id) == "DEV-7")
        #expect(key(WorkspaceTask(github: other, number: 42)) == nil)
        #expect(key(WorkspaceTask(cloudID: UUID(), issueID: 42)) == nil)
        #expect(key(.explore) == nil)
        #expect(issue.id.issueKey(jira: [], github: []) == nil)
    }

    @Test(.enabled(if: PrivateTmux.available))
    func sessionBranchesFollowEachCheckoutAndMissingFoldersDoNotBlockResume() async throws {
        let fixture = try GitFixture()
        let other = try GitFixture()
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let manager = fixture.manager(environment: tmux.environment)
        let tree = try await fixture.create(.change)
        let terminal = TerminalController(manager: manager)
        defer { terminal.detachAll() }
        let plan = LaunchPlan.checkout(tree.repository)
        let main = try await manager.start(task: tree.task, program: .shell, plan: plan, size: tmux.size)
        let shared = try await manager.start(task: tree.task, program: .shell, plan: plan, size: tmux.size)
        let linked = try await manager.start(task: tree.task, program: .shell, plan: .saved(tree), size: tmux.size)
        try other.git("switch", "-qc", "feature/other")
        await terminal.selectRepository(at: other.repository)
        let repo = try #require(terminal.repository)
        let separate = try await manager.start(
            task: WorkspaceTask(repository: repo), program: .shell, plan: .checkout(repo), size: tmux.size)
        await terminal.refresh()
        try await waitUntil { terminal.sessionBranches.count == 4 }
        #expect(terminal.sessionBranches[main.id] == "main")
        #expect(terminal.sessionBranches[shared.id] == "main")
        #expect(terminal.sessionBranches[linked.id] == tree.branch)
        #expect(terminal.sessionBranches[separate.id] == "feature/other")
        terminal.resume(main)
        #expect(terminal.workspace == nil)
        terminal.resume(linked)
        #expect(terminal.workspace == tree)

        try fixture.git("switch", "-qc", "feature/shared")
        try fixture.git("switch", "-q", "--detach", at: tree.url)
        try FileManager.default.moveItem(at: other.repository, to: other.root.appendingPathComponent("moved"))
        await terminal.refresh()
        try await waitUntil { terminal.sessionBranches[linked.id] == "Detached HEAD" }
        #expect(terminal.sessionBranches[main.id] == "feature/shared")
        #expect(terminal.sessionBranches[shared.id] == "feature/shared")
        #expect(terminal.sessionBranches[separate.id] == nil)
        terminal.resume(separate)
        await terminal.connect(terminal.connectionID, size: tmux.size) { _ in }
        #expect(terminal.selectedID == separate.id && terminal.phase == .attached)
    }

    @Test func hiddenIssuesFollowTheirProviderAndLocalTasksStayInTheirCheckout() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = try #require(WorkspaceTask(metadata: "repo-v1-" + String(repeating: "a", count: 64)))
        let second = try #require(WorkspaceTask(metadata: "repo-v1-" + String(repeating: "b", count: 64)))
        let remote = try #require(GitHubRepository(remote: "git@github.com:team/project"))
        let other = try #require(GitHubRepository(remote: "git@github.com:team/other"))
        let github = WorkspaceTask(github: remote, number: 8)
        let jira = WorkspaceTask(cloudID: UUID(), issueID: 8)
        let local = WorkspaceTask.change.scoped(to: first)
        let hidden = HiddenTasks(defaults: defaults)
        hidden.hide(jira.scoped(to: first))
        hidden.hide(github.scoped(to: first))
        hidden.hide(local)
        hidden.hide(local)
        #expect(defaults.stringArray(forKey: "hiddenSidebarTasks") == [local.id, github.id, jira.id].sorted())

        let restored = HiddenTasks(defaults: defaults)
        #expect(restored.contains(jira) && restored.contains(jira.scoped(to: second)))
        #expect(restored.contains(github.scoped(to: second)))
        #expect(!restored.contains(WorkspaceTask(github: other, number: 8)))
        #expect(!restored.contains(WorkspaceTask(cloudID: UUID(), issueID: 8)))
        #expect(restored.contains(local) && !restored.contains(WorkspaceTask.change.scoped(to: second)))
        restored.restore(jira.scoped(to: second))
        restored.restore(local)
        let reopened = HiddenTasks(defaults: defaults)
        #expect(!reopened.contains(jira) && !reopened.contains(local) && reopened.contains(github))
    }

    @Test func filtersBeforePreviewAndKeepsHiddenIssuesOutOfSearchWorktreesAndSavedTasks() async throws {
        let fixture = try GitFixture()
        let defaults = try #require(UserDefaults(suiteName: fixture.root.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: fixture.root.lastPathComponent) }
        let remote = try #require(GitHubRepository(remote: "git@github.com:team/project"))
        let issues = (1...6).map {
            GitHubIssue(repository: remote, number: UInt64($0), title: "Issue \($0)", body: "")
        }
        let tree = try await fixture.create(issues[0].id)
        let terminal = TerminalController(manager: fixture.manager())
        await terminal.selectRepository(at: fixture.repository)
        let github = GitHubIssues { _, limit in
            GitHubPage(remote: remote, issues: issues, more: limit == 50)
        }
        await github.refresh(terminal.repository)
        let jira = JiraController()
        let hidden = HiddenTasks(defaults: defaults)
        let task = terminal.contextualTask(issues[0].id)
        let other = terminal.contextualTask(issues[1].id)
        let saved = [task, other, terminal.contextualTask(.change)]
        func queue(all: Bool = false, fullSource: Bool = false) -> SidebarTasks {
            SidebarTasks(
                terminal: terminal, jira: jira, github: github, savedTasks: saved, hiddenTasks: hidden,
                allGitHub: all, fullSource: fullSource)
        }
        terminal.select(issues[5].id)
        #expect(queue().issues.rows.map(\.key) == ["#1", "#2", "#3", "#6"])
        #expect(queue().issues.rows.first?.id == issues[0].id)
        #expect(queue().issues.rows.first?.task == task)
        hidden.hide(task)
        hidden.hide(other)
        hidden.hide(terminal.task)
        hidden.hide(terminal.contextualTask(.change))
        #expect(queue().issues.count == 3)
        #expect(queue().issues.rows.map(\.key) == ["#3", "#4", "#5"])
        #expect(queue().hidden.map(\.key) == ["#1", "#2", "#6", "LOCAL-03"])
        #expect(queue().local.map(\.key) == ["LOCAL-01", "LOCAL-02"])
        #expect(queue().worktrees.isEmpty && queue().saved.isEmpty)
        github.query = "#1"
        #expect(queue().issues.rows.isEmpty && github.visible.count == 1)
        let searchable = queue(fullSource: true)
        #expect(searchable.issues.rows.map(\.key) == ["#3", "#4", "#5"])
        #expect(searchable.available.filter { $0.task.isIssue }.count == 3)
        #expect(searchable.available.allSatisfy { $0.task.repositoryID == terminal.repositoryTask?.id })
        #expect(github.query == "#1")
        #expect(queue().hidden.map(\.key) == ["#1", "#2", "#6", "LOCAL-03"])
        await github.refresh(terminal.repository, more: true)
        #expect(queue().issues.count == 0 && github.page?.more == false)
        await github.refresh(nil)
        #expect(queue().worktrees.isEmpty && queue().saved.isEmpty)
        #expect(Set(queue().hidden.map(\.task)) == Set(saved))
        #expect(terminal.catalog.workspace(for: task) == tree)
        hidden.restore(task)
        hidden.restore(other)
        #expect(queue().worktrees.map(\.task) == [task])
        #expect(queue().saved.map(\.task) == [other])
        await github.refresh(terminal.repository)
        #expect(queue(all: true).issues.rows.map(\.key) == ["#1", "#2", "#3", "#4", "#5"])
        #expect(queue().worktrees.isEmpty && queue().saved.isEmpty)
    }
}
