import Foundation
import Testing
import os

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
        let other = try #require(GitHubRepository(slug: "team/other"))
        await #expect(throws: GitHubIssueError.repository) { try await client.load(repo, limit: 2, expecting: other) }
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

    @MainActor @Test func reusesPendingAndCompletedLoadsAndKeepsManualActionsWithTheirCheckout() async throws {
        let a = try GitFixture()
        let b = try GitFixture()
        let first = try LocalRepository(path: a.repository.path)
        let second = try LocalRepository(path: b.repository.path)
        let remote = try #require(GitHubRepository(remote: "git@github.com:team/repo"))
        let requests = Requests()
        defer { requests.release() }
        let controller = GitHubIssues(validate: { _ in remote }) { repository, limit, _ in
            await requests.record(repository, limit)
            let count = repository == first ? limit : 0
            return GitHubPage(
                remote: remote,
                issues: (0..<count).map {
                    GitHubIssue(repository: remote, number: UInt64($0 + 1), title: "Issue \($0 + 1)", body: "")
                },
                more: limit == 50 && count > 0)
        }

        let selection = Task { controller.select(first) }
        await selection.value
        selection.cancel()
        try await waitUntil { requests.waiting != nil }
        controller.query = "old"
        controller.select(second)
        try await waitUntil { !controller.loading }
        #expect(controller.page?.issues.isEmpty == true && controller.query.isEmpty)
        controller.select(first)
        #expect(controller.loading && controller.page == nil)
        controller.select(second)
        requests.release()
        try await waitUntil { !controller.loading }
        controller.select(first)
        try await waitUntil { !controller.loading }
        #expect(controller.page?.issues.count == 50)
        #expect(requests.limits[first] == [50] && requests.limits[second] == [50])

        controller.query = "issue 15"
        #expect(controller.visible.map(\.number) == [15])
        controller.query = "other"
        #expect(controller.visible.isEmpty)
        controller.query = "#15"
        controller.refresh(first, more: true)
        #expect(controller.visible.map(\.number) == [15])
        controller.select(second)
        controller.refresh(first)
        try await waitUntil { requests.limits[first] == [50, 100] && !controller.loading }
        #expect(controller.repository == second && controller.page?.issues.isEmpty == true)
        controller.select(first)
        try await waitUntil { !controller.loading }
        #expect(controller.page?.issues.count == 100 && controller.page?.more == false)
        #expect(controller.query.isEmpty)

        controller.refresh(first)
        controller.refresh(first)
        try await waitUntil { !controller.loading }
        #expect(requests.limits[first] == [50, 100, 50])
        #expect(controller.page?.issues.count == 50 && controller.page?.more == true)
        controller.select(nil)
        #expect(controller.repository == nil && controller.page == nil && !controller.loading)
    }

    @MainActor @Test func revalidatesRealOriginsAndCachesErrorsUntilManualRefresh() async throws {
        let fixture = try GitFixture()
        let repository = try LocalRepository(path: fixture.repository.path)
        let original = try #require(GitHubRepository(slug: "team/first"))
        let changed = try #require(GitHubRepository(slug: "team/second"))
        try fixture.git("remote", "add", "origin", "https://github.com/" + original.slug)
        let requests = Requests(holdFirst: false)
        let controller = GitHubIssues(fetch: { checkout, limit, _ in
            let count = await requests.record(checkout, limit)
            if checkout == repository && count == 1 { throw GitHubIssueError.request }
            guard let remote = try GitClient().githubRepository(in: checkout) else { throw GitHubIssueError.origin }
            return GitHubPage(remote: remote, issues: [], more: false)
        })

        controller.select(repository)
        try await waitUntil { !controller.loading }
        #expect(controller.error == .request)
        controller.select(nil)
        controller.select(repository)
        try await waitUntil { !controller.loading }
        #expect(controller.error == .request && requests.limits[repository] == [50])
        controller.refresh(repository)
        try await waitUntil { !controller.loading }
        #expect(controller.error == nil && controller.page?.remote == original)

        controller.select(nil)
        try fixture.git("remote", "set-url", "origin", "git@github.com:" + changed.slug)
        controller.select(repository)
        #expect(controller.page == nil)
        try await waitUntil { !controller.loading }
        #expect(controller.page?.remote == changed && requests.limits[repository] == [50, 50, 50])

        controller.select(nil)
        try fixture.git("remote", "remove", "origin")
        controller.select(repository)
        try await waitUntil { !controller.loading }
        #expect(controller.error == .origin && controller.page == nil)

        controller.select(nil)
        try fixture.git("remote", "add", "origin", "git@github.com:" + changed.slug)
        try FileManager.default.moveItem(at: fixture.repository, to: fixture.root.appendingPathComponent("moved"))
        controller.select(repository)
        try await waitUntil { !controller.loading }
        #expect(controller.error == .repository && controller.page == nil)
        #expect(requests.limits[repository] == [50, 50, 50])

        let replacement = try GitFixture()
        try replacement.git("remote", "add", "origin", "git@github.com:" + changed.slug)
        try FileManager.default.moveItem(at: replacement.repository, to: fixture.repository)
        let reopened = try LocalRepository(path: fixture.repository.path)
        #expect(reopened != repository)
        controller.select(reopened)
        try await waitUntil { !controller.loading }
        #expect(controller.page?.remote == changed && requests.limits[reopened] == [50])
    }

    @MainActor @Test func revisitingAChangedOriginIgnoresTheOldInFlightCompletion() async throws {
        let fixture = try GitFixture()
        let repository = try LocalRepository(path: fixture.repository.path)
        let original = try #require(GitHubRepository(slug: "team/first"))
        let changed = try #require(GitHubRepository(slug: "team/second"))
        try fixture.git("remote", "add", "origin", "https://github.com/" + original.slug)
        let requests = Requests()
        defer { requests.release() }
        let controller = GitHubIssues(fetch: { repository, limit, _ in
            // Hold the response from the old origin while a new request completes.
            guard let remote = try GitClient().githubRepository(in: repository) else { throw GitHubIssueError.origin }
            await requests.record(repository, limit)
            return GitHubPage(remote: remote, issues: [], more: false)
        })

        controller.select(repository)
        try await waitUntil { requests.waiting != nil }
        controller.select(nil)
        try fixture.git("remote", "set-url", "origin", "https://github.com/" + changed.slug)
        controller.select(repository)
        try await waitUntil { !controller.loading }
        #expect(controller.page?.remote == changed && requests.limits[repository] == [50, 50])
        requests.release()
        controller.select(nil)
        controller.select(repository)
        try await waitUntil { !controller.loading }
        #expect(controller.page?.remote == changed && requests.limits[repository] == [50, 50])
    }

    @MainActor @Test(arguments: [1, 2])
    func checksAgainWhenReturningDuringAnOlderOriginCheck(holdValidation: Int) async throws {
        let fixture = try GitFixture()
        let repository = try LocalRepository(path: fixture.repository.path)
        let original = try #require(GitHubRepository(slug: "team/first"))
        let changed = try #require(GitHubRepository(slug: "team/second"))
        try fixture.git("remote", "add", "origin", "https://github.com/" + original.slug)
        let validations = OSAllocatedUnfairLock(initialState: 0)
        let fetched = OSAllocatedUnfairLock(initialState: [GitHubRepository]())
        let captured = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let controller = GitHubIssues(
            validate: { checkout in
                let remote = try GitClient().githubRepository(in: checkout)
                let count = validations.withLock { count in
                    count += 1
                    return count
                }
                if count == holdValidation {
                    captured.signal()
                    _ = release.wait(timeout: .now() + 5)
                }
                return remote
            },
            fetch: { _, _, expected in
                fetched.withLock { $0.append(expected) }
                return GitHubPage(remote: expected, issues: [], more: false)
            })

        controller.select(repository)
        if holdValidation == 2 {
            try await waitUntil { !controller.loading }
            #expect(controller.page?.remote == original)
            controller.select(nil)
            controller.select(repository)
        }
        try await waitUntil { captured.wait(timeout: .now()) == .success }
        controller.select(nil)
        try fixture.git("remote", "set-url", "origin", "https://github.com/" + changed.slug)
        controller.select(repository)
        #expect(controller.page == nil)
        release.signal()
        try await waitUntil { !controller.loading }
        #expect(controller.page?.remote == changed)
        #expect(validations.withLock { $0 } == holdValidation + 1)
        let expected = holdValidation == 1 ? [changed] : [original, changed]
        #expect(fetched.withLock { $0 } == expected)
    }

    @MainActor
    private final class Requests {
        private var holdFirst: Bool
        private(set) var waiting: CheckedContinuation<Void, Never>?
        private(set) var limits: [LocalRepository: [Int]] = [:]

        init(holdFirst: Bool = true) { self.holdFirst = holdFirst }

        @discardableResult
        func record(_ repository: LocalRepository, _ limit: Int) async -> Int {
            limits[repository, default: []].append(limit)
            let count = limits[repository, default: []].count
            if holdFirst {
                holdFirst = false
                await withCheckedContinuation { waiting = $0 }
            }
            return count
        }

        func release() {
            waiting?.resume()
            waiting = nil
        }
    }
}
