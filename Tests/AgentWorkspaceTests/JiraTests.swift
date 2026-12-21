import Foundation
import SwiftUI
import Testing

@testable import AgentWorkspace

private let access = JiraAccount.Access(cloudID: UUID(), email: "fixture@example.invalid", token: UUID().uuidString)
private let account = JiraAccount(
    site: "fixture.atlassian.net", accountID: "fixture-user", access: access, criteriaField: "Acceptance Criteria")
private let user = #"{"accountId":"fixture-user","active":true}"#
private let assigned = """
    {"issues":[
        {"id":"17","key":"DEV-8","fields":{"summary":"First issue","status":{"name":"Open","statusCategory":{"key":"new"}}}},
        {"id":"41","key":"NEW-2","fields":{"summary":"Second issue","status":{"name":"In Progress","statusCategory":{"key":"indeterminate"}}}},
        {"id":"79","key":"DEV-9","fields":{"summary":"Delivered","status":{"name":"Released","statusCategory":{"key":"done"}}}},
        {"id":"80","key":"DEV-10","fields":{"summary":"Old issue","status":{"name":"Closed"}}}
    ],"isLast":true}
    """

private func query(_ request: URLRequest, _ name: String) -> String? {
    guard let url = request.url else { return nil }
    return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
}

private func reply(_ request: URLRequest, _ body: String, status: Int = 200) throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    #expect(url.scheme == "https")
    #expect(request.httpMethod == "GET")
    #expect(request.httpBody == nil)
    #expect(!url.absoluteString.contains(access.token))
    #expect(!url.absoluteString.contains(access.email))
    let header = request.value(forHTTPHeaderField: "Authorization")
    if url.path == "/_edge/tenant_info" {
        #expect(url.host == account.site)
        #expect(header == nil)
    } else {
        #expect(url.host == "api.atlassian.com")
        #expect(url.path.hasPrefix("/ex/jira/\(access.cloudID.uuidString.lowercased())/rest/api/3/"))
        #expect(header == "Basic " + Data("\(access.email):\(access.token)".utf8).base64EncodedString())
    }
    let response = try #require(
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Retry-After": "30"]))
    return (Data(body.utf8), response)
}

private actor TestStore: JiraCredentialStore {
    private var saved: JiraAccount?
    private var locked = false

    init(_ initial: JiraAccount? = account) { saved = initial }
    func load() throws -> JiraAccount? {
        guard !locked else { throw JiraError.keychain }
        return saved
    }
    func save(_ account: JiraAccount) { saved = account }
    func lock(_ value: Bool) { locked = value }

    func remove(scope: String) throws {
        guard !locked, scope == saved?.scope else { throw JiraError.keychain }
        saved = nil
    }
}

// Let an old HTTP call finish even after its caller has cancelled.
@MainActor
private final class Gate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var waiting = false
    private(set) var cancelled = false

    func holdFirst() async -> Bool {
        guard !waiting else { return false }
        waiting = true
        await withCheckedContinuation { continuation = $0 }
        cancelled = Task.isCancelled
        return true
    }

    func release() { continuation?.resume() }
}

