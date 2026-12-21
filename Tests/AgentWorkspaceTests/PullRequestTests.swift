import Foundation
import Testing

@testable import AgentWorkspace

struct PullRequestTests {
    private static let viewer = PullRequestViewer(id: "U_personal", login: "person")
    private static let other = PullRequestViewer(id: "U_other", login: "other")
    private static let repo = GitHubRepository(slug: "person/project")!

    private func record(
        _ id: String, state: GitHubPullRequest.State = .open, ref: String = "feature", head: String? = "person/project",
        updated: Double = 0
    ) -> GitHubPullRequest {
        GitHubPullRequest(
            id: id, number: 10, title: id, state: state, isDraft: false, repository: Self.repo,
            headRepository: head.flatMap(GitHubRepository.init(slug:)), headRef: ref,
            updatedAt: Date(timeIntervalSince1970: updated), comments: nil, reviewDecision: nil, checkState: nil)
    }

    private func responseRow(
        _ id: String, author: String = "U_personal", owner: String = "U_personal", slug: String = "person/project",
        number: Int = 4
    ) -> [String: Any] {
        [
            "id": id, "author": ["id": author], "number": number, "title": "A title with $(shell)",
            "isDraft": true, "state": "OPEN", "repository": ["nameWithOwner": slug, "owner": ["id": owner]],
            "headRepository": ["nameWithOwner": "person/fork"], "headRefName": "feature",
            "updatedAt": "2025-05-10T13:20:00Z", "totalCommentsCount": NSNull(), "reviewDecision": "APPROVED",
            "commits": [
                "nodes": [
                    [
                        "commit": [
                            "oid": String(repeating: "a", count: 40),
                            "statusCheckRollup": ["state": "SUCCESS"],
                        ]
                    ]
                ]
            ],
        ]
    }

