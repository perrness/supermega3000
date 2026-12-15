import Foundation
import Testing

@testable import AgentWorkspace

struct GitHubIssueTests {
    @Test func recognizesOnlyUnambiguousGitHubOriginsAndKeepsStableTaskIDs() throws {
        let repo = try #require(GitHubRepository(remote: "https://github.com/team/repo.git"))
        for remote in [
            "https://github.com/team/repo", "ssh://git@github.com/team/repo.git/",
            "git@github.com:team/repo.git", "git://github.com/team/repo",
        ] {
            #expect(GitHubRepository(remote: remote) == repo)
        }
        for remote in [
            "git@gitlab.com:team/repo.git", "https://github.com.fake/team/repo",
            "https://github.com@elsewhere.invalid/team/repo", "https://name:secret@github.com/team/repo.git",
            "https://github.com/team/..", "git@github.com:org/repo/more", "ext::command",
            "https://github.com/team/arg; echo", "https://github.com/team/arg\n", "/tmp/repo",
            "https://github.com/team/repo?q=1", "git@github.com:--help/repo",
        ] {
            #expect(GitHubRepository(remote: remote) == nil)
        }
        let task = WorkspaceTask(github: repo, number: 42)
        let other = try #require(GitHubRepository(remote: "git@github.com:team/other"))
        let alias = try #require(GitHubRepository(remote: "https://GitHub.com/TEAM/Repo"))
        #expect(task == WorkspaceTask(github: alias, number: 42))
        #expect(task != WorkspaceTask(github: other, number: 42))
        #expect(task != WorkspaceTask(github: repo, number: 43))
        #expect(task.isGitHub && !task.isJira && task.isIssue)
        #expect(WorkspaceTask(metadata: task.id) == task)
        #expect(WorkspaceTask(metadata: task.id.uppercased()) == nil)
        #expect(WorkspaceTask(metadata: task.id + "/../") == nil)
        #expect(!task.id.contains(repo.slug))
    }

    @Test func loadsOnlyOpenIssuesFromTheSelectedOriginWithNoShellOrAccountRequired() async throws {
        let fixture = try GitFixture()
        let repo = try LocalRepository(path: fixture.repository.path)
        var env = fixture.environment
        env["PATH"] = fixture.root.path
        env["GH_REPO"] = "another/wrong"
        env["GH_HOST"] = "elsewhere.invalid"
        let client = GitHubIssueClient(environment: env)
        let gh = fixture.root.appendingPathComponent("gh")
        try fixture.script(
            gh,
            #"""
            [ "$*" = "issue list --repo github.com/team/repo --state open --limit 3 --json number,title,body" ] || exit 1
            [ -z "$GH_REPO" ] && [ "$GH_HOST" = "github.com" ] && [ "$GH_PROMPT_DISABLED" = 1 ] || exit 1
            echo '[{"number":42,"title":"Bad $(shell) ; #","body":"<b>hello</b>"},{"number":9,"title":"Two","body":null},{"number":1,"title":"More"}]'
            """#)
        await #expect(throws: GitHubIssueError.origin) { try await client.load(repo, limit: 2) }
        try fixture.git("remote", "add", "origin", "git@github.com:team/repo.git")
        let page = try await client.load(repo, limit: 2)
        #expect(page.more)
        #expect(page.issues.map(\.number) == [42, 9])
        let first = try #require(page.issues.first)
        #expect(first.title == "Bad $(shell) ; #")
        #expect(first.body == "<b>hello</b>")
        #expect(first.url?.absoluteString == "https://github.com/team/repo/issues/42")
        #expect(page.issues.last?.body == "")
        try fixture.script(gh, #"echo "private error" >&2; exit 1"#)
        await #expect(throws: GitHubIssueError.request) { try await client.load(repo, limit: 2) }
        try fixture.script(gh, #"echo '[{"number":42,"title":"Duplicate"},{"number":42,"title":"Duplicate"}]'"#)
        await #expect(throws: GitHubIssueError.invalid) { try await client.load(repo, limit: 2) }
        try fixture.git("config", "--add", "remote.origin.url", "https://github.com/team/other")
        await #expect(throws: GitHubIssueError.origin) { try await client.load(repo, limit: 2) }
    }

    @MainActor @Test func switchesIgnoreLateResponsesAndClearOtherRepositoriesAndErrors() async throws {
        let a = try GitFixture()
        let b = try GitFixture()
        let first = try LocalRepository(path: a.repository.path)
        let second = try LocalRepository(path: b.repository.path)
        let remote = try #require(GitHubRepository(remote: "git@github.com:team/repo"))
        let issue = GitHubIssue(repository: remote, number: 15, title: "Refresh labels", body: "Details")
        let controller = GitHubIssues { repo, limit in
            if repo == first {
                try await Task.sleep(for: .milliseconds(150))
                throw GitHubIssueError.request
            }
            return GitHubPage(remote: remote, issues: [issue], more: limit == 50)
        }
        let late = Task { await controller.refresh(first) }
        try await waitUntil { controller.repository == first }
        controller.query = "old"
        await controller.refresh(second)
        await late.value
        #expect(controller.error == nil && !controller.loading)
        #expect(controller.query.isEmpty && controller.visible.map(\.id) == [issue.id])
        controller.query = "#15"
        #expect(controller.visible.count == 1)
        controller.query = "other"
        #expect(controller.visible.isEmpty)
        controller.query = "labels"
        await controller.refresh(second, more: true)
        #expect(controller.page?.more == false && controller.visible.count == 1)
        await controller.refresh(nil)
        #expect(controller.page == nil && controller.query.isEmpty && controller.repository == nil)
    }
}