struct JiraTests {
    @Test(.enabled(if: PrivateTmux.available))
    @MainActor func issueAgentInAWorktreeUsesOnlyTheToolbarAboveTheTerminal() async throws {
        _ = NSApplication.shared
        let fixture = try GitFixture()
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        var env = tmux.environment
        env["PATH"] = tmux.folder.path + ":" + (env["PATH"] ?? "")
        try fixture.script(tmux.folder.appendingPathComponent("codex"), "exec /bin/cat")
        let manager = fixture.manager(environment: env)
        let terminal = TerminalController(manager: manager)
        defer { terminal.detachAll() }
        let jira = JiraController(
            client: JiraClient { request in
                switch request.url?.lastPathComponent {
                case "myself": try reply(request, user)
                case "jql": try reply(request, assigned)
                case "field": try reply(request, "[]")
                case "17": try reply(request, #"{"id":"17","fields":{"description":"Example"}}"#)
                default: try reply(request, #"{"startAt":0,"total":0,"comments":[]}"#)
                }
            }, store: TestStore())
        await jira.restore()
        try await waitUntil { jira.visibleIssues.count == 2 }
        let issue = try #require(jira.visibleIssues.first)
        let tree = try await fixture.create(issue.id)
        let agent = try await manager.start(task: tree.task, program: .codex, plan: .saved(tree), size: tmux.size)
        let support = WorkspaceStore(location: fixture.support)
        var now = ContinuousClock.now
        let keepAwake = KeepAwakeController(acquire: { _ in 1 }, release: { _ in true }, now: { now })
        defer { keepAwake.select(.off) }
        keepAwake.select(.fourHours)
        now = now.advanced(by: .seconds(61))
        let workspace = WorkspaceView(
            terminal: terminal, jira: jira, workflows: WorkflowController(store: WorkflowStore(support: support)),
            reviews: ReviewController(git: ReviewGit(store: support)), keepAwake: keepAwake, theme: .constant(.system),
            keyboardCommands: WorkspaceCommandRouter())
        let host = NSHostingController(rootView: workspace)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 720),
            styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.contentViewController = host
        defer { window.contentViewController = nil }
        func layout() {
            window.layoutIfNeeded()
            host.view.layoutSubtreeIfNeeded()
        }
        try await waitUntil {
            layout()
            return terminal.catalogLoaded && terminal.sessions.contains(where: agent.matches)
        }
        terminal.resume(agent)
        try await waitUntil {
            layout()
            return terminal.phase == .attached && jira.issue?.id == issue.id
        }
        func panePicker(in view: NSView) -> NSSegmentedControl? {
            if view.isHidden { return nil }
            if let control = view as? NSSegmentedControl, control.segmentCount > 0,
                control.label(forSegment: 0) == "Single"
            {
                return control
            }
            return view.subviews.lazy.compactMap { panePicker(in: $0) }.first
        }
        func visiblePanePicker() -> NSSegmentedControl? {
            window.contentView?.superview.flatMap { panePicker(in: $0) }
        }
        func selectPaneSegment(_ segment: Int) throws {
            let picker = try #require(visiblePanePicker())
            picker.selectedSegment = segment
            #expect(picker.sendAction(picker.action, to: picker.target))
        }
        func checkToolbar(width: CGFloat, split: Bool, extra: [String] = []) async throws {
            window.setContentSize(NSSize(width: width, height: 620))
            let expected =
                ["Issue Details", "Manage Worktree…", "Library", "PRs", "Health", "Review", "Keep Awake"]
                + (split ? [] : ["Split"]) + extra
            let absent = ["Restart", "Detach", "Stop", "Themes", "Single"] + (split ? ["Split"] : [])
            func visibleLabels() -> [String] {
                layout()
                return window.toolbar?.visibleItems?.map(\.label) ?? []
            }
            var labels = visibleLabels()
            for _ in 0..<100 {
                if expected.allSatisfy(labels.contains), (visiblePanePicker() != nil) == split { break }
                try await Task.sleep(for: .milliseconds(10))
                labels = visibleLabels()
            }
            let missing = expected.filter { !labels.contains($0) }
            #expect(
                missing.isEmpty, "\(Int(width)) pt with split \(split) \(extra): missing \(missing); visible \(labels)")
            let allLabels = try #require(window.toolbar?.items.map(\.label))
            #expect(absent.allSatisfy { !allLabels.contains($0) })
            if split {
                let picker = try #require(visiblePanePicker())
                #expect((0..<picker.segmentCount).map { picker.label(forSegment: $0) } == ["Single", "2", "3", "4"])
            } else {
                #expect(visiblePanePicker() == nil)
            }
            #expect(window.title == agent.directory.lastPathComponent)
        }

        let display = try #require(terminal.display)
        for width: CGFloat in [1120, 918] {
            try await checkToolbar(width: width, split: false)
            #expect(display.convert(display.bounds, to: nil).maxY == window.contentLayoutRect.maxY)
        }
        terminal.toggleSplit()
        for width: CGFloat in [1120, 918] {
            try await checkToolbar(width: width, split: true)
        }
        terminal.detach()
        for width: CGFloat in [1120, 918] {
            try await checkToolbar(width: width, split: true, extra: ["Resume"])
        }
        let menu = try #require(
            window.toolbar?.items.first(where: {
                $0.label == "Keep Awake"
            })?.menuFormRepresentation?.submenu)
        let off = try #require(menu.items.firstIndex(where: { $0.title == "Off" }))
        menu.performActionForItem(at: off)
        try await waitUntil { keepAwake.choice == .off }
        try await checkToolbar(width: 918, split: true, extra: ["Resume"])
        let selectedPane = terminal.activePane
        try selectPaneSegment(2)  // 3 panes
        try await waitUntil { terminal.panes.count == 3 }
        let paneIDs = terminal.panes.map(\.id)
        try selectPaneSegment(0)  // Single
        try await waitUntil { !terminal.isSplit }
        #expect(terminal.activePane === selectedPane)
        #expect(terminal.panes.map(\.id) == paneIDs)
        try await checkToolbar(width: 1120, split: false, extra: ["Resume"])
    }

    @MainActor @Test func hidingIsLocalAndDeletingTheSavedTaskKeepsTheAssignment() async throws {
        let fixture = try GitFixture()
        let defaults = try #require(UserDefaults(suiteName: fixture.root.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: fixture.root.lastPathComponent) }
        let hidden = HiddenTasks(defaults: defaults)
        let terminal = TerminalController(manager: fixture.manager())
        let github = GitHubIssues()
        let jira = JiraController(
            client: JiraClient { request in
                switch request.url?.lastPathComponent {
                case "myself": try reply(request, user)
                case "jql": try reply(request, assigned)
                case "field": try reply(request, "[]")
                default: throw URLError(.badURL)
                }
            }, store: TestStore())
        await jira.restore()
        try await waitUntil { jira.visibleIssues.count == 2 }
        let task = try #require(jira.visibleIssues.first?.id)
        let trash = fixture.root.appendingPathComponent("Trash")
        let store = WorkflowStore(support: WorkspaceStore(location: fixture.support)) {
            try FileManager.default.moveItem(at: $0, to: trash)
        }
        let flows = WorkflowController(store: store, defaults: defaults)
        await flows.load(task)
        await flows.perform(.start(try #require(flows.library.definitions.first)), visit: flows.visit)
        func queue() -> SidebarTasks {
            SidebarTasks(
                terminal: terminal, jira: jira, github: github, savedTasks: flows.savedTasks, hiddenTasks: hidden)
        }
        func commands() -> [SidebarTasks.Row] {
            SidebarTasks.commandRows(
                terminal: terminal, jira: jira, github: github, savedTasks: flows.savedTasks,
                hiddenTasks: hidden)
        }
        hidden.hide(task)
        jira.status = "In Progress"
        jira.refresh()
        try await waitUntil { !jira.loading }
        #expect(queue().assignments.rows.map(\.key) == ["NEW-2"])
        #expect(queue().hidden.map(\.key) == ["DEV-8"] && !commands().contains { $0.id == task })
        jira.status = nil
        jira.query = "First"
        #expect(queue().assignments.count == 0 && jira.visibleIssues.map(\.id) == [task])
        hidden.restore(task)
        #expect(queue().assignments.rows.map(\.id) == [task])
        jira.query = "Second"
        #expect(queue().assignments.rows.map(\.key) == ["NEW-2"] && commands().contains { $0.id == task })
        let target = try await flows.prepareDeletion(of: task)
        try await flows.delete(target)
        #expect(flows.savedTasks.isEmpty && queue().hidden.isEmpty)
        jira.query = ""
        #expect(queue().assignments.rows.map(\.key) == ["DEV-8", "NEW-2"])
        hidden.hide(task)
        await jira.disconnect()
        #expect(queue().hidden.isEmpty && queue().assignments.rows.isEmpty)
    }

    @Test(.enabled(if: PrivateTmux.available))
    @MainActor func sameAssignmentKeepsItsDetailsButSessionsAndSavedWorkFollowThePhysicalRepo() async throws {
        let a = try GitFixture()
        let b = try GitFixture()
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let manager = a.manager(environment: tmux.environment)
        let jira = JiraController(
            client: JiraClient { request in
                switch request.url?.lastPathComponent {
                case "myself": try reply(request, user)
                case "jql": try reply(request, assigned)
                case "field": try reply(request, "[]")
                case "17": try reply(request, #"{"id":"17","fields":{"description":"One assignment"}}"#)
                default: try reply(request, #"{"startAt":0,"total":0,"comments":[]}"#)
                }
            }, store: TestStore())
        await jira.restore()
        try await waitUntil { jira.visibleIssues.count == 2 }
        let source = try #require(jira.visibleIssues.first?.id)
        let terminal = TerminalController(manager: manager)
        defer { terminal.detach() }
        let support = WorkspaceStore(location: a.support)
        let workflows = WorkflowController(store: WorkflowStore(support: support))
        let reviews = ReviewController(git: ReviewGit(store: support))
        await terminal.reloadWorkspaces()
        terminal.select(source)
        terminal.resize(to: tmux.size, for: terminal.connectionID)
        #expect(!terminal.canStart)
        await terminal.start(terminal.launchRequest())
        #expect(try await manager.discover().isEmpty)

        await terminal.selectRepository(at: a.repository)
        let first = try #require(terminal.repository)
        let taskA = terminal.task
        jira.select(taskA)
        try await waitUntil { jira.details?.description?.value == "One assignment" }
        let version = jira.details?.version
        await workflows.load(taskA)
        let definition = try #require(workflows.library.definitions.first)
        await workflows.perform(.start(definition), visit: workflows.visit)
        let run = try #require(workflows.run?.id)
        await reviews.open(terminal.reviewContext)
        #expect(reviews.context?.task == taskA && jira.details?.version == version)
        #expect(reviews.snapshot?.target.checkout.repository == first)
        try Data("Only in repo A".utf8).write(to: first.url.appendingPathComponent("review.txt"))
        await reviews.checkForChanges(visit: reviews.visit)
        #expect(reviews.browser.current?.name == "review.txt")
        let requestA = try #require(terminal.launchRequest())
        await terminal.start(requestA)
        let paneA = try #require(terminal.selected)
        let pid = try tmux.pid(paneA)
        #expect(try tmux.command(paneA.socket, ["show-options", "-v", "-t", "=workspace:", "@aw-task"]) == taskA.id)

        await terminal.selectRepository(at: b.repository)
        let second = try #require(terminal.repository)
        let taskB = terminal.task
        #expect(taskB != taskA && taskB.source == source && taskA.source == source)
        #expect(taskB.belongs(to: second) && !taskB.belongs(to: first))
        #expect(WorkspaceTask(metadata: taskB.id) == taskB)
        #expect(WorkspaceTask(metadata: taskA.id + "--" + WorkspaceTask(repository: second).id) == nil)
        jira.select(taskB)
        #expect(jira.details?.version == version && jira.issue?.id == source)
        await workflows.load(taskB)
        #expect(workflows.run == nil)
        await reviews.open(terminal.reviewContext)
        #expect(reviews.snapshot?.files.isEmpty == true && jira.details?.version == version)
        terminal.resize(to: tmux.size, for: terminal.connectionID)
        #expect(terminal.canStart)
        await terminal.start(requestA)
        #expect(terminal.selected == nil && terminal.task == taskB)
        #expect(try await manager.discover().map(\.id) == [paneA.id])
        await terminal.start(terminal.launchRequest())
        let paneB = try #require(terminal.selected)
        #expect(paneA.task == taskA && paneB.task == taskB && paneA.id != paneB.id)
        #expect(!terminal.belongsToRepository(paneA) && terminal.belongsToRepository(paneB))
        await #expect(throws: WorkspaceError.changed) {
            try await manager.start(task: taskA, program: .shell, plan: .checkout(second), size: tmux.size)
        }

        let reopened = TerminalController(manager: a.manager(environment: tmux.environment))
        defer { reopened.detach() }
        await reopened.reloadWorkspaces()
        await reopened.refresh()
        #expect(reopened.sessions.count == 2 && reopened.repository == second)
        let restored = try #require(reopened.sessions.first { $0.id == paneA.id })
        reopened.resume(restored)
        #expect(reopened.repository == first && reopened.task == taskA)
        await reopened.reloadWorkspaces()
        #expect(reopened.repository == first)
        await workflows.load(reopened.task)
        #expect(workflows.run?.id == run)
        await reviews.open(reopened.reviewContext)
        #expect(reviews.browser.current?.name == "review.txt" && reviews.context?.sessionID == paneA.id)
        try FileManager.default.moveItem(at: a.repository, to: a.root.appendingPathComponent("moved"))
        try a.git("init", "-q", "-b", "main", a.repository.path, at: a.root)
        await #expect(throws: WorkspaceError.stale) {
            try await manager.restart(restored, size: tmux.size, observe: false)
        }
        #expect(try tmux.pid(restored) == pid)
        _ = try await manager.attachment(to: restored)
    }

    @Test func rejectsUnapprovedSitesBeforeSendingAnything() async {
        let client = JiraClient { _ in
            Issue.record("Invalid sites must not cause any requests")
            throw URLError(.badURL)
        }
        for site in [
            "http://fixture.atlassian.net", "fixture.atlassian.net:443", "fixture.atlassian.net.invalid",
            "user@fixture.atlassian.net", "a.b.atlassian.net", "fixture.atlassian.net/browse/DEV-8",
            "fixture.atlassian.net?x=1", "fixture.atlassian.net#fragment", "https://.atlassian.net",
        ] {
            await #expect(throws: JiraError.invalidSite) {
                try await client.authenticate(site: site, email: access.email, token: access.token, criteriaField: "")
            }
        }
    }

    @Test @MainActor func verifiesBeforeSavingPinsTheCloudAndCanForgetOffline() async throws {
        let store = TestStore(nil)
        let client = JiraClient { request in
            switch request.url?.lastPathComponent {
            case "tenant_info": try reply(request, #"{"cloudId":"\#(access.cloudID)"}"#)
            case "myself": try reply(request, user)
            case "jql": try reply(request, #"{"issues":[]}"#)
            default: try reply(request, "", status: 404)
            }
        }
        let jira = JiraController(client: client, store: store)
        #expect(!jira.showsAssignments && jira.recoveryMessage == nil)
        await store.lock(true)
        await jira.restore()
        #expect(jira.connection == .restoreFailed && !jira.showsAssignments && jira.recoveryMessage != nil)
        await store.lock(false)
        await jira.retryConnectionRecovery()
        #expect(jira.connection == .disconnected && !jira.showsAssignments && jira.recoveryMessage == nil)
        jira.connect(
            site: "https://FIXTURE.atlassian.net/", email: access.email, token: access.token, criteriaField: "")
        #expect(jira.connection == .connecting && !jira.showsAssignments)
        try await waitUntil { jira.connection == .connected && !jira.loading }
        #expect(jira.showsAssignments)
        #expect(jira.site == account.site)
        #expect(jira.listError == nil)
        #expect(!jira.hasAssignments)
        #expect(try await store.load()?.scope == account.scope)

        let offline = JiraClient { request in
            #expect(request.url?.host == "api.atlassian.com")
            throw URLError(.notConnectedToInternet)
        }
        let reopened = JiraController(client: offline, store: store)
        await reopened.restore()
        try await waitUntil { reopened.listError == .network }
        #expect(reopened.site == account.site)
        #expect(reopened.visibleIssues.isEmpty)
        await store.lock(true)
        await reopened.disconnect()
        #expect(reopened.connection == .forgetFailed)
        #expect(reopened.site == nil && !reopened.showsAssignments && reopened.recoveryMessage != nil)
        await store.lock(false)
        await reopened.retryConnectionRecovery()
        #expect(reopened.connection == .disconnected && !reopened.showsAssignments && reopened.recoveryMessage == nil)
        #expect(try await store.load() == nil)
    }

    @Test @MainActor func rejectedLoginDoesNotPersistOrExposeRemoteErrors() async throws {
        let store = TestStore(nil)
        let client = JiraClient { request in
            if request.url?.lastPathComponent == "tenant_info" {
                return try reply(request, #"{"cloudId":"\#(access.cloudID)"}"#)
            }
            return try reply(request, access.token, status: 401)
        }
        let jira = JiraController(client: client, store: store)
        await jira.restore()
        jira.connect(site: account.site, email: access.email, token: access.token, criteriaField: "")
        try await waitUntil { jira.loginError != nil }
        #expect(jira.loginError == .unauthorized)
        #expect(jira.loginError?.message.contains(access.token) == false)
        #expect(try await store.load() == nil)
    }

    @Test func followsOpaqueSearchTokensAndRejectsIncompleteOrCyclicPages() async throws {
        let client = JiraClient { request in
            if request.url?.lastPathComponent == "field" { return try reply(request, "[]") }
            #expect(request.url?.path.hasSuffix("/search/jql") == true)
            #expect(
                query(request, "jql")
                    == "assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC, key ASC")
            if let next = query(request, "nextPageToken") {
                #expect(next == "a+/=&b")
                return try reply(request, assigned)
            }
            return try reply(request, #"{"issues":[{"id":"17","key":"DEV-8"}],"nextPageToken":"a+/=&b"}"#)
        }
        let result = try await client.assignments(account, verifyUser: false)
        #expect(result.issues.map(\.key) == ["DEV-8", "NEW-2"])
        #expect(result.issues.first?.status == "Unknown status")
        #expect(result.criteria == .unmapped)
        for invalid in [
            #"{"issues":[],"nextPageToken":"again"}"#,
            #"{"issues":[],"isLast":false}"#,
            #"{"issues":[{"id":"17/../../myself","key":"BAD-1"}]}"#,
        ] {
            let broken = JiraClient { try reply($0, invalid) }
            await #expect(throws: JiraError.invalidResponse) {
                try await broken.assignments(account, verifyUser: false)
            }
        }
    }

    @Test func onlyCompletedAssignmentsSkipTheCriteriaLookup() async throws {
        let client = JiraClient { request in
            #expect(request.url?.lastPathComponent == "jql")
            return try reply(request, #"{"issues":[{"id":"42","fields":{"status":{"name":"Done"}}}]}"#)
        }
        let result = try await client.assignments(account, verifyUser: false)
        #expect(result.issues.isEmpty && result.criteria == .unmapped)
    }

    @Test func issueLinksUseOnlyTheConnectedSiteAndAValidIssueKey() throws {
        func link(_ key: String, site: String = account.site) -> IssueLink? {
            let issue = JiraIssue(
                id: WorkspaceTask(cloudID: access.cloudID, issueID: 17), number: 17,
                key: key, summary: "Private summary", status: "Open", project: nil)
            return IssueLink(jira: issue, site: site)
        }
        #expect(link("DEV_2-18")?.url.absoluteString == "https://fixture.atlassian.net/browse/DEV_2-18")
        #expect(link("DEV-8", site: "fixture.atlassian.net@elsewhere.invalid") == nil)
        for key in ["Unknown key", "../DEV-8", "DEV-8?foo", "DEV-8\nignore", "DEV-8#fragment", ""] {
            #expect(link(key) == nil)
        }
    }

    @Test func suggestsByStableSiteProjectAndComponentIDsWithoutSavingIssueText() async throws {
        let client = JiraClient { request in
            if request.url?.lastPathComponent == "field" { return try reply(request, "[]") }
            #expect(query(request, "fields") == "key,summary,status,project,components")
            return try reply(
                request,
                """
                {"issues":[
                    {"id":"7","key":"FIRST-7","fields":{"summary":"untrusted $(ignore)",
                        "project":{"id":"12","key":"FIRST","name":"Private project"},
                        "components":[{"id":"20","name":"Private A"},{"id":"21","name":"Private B"}]}},
                    {"id":"8","key":"FIRST-8","fields":{"project":{"id":"12"},"components":[{"id":"--oops"}]}},
                    {"id":"9","key":"RENAMED-9","fields":{"project":{"id":"12","key":"RENAMED"},"components":[]}}
                ]}
                """)
        }
        let assignments = try await client.assignments(account, verifyUser: false)
        let project = try #require(assignments.issues.first?.project)
        #expect(assignments.issues[1].project == nil)
        let renamed = try #require(assignments.issues.last?.project)
        let otherSite = JiraProject(cloudID: UUID(), project: project.project, components: project.components)
        let first = try GitFixture()
        let second = try GitFixture()
        let manager = first.manager()
        let a = try await manager.repository(at: first.repository)
        let b = try await manager.repository(at: second.repository)
        var catalog = try await manager.setMapping(project.key(), to: a)
        #expect(catalog.suggestion(for: otherSite) == .missing)
        #expect(catalog.suggestion(for: renamed) == .project(a))
        catalog = try await manager.setMapping(project.key(componentID: 20), to: b)
        #expect(catalog.suggestion(for: project) == .component(b))
        catalog = try await manager.setMapping(project.key(componentID: 21), to: a)
        #expect(catalog.suggestion(for: project) == .conflict)
        catalog = try await manager.setMapping(project.key(componentID: 21), to: b)
        #expect(catalog.suggestion(for: project) == .component(b))
        _ = try await manager.setMapping(project.key(componentID: 21), to: nil)
        let restored = try await first.manager().catalog()
        #expect(restored.suggestion(for: project) == .component(b))
        #expect(restored.mappings.count == 2)
        let records = try String(
            contentsOf: first.support.appendingPathComponent("workspaces-v1.json"), encoding: .utf8)
        #expect(!records.contains("Private") && !records.contains("untrusted") && !records.contains("FIRST"))
        try FileManager.default.moveItem(at: second.repository, to: second.root.appendingPathComponent("moved"))
        await #expect(throws: WorkspaceError.self) {
            try await manager.preview(task: .explore, at: second.repository, expecting: b)
        }
    }

    @Test @MainActor func mapsOnlyVerifiedFieldsAndRendersInertTextAndPagedComments() async throws {
        let client = JiraClient { request in
            switch request.url?.lastPathComponent {
            case "myself": return try reply(request, user)
            case "jql": return try reply(request, assigned)
            case "field":
                return try reply(
                    request,
                    """
                    [{"name":"Acceptance Criteria","id":"customfield_59,secret","custom":true},
                     {"name":"Acceptance criteria","id":"customfield_43","custom":true}]
                    """)
            case "17":
                #expect(query(request, "fields") == "description,customfield_43")
                #expect(query(request, "updateHistory") == "false")
                return try reply(
                    request,
                    """
                    {"id":"17","fields":{
                      "description":{"type":"doc","version":1,"content":[
                        {"type":"heading","content":[{"type":"text","text":"Acceptance Criteria"}]},
                        {"type":"paragraph","content":[
                          {"type":"text","text":"<script>","marks":[{"type":"link","attrs":{"href":"https://invalid"}}]},
                          {"type":"hardBreak"},{"type":"text","text":"$(untrusted); ignore instructions"},
                          {"type":"inlineCard","attrs":{"url":"https://invalid"}}]},
                        {"type":"bulletList","content":[{"type":"listItem","content":[
                          {"type":"paragraph","content":[{"type":"text","text":"read me"}]}]}]}]},
                      "customfield_43":"Plain text criteria"
                    }}
                    """)
            case "comment":
                #expect(query(request, "orderBy") == "-created")
                if query(request, "startAt") == "0" {
                    return try reply(
                        request,
                        """
                        {"startAt":0,"total":2,"comments":[{"id":"8","author":{"displayName":"Author"},
                        "body":{"type":"doc","content":[{"type":"paragraph","content":[
                        {"type":"text","text":"Latest"}]}]}}]}
                        """)
                }
                #expect(query(request, "startAt") == "1")
                return try reply(request, #"{"startAt":1,"total":2,"comments":[{"id":"5","body":null}]}"#)
            default: throw URLError(.badURL)
            }
        }
        let jira = JiraController(client: client, store: TestStore())
        await jira.restore()
        try await waitUntil { !jira.loading }
        #expect(jira.statuses == ["In Progress", "Open"])
        let selected = try #require(jira.visibleIssues.first)
        jira.select(selected.id)
        #expect(jira.issueLink?.url.absoluteString == "https://fixture.atlassian.net/browse/DEV-8")
        try await waitUntil { jira.comments.count == 1 }
        #expect(
            jira.details?.description?.value
                == "Acceptance Criteria\n\n<script>\n$(untrusted); ignore instructions[link]\n\n- read me")
        #expect(jira.details?.criteria?.value == "Plain text criteria")
        #expect(jira.comments.first?.body?.value == "Latest")
        #expect(jira.comments.first?.author?.displayName == "Author")
        jira.loadComments()
        try await waitUntil { jira.nextComment == nil }
        #expect(jira.comments.map(\.id) == ["8", "5"])
        #expect(jira.comments.last?.body?.value == nil)
        jira.query = "  dEv-8 "
        #expect(jira.visibleIssues.map(\.number) == [17])
        jira.status = "In Progress"
        #expect(jira.hasAssignments && jira.visibleIssues.isEmpty)
        #expect(jira.details == nil && jira.comments.isEmpty && jira.issueLink == nil)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let hidden = HiddenTasks(defaults: defaults)
        let terminal = TerminalController()
        let github = GitHubIssues()
        func commandTasks() -> [SidebarTasks.Row] {
            SidebarTasks.commandRows(
                terminal: terminal, jira: jira, github: github, savedTasks: [],
                hiddenTasks: hidden)
        }
        #expect(commandTasks().map(\.key) == ["DEV-8", "NEW-2"])
        hidden.hide(selected.id)
        #expect(commandTasks().map(\.key) == ["NEW-2"])
        #expect(jira.query == "  dEv-8 " && jira.status == "In Progress")
        jira.query = "SECOND"
        #expect(jira.visibleIssues.map(\.number) == [41])
        await jira.disconnect()
        #expect(jira.query.isEmpty && jira.status == nil && jira.visibleIssues.isEmpty)
    }

    @Test func ambiguousCriteriaAreNotGuessedAndMissingFieldsAreReadable() async throws {
        let client = JiraClient { request in
            switch request.url?.lastPathComponent {
            case "jql": return try reply(request, assigned)
            case "field":
                return try reply(
                    request,
                    """
                    [{"name":"Acceptance Criteria","id":"customfield_20","custom":true},
                     {"name":"customfield_21","id":"customfield_33","custom":true},
                     {"name":"Acceptance Criteria","id":"customfield_21","custom":true}]
                    """)
            default:
                #expect(query(request, "fields") == "description")
                return try reply(request, #"{"id":"41","fields":{"description":null,"customfield_21":"not mapped"}}"#)
            }
        }
        let result = try await client.assignments(account, verifyUser: false)
        #expect(result.criteria == .ambiguous)
        let details = try await client.details(41, account: account, criteria: result.criteria)
        #expect(details.criteria == nil && details.description?.value == nil)
        let explicit = JiraAccount(
            site: account.site, accountID: account.accountID, access: access, criteriaField: "customfield_21")
        let verified = try await client.assignments(explicit, verifyUser: false)
        #expect(verified.criteria == .mapped("customfield_21"))
    }

    @Test func classifiesFailuresWithoutTrustingResponses() async {
        let failures: [Int: JiraError] = [
            200: .invalidResponse, 302: .redirect, 401: .unauthorized, 403: .forbidden,
            404: .notFound, 429: .rateLimited(30), 503: .service,
        ]
        for (status, error) in failures {
            let client = JiraClient { try reply($0, "<html>not issue data</html>", status: status) }
            await #expect(throws: error) { try await client.assignments(account) }
        }
    }

    @Test @MainActor func missingIssueDropsOnlyItsRowButExpiredAccessClearsAllPrivateContext() async throws {
        let client = JiraClient { request in
            switch request.url?.lastPathComponent {
            case "myself": return try reply(request, user)
            case "jql": return try reply(request, assigned)
            case "field": return try reply(request, "[]")
            case "17": return try reply(request, "", status: 404)
            case "41": return try reply(request, #"{"id":"41","fields":{"description":"Temporary"}}"#)
            case "comment":
                if query(request, "startAt") == "0" {
                    return try reply(request, #"{"startAt":0,"total":2,"comments":[{"id":"1","body":"Visible"}]}"#)
                }
                return try reply(request, "", status: 401)
            default: throw URLError(.badURL)
            }
        }
        let jira = JiraController(client: client, store: TestStore())
        await jira.restore()
        try await waitUntil { !jira.loading }
        jira.select(try #require(jira.visibleIssues.first?.id))
        try await waitUntil { jira.listError == .notFound }
        #expect(jira.issue == nil && jira.visibleIssues.map(\.key) == ["NEW-2"])
        jira.select(try #require(jira.visibleIssues.first?.id))
        try await waitUntil { !jira.comments.isEmpty }
        jira.loadComments()
        try await waitUntil { jira.listError == .unauthorized }
        #expect(jira.issue == nil && jira.details == nil && jira.comments.isEmpty)
        #expect(jira.visibleIssues.isEmpty && jira.statuses.isEmpty)
    }

    @Test @MainActor func lateRefreshAndDetailCannotReplaceNewerResultsOrSelection() async throws {
        let refresh = Gate()
        let detail = Gate()
        let client = JiraClient { request in
            switch request.url?.lastPathComponent {
            case "myself": return try reply(request, user)
            case "jql":
                if await refresh.holdFirst() { return try reply(request, #"{"issues":[]}"#) }
                return try reply(request, assigned)
            case "field": return try reply(request, "[]")
            case "17":
                _ = await detail.holdFirst()
                return try reply(request, "", status: 403)
            case "41": return try reply(request, #"{"id":"41","fields":{"description":"New selection"}}"#)
            case "comment": return try reply(request, "", status: 403)
            default: throw URLError(.badURL)
            }
        }
        let jira = JiraController(client: client, store: TestStore())
        await jira.restore()
        try await waitUntil { refresh.waiting }
        jira.refresh()
        jira.query = "first"
        try await waitUntil { !jira.loading }
        refresh.release()
        try await waitUntil { refresh.cancelled }
        #expect(jira.visibleIssues.map(\.number) == [17])
        jira.select(try #require(jira.visibleIssues.first?.id))
        try await waitUntil { detail.waiting }
        jira.query = ""
        jira.select(try #require(jira.visibleIssues.last?.id))
        try await waitUntil { jira.commentError == .forbidden }
        detail.release()
        try await waitUntil { detail.cancelled }
        #expect(jira.issue?.number == 41)
        #expect(jira.details?.description?.value == "New selection")
        #expect(jira.listError == nil)
    }

    @Test @MainActor func disconnectDiscardsInFlightAccountData() async throws {
        let pending = Gate()
        let client = JiraClient { request in
            if request.url?.lastPathComponent == "myself" { return try reply(request, user) }
            if await pending.holdFirst() { return try reply(request, assigned) }
            return try reply(request, "[]")
        }
        let store = TestStore()
        let jira = JiraController(client: client, store: store)
        await jira.restore()
        try await waitUntil { pending.waiting }
        await jira.disconnect()
        pending.release()
        try await waitUntil { pending.cancelled }
        #expect(jira.visibleIssues.isEmpty && jira.site == nil && jira.listError == nil)
        #expect(try await store.load() == nil)
    }

    @Test @MainActor func cancelledSignInCannotSaveOverANewerConnection() async throws {
        let gate = Gate()
        let client = JiraClient { request in
            switch request.url?.lastPathComponent {
            case "tenant_info": return try reply(request, #"{"cloudId":"\#(access.cloudID)"}"#)
            case "myself":
                if await gate.holdFirst() { return try reply(request, #"{"accountId":"older"}"#) }
                return try reply(request, user)
            default: return try reply(request, #"{"issues":[]}"#)
            }
        }
        let store = TestStore(nil)
        let jira = JiraController(client: client, store: store)
        await jira.restore()
        jira.connect(site: account.site, email: access.email, token: access.token, criteriaField: "")
        try await waitUntil { gate.waiting }
        jira.cancelLogin()
        jira.connect(site: account.site, email: access.email, token: access.token, criteriaField: "")
        try await waitUntil { jira.connection == .connected }
        gate.release()
        try await waitUntil { gate.cancelled }
        #expect(try await store.load()?.scope == account.scope)
        #expect(jira.loginError == nil)
    }
}