    @Test func searchUsesFixedHostFieldsAndVerifiesAuthorshipAndBaseOwner() async throws {
        let fixture = try GitFixture()
        let response = fixture.root.appendingPathComponent("response.json")
        let data: [String: Any] = [
            "viewer": ["id": "U_personal", "login": "person"],
            "search": [
                "issueCount": 1_337, "pageInfo": ["hasNextPage": true, "endCursor": "next="],
                "nodes": [
                    responseRow("PR_allowed"),
                    responseRow("PR_org", owner: "O_company", slug: "company/project"),
                    responseRow("PR_foreign", author: "U_other"),
                    responseRow("PR_unsafe", slug: "person/.."),
                    responseRow("PR_zero", number: 0),
                    responseRow("bad id"),
                    [:],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: ["data": data]).write(to: response)
        let gh = fixture.root.appendingPathComponent("gh")
        try fixture.script(
            gh,
            #"""
            [ "$PWD" = / ] && [ "$1" = api ] && [ "$2" = graphql ] && [ "$3" = --hostname ] &&
              [ "$4" = github.com ] && [ "$5" = -f ] && [ "$7" = -f ] && [ "$8" = "$PR_FILTER" ] &&
              [ "$#" = 8 ] && [ "$GH_HOST" = github.com ] && [ -z "$GH_REPO" ] &&
              [ "$GH_PROMPT_DISABLED" = 1 ] && [ -z "$GH_DEBUG" ] && [ -z "$GH_FORCE_TTY" ] || exit 1
            case "$6" in
              query=*'viewer { id login }'*'search(type: ISSUE, query: $filter, first: 50, after: $cursor)'*) ;;
              *) exit 1 ;;
            esac
            /bin/cat "$PR_RESPONSE"
            """#)
        var env = fixture.environment
        env["PATH"] = fixture.root.path
        env["GH_HOST"] = "elsewhere.invalid"
        env["GH_REPO"] = "elsewhere/wrong"
        env["GH_DEBUG"] = "api"
        env["GH_FORCE_TTY"] = "1"
        env["PR_RESPONSE"] = response.path
        env["PR_FILTER"] = "filter=is:pr author:@me user:@me is:open sort:updated-desc"
        let client = GitHubPullRequestClient(environment: env)
        let personal = try await client.list(.personal, .open, nil)
        #expect(personal.rows.map(\.id) == ["PR_allowed"])
        #expect(personal.nextCursor == "next=")
        #expect(personal.exceedsSearchLimit)
        let pr = try #require(personal.rows.first)
        #expect(pr.isDraft && pr.comments == nil && pr.reviewDecision == "APPROVED" && pr.checkState == "SUCCESS")
        #expect(pr.checkCommit == String(repeating: "a", count: 40))
        #expect(pr.url.absoluteString == "https://github.com/person/project/pull/4")

        env["PR_FILTER"] = "filter=is:pr author:@me is:open sort:updated-desc"
        let accessible = try await GitHubPullRequestClient(environment: env).list(.accessible, .open, nil)
        #expect(accessible.rows.map(\.id) == ["PR_allowed", "PR_org"])
        env["PR_FILTER"] = "filter=is:pr author:@me user:@me is:closed sort:updated-desc"
        let history = try await GitHubPullRequestClient(environment: env).list(.personal, .history, nil)
        #expect(history.rows.isEmpty)

        await #expect(throws: PullRequestError.invalid) {
            try await client.list(.personal, .open, "\n@/tmp/token")
        }
        try fixture.script(
            gh,
            #"""
            [ "$9" = -f ] && [ "${10}" = 'cursor=next=' ] || exit 1
            /bin/cat "$PR_RESPONSE"
            """#)
        await #expect(throws: PullRequestError.invalid) { try await client.list(.personal, .open, "next=") }
        try fixture.script(gh, #"echo 'private/payload' >&2; exit 1"#)
        await #expect(throws: PullRequestError.request) { try await client.list(.personal, .open, nil) }
        #expect(!PullRequestError.request.localizedDescription.contains("private/payload"))
    }

    @Test func lookupUsesRequestedIDsAndHidesUnavailableAndForeignRecords() async throws {
        let fixture = try GitFixture()
        let response = fixture.root.appendingPathComponent("lookup.json")
        try JSONSerialization.data(withJSONObject: [
            "errors": [["message": "private diagnostic", "path": ["nodes", 4]]],
            "data": [
                "viewer": ["id": "U_personal", "login": "person"],
                "nodes": [
                    responseRow("PR_good"), responseRow("PR_wrong"),
                    responseRow("PR_org", owner: "O_company"), responseRow("PR_other", author: "U_other"),
                    NSNull(),
                ],
            ],
        ]).write(to: response)
        try fixture.script(
            fixture.root.appendingPathComponent("gh"),
            #"""
            if [ "$#" = 6 ] && [ "$6" = 'query=query { viewer { id login } }' ]; then
                echo '{"data":{"viewer":{"id":"U_personal","login":"person"}}}'
                exit 0
            fi
            [ "$#" = 16 ] && [ "$8" = 'ids[]=PR_good' ] || exit 2
            [ "${10}" = 'ids[]=PR_id' ] && [ "${12}" = 'ids[]=PR_org' ] &&
              [ "${14}" = 'ids[]=PR_other' ] && [ "${16}" = 'ids[]=PR_missing' ] || exit 2
            case "$6" in query=*'nodes(ids: $ids)'*) ;; *) exit 2 ;; esac
            /bin/cat "$PR_RESPONSE"
            exit 1
            """#)
        var env = fixture.environment
        env["PATH"] = fixture.root.path
        env["PR_RESPONSE"] = response.path
        let client = GitHubPullRequestClient(environment: env)
        let ids = ["PR_good", "PR_id", "PR_org", "PR_other", "PR_missing"]
        #expect(try await client.lookup(.personal, ids, Self.viewer.id).rows.map(\.id) == ["PR_good"])
        #expect(try await client.lookup(.accessible, ids, Self.viewer.id).rows.map(\.id) == ["PR_good", "PR_org"])
        await #expect(throws: PullRequestError.invalid) {
            try await client.lookup(.personal, ["@secret"], Self.viewer.id)
        }
        try fixture.script(
            fixture.root.appendingPathComponent("gh"),
            #"""
            [ "$#" = 6 ] || exit 2
            echo '{"data":{"viewer":{"id":"U_other","login":"other"}}}'
            """#)
        await #expect(throws: PullRequestError.accountChanged) {
            try await client.lookup(.personal, ids, Self.viewer.id)
        }
    }

    @Test func acceptsManagedLoginAndMatchesItsForkWithoutExposingTheOrganizationPRInPersonalScope() async throws {
        let fixture = try GitFixture()
        var row = responseRow("PR_managed", owner: "O_company", slug: "company/project")
        row["headRepository"] = ["nameWithOwner": "alice_acme/project"]
        let response = fixture.root.appendingPathComponent("managed.json")
        try JSONSerialization.data(withJSONObject: [
            "data": [
                "viewer": ["id": Self.viewer.id, "login": "alice_acme"],
                "search": ["issueCount": 1, "pageInfo": ["hasNextPage": false], "nodes": [row]],
            ]
        ]).write(to: response)
        try fixture.script(fixture.root.appendingPathComponent("gh"), #"/bin/cat "$PR_RESPONSE""#)
        var env = fixture.environment
        env["PATH"] = fixture.root.path
        env["PR_RESPONSE"] = response.path
        let client = GitHubPullRequestClient(environment: env)
        #expect(try await client.list(.personal, .open, nil).rows.isEmpty)
        let expanded = try await client.list(.accessible, .open, nil)
        #expect(expanded.viewer.login == "alice_acme")
        let pr = try #require(expanded.rows.first)
        let repository = try LocalRepository(path: fixture.repository.path)
        let checkout = ReviewCheckout(task: WorkspaceTask(repository: repository), repository: repository, managed: nil)
        let origin = try #require(GitHubRepository(remote: "git@github.com:Alice_ACME/project.git"))
        let target = ReviewTarget(checkout: checkout, branch: "feature", head: "123")
        #expect(PullRequestCheckout(repository: origin, target: target).matches(pr))
    }

    @Test func lookupSuppressesErroredSignalsAndWithholdsCriticalNodesButKeepsVerifiedNeighbors() async throws {
        let fixture = try GitFixture()
        let response = fixture.root.appendingPathComponent("linked-partial.json")
        try fixture.script(
            fixture.root.appendingPathComponent("gh"),
            #"""
            if [ "$#" = 6 ] && [ "$6" = 'query=query { viewer { id login } }' ]; then
                echo '{"data":{"viewer":{"id":"U_personal","login":"person"}}}'
                exit 0
            fi
            /bin/cat "$PR_RESPONSE"
            exit 1
            """#)
        var env = fixture.environment
        env["PATH"] = fixture.root.path
        env["PR_RESPONSE"] = response.path
        let client = GitHubPullRequestClient(environment: env)
        let ids = ["PR_signals", "PR_state", "PR_author", "PR_ok"]
        let nodes = ids.map { id -> [String: Any] in
            var row = responseRow(id)
            row["state"] = "MERGED"
            return row
        }
        let data: [String: Any] = ["viewer": ["id": Self.viewer.id, "login": Self.viewer.login], "nodes": nodes]
        let scoped: [[Any]] = [
            ["nodes", 0, "commits", "nodes", 0, "commit", "statusCheckRollup"],
            ["nodes", 1, "state"],
            ["nodes", 2, "author", "id"],
        ]
        func writeErrors(_ paths: [[Any]]) throws {
            let errors: [[String: Any]] = paths.map { ["message": "private diagnostic", "path": $0] }
            try JSONSerialization.data(withJSONObject: ["data": data, "errors": errors]).write(to: response)
        }
        try writeErrors(scoped)
        let partial = try await client.lookup(.personal, ids, Self.viewer.id)
        #expect(partial.rows.map(\.id) == ["PR_signals", "PR_ok"])
        #expect(partial.rows.first?.checkState == nil && partial.rows.first?.unavailableSignals == [.checks])
        #expect(partial.rows.last?.checkState == "SUCCESS" && partial.rows.last?.state == .merged)

        for critical: [Any] in [
            ["viewer", "id"], ["nodes"], ["nodes", 0, "unknown"], ["nodes", 4], [],
        ] {
            try writeErrors(scoped + [critical])
            await #expect(throws: PullRequestError.request) {
                try await client.lookup(.personal, ids, Self.viewer.id)
            }
        }
    }

    @Test func keepsPartialSearchPagesOnlyForKnownOptionalSignalErrors() async throws {
        let fixture = try GitFixture()
        let response = fixture.root.appendingPathComponent("partial.json")
        try fixture.script(
            fixture.root.appendingPathComponent("gh"),
            #"""
            /bin/cat "$PR_RESPONSE"
            exit 1
            """#)
        var env = fixture.environment
        env["PATH"] = fixture.root.path
        env["PR_RESPONSE"] = response.path
        let client = GitHubPullRequestClient(environment: env)
        var degraded = responseRow("PR_degraded")
        degraded["totalCommentsCount"] = 8
        let data: [String: Any] = [
            "viewer": ["id": Self.viewer.id, "login": Self.viewer.login],
            "search": [
                "issueCount": 3, "pageInfo": ["hasNextPage": true, "endCursor": "next="],
                "nodes": [degraded, responseRow("PR_ok")],
            ],
        ]
        let signals: [[Any]] = [
            ["search", "nodes", 0, "commits", "nodes", 0, "commit", "statusCheckRollup"],
            ["search", "nodes", 0, "totalCommentsCount"],
            ["search", "nodes", 0, "reviewDecision"],
            ["search", "nodes", 0, "headRepository", "nameWithOwner"],
        ]
        func writeErrors(_ paths: [[Any]]) throws {
            let errors: [[String: Any]] = paths.map { ["message": "private diagnostic", "path": $0] }
            try JSONSerialization.data(withJSONObject: ["data": data, "errors": errors]).write(to: response)
        }
        try writeErrors(signals)
        let page = try await client.list(.personal, .open, nil)
        #expect(page.rows.map(\.id) == ["PR_degraded", "PR_ok"])
        #expect(page.nextCursor == "next=")
        let pr = try #require(page.rows.first)
        #expect(pr.comments == nil && pr.reviewDecision == nil && pr.headRepository == nil && pr.checkState == nil)
        #expect(pr.unavailableSignals == [.comments, .review, .head, .checks])
        #expect(page.rows.last?.checkState == "SUCCESS" && page.rows.last?.reviewDecision == "APPROVED")

        for critical: [Any] in [
            ["viewer", "id"], ["search", "pageInfo"], ["search", "nodes", 0, "repository", "owner"],
            ["search", "nodes", 99, "reviewDecision"], [],
        ] {
            try writeErrors(signals + [critical])
            await #expect(throws: PullRequestError.request) { try await client.list(.personal, .open, nil) }
        }
    }

    @MainActor @Test func verificationCheckCacheMatchesForkCommitSessionAndAccountWithOriginalObservationTime()
        async throws
    {
        let suite = "verification-ci-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = try GitFixture()
        let fork = try #require(GitHubRepository(slug: "person/fork"))
        try fixture.git("remote", "add", "origin", "https://github.com/" + fork.slug)
        let repository = try LocalRepository(path: fixture.repository.path)
        let checkout = ReviewCheckout(task: WorkspaceTask(repository: repository), repository: repository, managed: nil)
        let review = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let commit = try fixture.git("rev-parse", "HEAD")
        let request = GitHubPullRequest(
            id: "PR_ci", number: 4, title: "Fixture", state: .open, isDraft: false,
            repository: Self.repo, headRepository: fork, headRef: "main", updatedAt: Date(), comments: nil,
            reviewDecision: nil, checkState: "SUCCESS", checkCommit: commit)
        let firstResponse = Date(timeIntervalSince1970: 100)
        let secondResponse = Date(timeIntervalSince1970: 400)
        var clock = firstResponse
        let controller = PullRequestsController(
            defaults: defaults,
            list: { scope, _, _ in
                PullRequestPage(viewer: scope == .personal ? Self.viewer : Self.other, rows: [request], nextCursor: nil)
            }, lookup: { _, _, _ in throw PullRequestError.request }, now: { clock })
        let session = UUID()
        await controller.selectSession(session)
        await controller.activate()
        clock = Date(timeIntervalSince1970: 200)
        let inspected = await PullRequestCheckout.inspect(checkout, review: review)
        controller.updateCheckout(try #require(inspected), session: session)
        #expect(
            controller.checks(session: session, repository: fork, revision: commit).first?.observed == firstResponse)
        clock = Date(timeIntervalSince1970: 300)
        controller.link(request.id, to: session)
        controller.deactivate()
        #expect(controller.viewer == nil)
        let match = try #require(controller.checks(session: session, repository: fork, revision: commit).first)
        #expect(match.status == "SUCCESS")
        #expect(match.baseRepository == Self.repo && match.number == 4)
        #expect(match.headRepository == fork)
        #expect(match.observed == firstResponse)
        #expect(controller.checks(session: session, repository: Self.repo, revision: commit).isEmpty)
        let original = await VerificationRevisionCheck.read(checkout, git: review, includeInputs: false)
        #expect(original.revision == commit)
        #expect(original.snapshot == nil)
        try fixture.git("commit", "--allow-empty", "-qm", "new commit in the same checkout")
        let moved = await VerificationRevisionCheck.read(checkout, git: review, includeInputs: false)
        let newCommit = try #require(moved.revision)
        #expect(newCommit != commit)
        #expect(controller.sessionID == session)
        #expect(controller.checks(session: session, repository: fork, revision: newCommit).isEmpty)
        await controller.selectSession(UUID())
        #expect(controller.checks(session: session, repository: fork, revision: commit).isEmpty)
        await controller.selectSession(session)
        #expect(controller.checks(session: session, repository: fork, revision: commit).count == 1)
        clock = secondResponse
        await controller.activate()
        #expect(
            controller.checks(session: session, repository: fork, revision: commit).first?.observed == secondResponse)
        await controller.setScope(.accessible)
        controller.deactivate()
        await controller.setScope(.personal)
        #expect(controller.checks(session: session, repository: fork, revision: commit).isEmpty)
    }

    @MainActor @Test func confirmedLinksSurviveRelaunchAndFiltersAndStayInTheirAccountScopeAndSession() async throws {
        let name = "PullRequestTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("unrecognized", forKey: "pullRequests.scope")
        let first = record("PR_first")
        let second = record("PR_second", updated: 2)
        let merged = record(first.id, state: .merged)
        let session = UUID()
        let otherSession = UUID()
        let lists: @Sendable (PullRequestScope, PullRequestFilter, String?) async throws -> PullRequestPage = {
            scope, filter, _ in
            PullRequestPage(
                viewer: Self.viewer, rows: scope == .personal && filter == .open ? [first, second] : [],
                nextCursor: nil)
        }
        let lookups: @Sendable (PullRequestScope, [String], String) async throws -> PullRequestLookup = {
            scope, ids, viewerID in
            #expect(viewerID == Self.viewer.id)
            #expect(scope == .personal)
            #expect(Set(ids).isSubset(of: [first.id, second.id]))
            return PullRequestLookup(viewer: Self.viewer, rows: ids.contains(merged.id) ? [merged] : [])
        }

        let controller = PullRequestsController(defaults: defaults, list: lists, lookup: lookups)
        #expect(controller.scope == .personal)
        await controller.selectSession(session)
        await controller.refresh()
        #expect(controller.rows.isEmpty)
        await controller.activate()
        #expect(controller.rows.map(\.id) == [second.id, first.id])
        controller.link(first.id, to: session)
        controller.link(second.id, to: session)
        controller.link(second.id, to: otherSession)
        #expect(controller.unlinked.isEmpty)
        #expect(controller.summary?.open == 2)

        await controller.setFilter(.history)
        #expect(controller.links.count == 2)
        #expect(controller.summary == .init(open: 0, merged: 1, closed: 0, unavailable: 1))
        #expect(controller.summary?.allMerged == false)
        await controller.selectSession(otherSession)
        #expect(controller.links.isEmpty && controller.summary == nil)
        await controller.selectSession(session)
        controller.unlink(second.id, from: session)
        #expect(controller.summary?.allMerged == true)
        await controller.setScope(.accessible)
        #expect(controller.links.isEmpty && controller.rows.isEmpty)

        let relaunched = PullRequestsController(defaults: defaults, list: lists, lookup: lookups)
        #expect(relaunched.scope == .accessible)
        await relaunched.selectSession(session)
        await relaunched.activate()
        #expect(relaunched.links.isEmpty)
        await relaunched.setScope(.personal)
        #expect(relaunched.links.map(\.id) == [first.id])
        #expect(relaunched.links.first?.request?.state == .open)

        let differentAccount = PullRequestsController(
            defaults: defaults,
            list: { _, _, _ in
                PullRequestPage(viewer: Self.other, rows: [], nextCursor: nil)
            },
            lookup: { _, _, _ in
                Issue.record("Lookup received links belonging to a different account")
                return PullRequestLookup(viewer: Self.other, rows: [])
            })
        await differentAccount.selectSession(session)
        await differentAccount.activate()
        #expect(differentAccount.viewer == Self.other && differentAccount.links.isEmpty)
    }

    @MainActor @Test func paginatesDeduplicatesAndDoesNotRequestPastTheSearchLimit() async throws {
        let name = "PullRequestTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let first = record("PR_first")
        let second = record("PR_second", updated: 2)
        let controller = PullRequestsController(
            defaults: defaults,
            list: { _, _, cursor in
                let page = Int(cursor ?? "0") ?? -1
                #expect(page >= 0 && page < 20)
                return PullRequestPage(
                    viewer: Self.viewer, rows: page == 0 ? [first] : [first, second],
                    nextCursor: String(page + 1))
            })
        await controller.activate()
        #expect(controller.canLoadMore)
        for _ in 1...20 { await controller.loadMore() }
        #expect(controller.rows.map(\.id) == [second.id, first.id])
        #expect(controller.capped && !controller.canLoadMore)
        await controller.selectSession(UUID())
        #expect(controller.rows.map(\.id) == [second.id, first.id] && controller.capped)
    }

    @MainActor @Test func failedLookupKeepsTheLinkRemovableWithoutClaimingItMerged() async throws {
        let name = "PullRequestTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let pr = record("PR_first")
        let session = UUID()
        let controller = PullRequestsController(
            defaults: defaults,
            list: { _, filter, _ in
                PullRequestPage(viewer: Self.viewer, rows: filter == .open ? [pr] : [], nextCursor: nil)
            }, lookup: { _, _, _ in throw PullRequestError.request })
        await controller.selectSession(session)
        await controller.activate()
        controller.link(pr.id, to: session)
        await controller.setFilter(.history)
        #expect(controller.error == nil && controller.linkError)
        #expect(controller.links.first?.request == nil)
        #expect(controller.summary == .init(open: 0, merged: 0, closed: 0, unavailable: 1))
        controller.unlink(pr.id, from: session)
        #expect(controller.links.isEmpty && controller.summary == nil && !controller.linkError)
        await controller.setFilter(.open)
        #expect(controller.unlinked.map(\.id) == [pr.id])
    }

    @MainActor @Test func dropsStalePagesAndLinkedLookupsAndHandlesAccountChanges() async throws {
        let name = "PullRequestTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let pr = record("PR_first")
        let work = record("PR_work")
        let pendingPage = Gate<PullRequestPage>()
        let pendingLookup = Gate<PullRequestLookup>()
        let lookups = RequestCounter()
        let session = UUID()
        let controller = PullRequestsController(
            defaults: defaults,
            list: { scope, filter, cursor in
                if cursor != nil { return await pendingPage.wait() }
                let rows = filter == .open ? [scope == .personal ? pr : work] : []
                return PullRequestPage(
                    viewer: Self.viewer, rows: rows,
                    nextCursor: scope == .accessible && filter == .open ? "next" : nil)
            },
            lookup: { _, _, _ in
                let attempt = await lookups.next()
                let response = await pendingLookup.wait()
                if attempt == 1 { #expect(Task.isCancelled) }
                return response
            })

        await controller.selectSession(session)
        await controller.activate()
        controller.link(pr.id, to: session)
        await controller.setScope(.accessible)
        controller.link(work.id, to: session)
        #expect(controller.links.map(\.id) == [work.id])
        let pageTask = Task { await controller.loadMore() }
        try await waitUntil { controller.loading }
        await controller.setScope(.personal)
        await pendingPage.complete(.init(viewer: Self.viewer, rows: [work], nextCursor: "wrong"))
        await pageTask.value
        #expect(controller.rows.map(\.id) == [pr.id] && !controller.canLoadMore)
        #expect(controller.links.map(\.id) == [pr.id])
        let lookupTask = Task { await controller.setFilter(.history) }
        try await waitUntil { controller.loadingLinks }
        await controller.selectSession(UUID())
        await pendingLookup.complete(.init(viewer: Self.other, rows: [pr]))
        await lookupTask.value
        #expect(controller.viewer == Self.viewer && controller.links.isEmpty && controller.error == nil)
        await controller.selectSession(session)
        #expect(controller.error == .accountChanged)
        #expect(controller.rows.isEmpty && controller.links.isEmpty)
    }

    @MainActor @Test func clearsAccountWhenDeactivatedAndRevalidatesBeforeReturningRowsOrLinks() async throws {
        let name = "PullRequestTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let a = record("PR_accountA")
        let b = record("PR_accountB")
        let linkedB = record("PR_savedB", state: .merged)
        let session = UUID()
        defaults.set([linkedB.id], forKey: "pullRequests.links.personal.\(Self.other.id).\(session.uuidString)")
        let lateA = Gate<PullRequestPage>()
        let firstB = Gate<PullRequestPage>()
        let activations = RequestCounter()
        let controller = PullRequestsController(
            defaults: defaults,
            list: { _, _, cursor in
                if cursor != nil { return await lateA.wait() }
                switch await activations.next() {
                case 1: return .init(viewer: Self.viewer, rows: [a], nextCursor: "A_next")
                case 2: return await firstB.wait()
                default: throw PullRequestError.request
                }
            },
            lookup: { _, ids, viewerID in
                #expect(viewerID == Self.other.id && ids == [linkedB.id])
                return PullRequestLookup(viewer: Self.other, rows: [linkedB])
            })
        await controller.selectSession(session)
        await controller.activate()
        controller.link(a.id, to: session)
        #expect(controller.links.map(\.id) == [a.id])
        let oldPage = Task { await controller.loadMore() }
        try await waitUntil { controller.loading }

        controller.deactivate()
        #expect(controller.viewer == nil && controller.rows.isEmpty && controller.links.isEmpty)
        await controller.selectSession(UUID())
        await controller.selectSession(session)
        let newPage = Task { await controller.activate() }
        try await waitUntil { controller.loading }
        await lateA.complete(.init(viewer: Self.viewer, rows: [a], nextCursor: nil))
        await oldPage.value
        #expect(controller.viewer == nil && controller.rows.isEmpty && controller.links.isEmpty)
        await firstB.complete(.init(viewer: Self.other, rows: [b], nextCursor: nil))
        await newPage.value
        #expect(controller.viewer == Self.other && controller.rows.map(\.id) == [b.id])
        #expect(controller.links.map(\.id) == [linkedB.id] && controller.summary?.allMerged == true)

        controller.deactivate()
        await controller.activate()
        #expect(controller.error == .request && controller.viewer == nil)
        #expect(controller.rows.isEmpty && controller.links.isEmpty)
    }

    @Test func suggestsExactBranchBytesUsingTheHeadRepositoryForForks() throws {
        let fixture = try GitFixture()
        let repo = try LocalRepository(path: fixture.repository.path)
        let checkout = ReviewCheckout(task: WorkspaceTask(repository: repo), repository: repo, managed: nil)
        let origin = try #require(GitHubRepository(slug: "Person/FORK"))
        let target = ReviewTarget(checkout: checkout, branch: "caf\u{e9}", head: "123")
        let context = PullRequestCheckout(repository: origin, target: target)
        #expect(context.matches(record("PR_open", ref: "caf\u{e9}", head: "person/fork")))
        #expect(!context.matches(record("PR_merged", state: .merged, ref: "caf\u{e9}", head: "person/fork")))
        #expect(!context.matches(record("PR_decomposed", ref: "cafe\u{301}", head: "person/fork")))
        #expect(!context.matches(record("PR_base", ref: "caf\u{e9}")))
        #expect(!context.matches(record("PR_unknown", ref: "caf\u{e9}", head: nil)))
        let detached = PullRequestCheckout(
            repository: origin,
            target: ReviewTarget(checkout: checkout, branch: nil, head: "123"))
        #expect(!detached.matches(record("PR_open", ref: "caf\u{e9}", head: "person/fork")))
    }

    @Test func verifiesAnActualOriginAndDropsTheMatchWhenHEADIsDetached() async throws {
        let fixture = try GitFixture()
        let review = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let checkout = try review.checkout(at: fixture.repository)
        try fixture.git("remote", "add", "origin", "git@github.com:Person/Project.git")
        try fixture.git("switch", "-qc", "feature")
        let active = try #require(await PullRequestCheckout.inspect(checkout, review: review))
        #expect(active.matches(record("PR_open")))
        try fixture.git("switch", "--detach", "-q", "HEAD")
        let detached = await PullRequestCheckout.inspect(checkout, review: review)
        #expect(detached == nil)
    }
}

private actor Gate<Value: Sendable> {
    private var result: Value?
    private var continuation: CheckedContinuation<Value, Never>?

    func wait() async -> Value {
        if let result { return result }
        return await withCheckedContinuation { continuation = $0 }
    }

    func complete(_ value: Value) {
        result = value
        continuation?.resume(returning: value)
        continuation = nil
    }
}

private actor RequestCounter {
    private var count = 0

    func next() -> Int {
        count += 1
        return count
    }
}
