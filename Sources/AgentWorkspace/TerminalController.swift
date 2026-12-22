import AppKit
import Observation

@MainActor
@Observable
final class TerminalController {
    enum Phase { case idle, connecting, attached }
    enum LaunchMode { case current, switchBranch, branch, worktree }
    struct LaunchRequest: Equatable {
        let paneID: UUID
        let task: WorkspaceTask
        let program: Program
        let suggestedName: String?
        let plan: LaunchPlan
        let workflowStep: WorkflowStep?
    }
    struct SessionStart: Equatable {
        let id: UUID
        let checkout: ReviewCheckout
    }
    enum Operation: String {
        case choosing = "Opening repository"
        case fetching = "Fetching origin"
        case updating = "Getting latest changes"
        case switching = "Switching branches"
        case fetchingAndStarting = "Fetching origin and starting"
        case starting = "Starting"
        case stopping = "Stopping"
        case restarting = "Restarting"
        case marking = "Updating session"
        case tab = "Updating tabs"
    }

    var observeAgentCommands = true
    private(set) var tabs: [UUID: [TerminalTab]] = [:]
    private(set) var catalog = WorkspaceCatalog()
    private(set) var catalogLoaded = false
    private(set) var catalogError: String?
    private var catalogRequest: UUID?
    private var checkoutRequest: UUID?
    private(set) var checkout: RepositorySnapshot?
    private(set) var checkoutError: String?
    private(set) var gitNotice: String?
    private var restoredRepository = false
    private(set) var repository: LocalRepository?
    private(set) var repositoryTask: WorkspaceTask?
    private var chosenMode: LaunchMode?
    private var nextWorkflowStep: WorkflowStep?
    var launchName: String?
    var launchBase: LocalBranch?
    var latestFromOrigin = false
    private(set) var task: WorkspaceTask = .explore
    private(set) var sessions: [WorkspaceSession] = []
    private var undiscoveredSessionIDs: Set<UUID> = []
    private(set) var lastSessionStart: SessionStart?
    private(set) var sessionBranches: [UUID: String] = [:]
    @ObservationIgnored private var branchRead: Task<Void, Never>?
    @ObservationIgnored private var inventoryDate: ContinuousClock.Instant?
    private var inventories: [UUID: SessionCheckoutInventory] = [:]
    @ObservationIgnored private var inventoryRequest = 0
    @ObservationIgnored private var acceptedInventoryRequests: [UUID: Int] = [:]
    @ObservationIgnored private var locationHistory: [UUID: SessionLocationHistory] = [:]
    @ObservationIgnored private var activitySampleDates: [UUID: Date] = [:]
    private(set) var sessionActivity: [UUID: SessionActivity] = [:]
    private var activity: [UUID: AgentReading] = [:]
    private var specialists: [UUID: SpecialistObservation] = [:]
    private(set) var specialistHistory: [SpecialistTabScope: SpecialistTabHistory] = [:]
    @ObservationIgnored private var specialistTabs: [UUID: [UInt32: UUID]] = [:]
    @ObservationIgnored private var specialistGaps: [UUID: Date] = [:]
    private(set) var panes = [TerminalPane()]
    private(set) var activeIndex = 0
    private(set) var isSplit = false
    @ObservationIgnored private var focusedAt: [UUID: TimeInterval] = [:]
    @ObservationIgnored private var paneFocusGeneration = UUID()
    private var operationIndex: Int?
    private(set) var operation: Operation? {
        didSet {
            operationIndex = operation == nil ? nil : activeIndex
            if operation == nil && refreshPending {
                refreshPending = false
                Task { await refresh() }
            }
        }
    }
    var errorMessage: String?
    @ObservationIgnored private var pendingFocus: TerminalFocusRequest?
    @ObservationIgnored private var switchingTabIn: UUID?

    private struct TerminalFocusRequest {
        let paneID: UUID
        weak var window: NSWindow?
        weak var responder: NSResponder?
        private weak var fieldEditorOwner: AnyObject?
        private let hadResponder: Bool
        private let hadFieldEditorOwner: Bool

        @MainActor init(paneID: UUID, window: NSWindow) {
            self.paneID = paneID
            self.window = window
            let responder = window.firstResponder
            let owner = Self.fieldEditorOwner(of: responder)
            self.responder = responder
            fieldEditorOwner = owner
            hadResponder = responder != nil
            hadFieldEditorOwner = owner != nil
        }

        @MainActor private static func fieldEditorOwner(of responder: NSResponder?) -> AnyObject? {
            guard let editor = responder as? NSTextView, editor.isFieldEditor else { return nil }
            return editor.delegate
        }

        @MainActor func permitsFocus(in window: NSWindow?) -> Bool {
            guard let window, window === self.window, window.isKeyWindow, window.attachedSheet == nil else {
                return false
            }
            return (!hadResponder || responder != nil) && window.firstResponder === responder
                && (!hadFieldEditorOwner || fieldEditorOwner != nil)
                && Self.fieldEditorOwner(of: window.firstResponder) === fieldEditorOwner
        }
    }

    let manager: SessionManager
    private var refreshRequest: SessionDiscoveryRequest?
    @ObservationIgnored private var refreshPending = false
    @ObservationIgnored private let opened = Date()
    @ObservationIgnored private var observedSince: [UUID: Date] = [:]
    @ObservationIgnored private var activityRequest: UUID?

    // Shared launch, workflow, review and session actions follow the focused pane.
    var activePane: TerminalPane { panes[activeIndex] }
    var selectedID: UUID? { activePane.sessionID }
    var selected: WorkspaceSession? { session(in: activePane) }
    var connectionID: UUID { activePane.id }
    var phase: Phase { activePane.phase }
    var size: TerminalSize? { activePane.size }
    var display: TerminalDisplay? { activePane.display }
    var needsReload: Bool { activePane.needsReload }

    func session(in pane: TerminalPane) -> WorkspaceSession? {
        sessions.first { $0.id == pane.sessionID }
    }

    func pane(for connectionID: UUID) -> TerminalPane? {
        panes.first { $0.id == connectionID }
    }

    func pane(showing session: WorkspaceSession) -> TerminalPane? {
        panes.first { $0.sessionID == session.id }
    }

    func operation(in pane: TerminalPane) -> Operation? {
        guard let index = operationIndex, panes.indices.contains(index), panes[index] === pane else { return nil }
        return operation
    }

    var workflowStep: WorkflowStep? {
        if let selected { return selected.workflowStep }
        return nextWorkflowStep
    }

    func contextualTask(_ source: WorkspaceTask) -> WorkspaceTask {
        source.scoped(to: repositoryTask)
    }

    func belongsToRepository(_ session: WorkspaceSession) -> Bool {
        session.task.repositoryID == repositoryTask?.id
    }

    var workspace: ManagedWorktree? {
        if let selected { return catalog.workspace(for: selected) }
        guard repository != nil else { return nil }
        return catalog.workspace(for: task, in: repository)
    }

    var launchMode: LaunchMode {
        get { chosenMode ?? (workspace == nil ? .current : .worktree) }
        set {
            if launchMode != newValue {
                if newValue == .current || newValue == .switchBranch || launchWorkspace != nil {
                    launchBase = nil
                    latestFromOrigin = false
                } else if launchMode == .switchBranch {
                    launchBase = selectedBase
                }
                gitNotice = nil
            }
            chosenMode = newValue
        }
    }

    var selectedBase: LocalBranch? {
        if let launchBase { return launchBase }
        if launchMode == .switchBranch { return checkout?.main == checkout?.current ? nil : checkout?.main }
        return checkout?.current
    }

    func useLatestMain() {
        guard let checkout, checkout.originID != nil, let main = checkout.main else { return }
        if launchMode != .worktree || launchWorkspace != nil { launchMode = .branch }
        launchBase = main
        latestFromOrigin = true
    }

    var launchWorkspace: ManagedWorktree? { launchMode == .worktree ? workspace : nil }
    var reviewContext: ReviewContext {
        ReviewContext(
            task: task, repository: repository, managed: selectedID == nil ? launchWorkspace : workspace,
            session: selected)
    }
    var directory: URL? { launchWorkspace?.url ?? repository?.url }
    var refreshing: Bool { refreshRequest != nil }
    var canLaunch: Bool {
        operation == nil && phase != .connecting && !refreshing && size != nil && !needsReload && Assets.tmux != nil
    }
    var canStart: Bool {
        canLaunch && selectedID == nil && catalogLoaded && repository != nil
            && task.repositoryID == repositoryTask?.id
            && (checkoutError == nil || launchMode == .current || launchWorkspace != nil)
    }

    init(manager: SessionManager = SessionManager()) {
        self.manager = manager
        if Assets.tmux == nil {
            errorMessage = LaunchError.resources.localizedDescription
        }
    }

    func reloadWorkspaces() async {
        let request = UUID()
        catalogRequest = request
        do {
            let saved = try await manager.catalog()
            if request == catalogRequest {
                applyCatalog(saved)
                await refreshCheckout()
            }
        } catch {
            guard request == catalogRequest else { return }
            catalogLoaded = false
            catalogError = error.localizedDescription
        }
    }

    func applyCatalog(_ saved: WorkspaceCatalog) {
        catalogRequest = nil
        catalog = saved
        refreshSessionBranches()
        catalogLoaded = true
        catalogError = nil
        // A catalog reload must never move a live session or replace a more recent selection.
        if !restoredRepository {
            restoredRepository = true
            if let selected {
                activate(saved.repository(for: selected.task))
            } else if let active = saved.activeRepository {
                activate(active)
                task = task.isJira ? contextualTask(task) : repositoryTask ?? .explore
            }
        }
    }

    private func activate(_ repository: LocalRepository?) {
        guard repository != self.repository else { return }
        self.repository = repository
        repositoryTask = repository.map(WorkspaceTask.init(repository:))
        resetLaunch()
        checkoutRequest = nil
        checkout = nil
        checkoutError = nil
    }

    func selectRepository(at url: URL?, expecting saved: LocalRepository? = nil) async {
        guard operation == nil else { return }
        operation = .choosing
        errorMessage = nil
        do {
            let saved = try await manager.selectRepository(at: url, expecting: saved)
            let changed = saved.activeRepository != repository
            applyCatalog(saved)
            guard operationIndex == activeIndex else {
                operation = nil
                return
            }
            activate(saved.activeRepository)
            operation = nil
            if changed { select(task.isJira ? contextualTask(task) : repositoryTask ?? .explore) }
            await refreshCheckout()
        } catch {
            operation = nil
            errorMessage = error.localizedDescription
        }
    }

    // Resume is attach-only. Resolve the saved identity without running Git or requiring the checkout to exist.
    private func restoreContext(for task: WorkspaceTask) {
        guard task.repositoryID != repositoryTask?.id else { return }
        activate(catalog.repository(for: task))
        if repository != nil { Task { await refreshCheckout() } }
    }

    func refreshCheckout() async {
        guard let repository else { return }
        gitNotice = nil
        let request = UUID()
        checkoutRequest = request
        do {
            let result = try await Task.detached { [manager] in try manager.snapshot(repository) }.value
            guard checkoutRequest == request else { return }
            checkout = result
            checkoutError = nil
            if let old = launchBase,
                let refreshed = result.choices.first(where: {
                    $0.name == old.name && $0.remote == old.remote
                })
            {
                launchBase = refreshed
            }
        } catch {
            guard checkoutRequest == request else { return }
            checkout = nil
            checkoutError = error.localizedDescription
        }
    }

    private func resetLaunch() {
        chosenMode = nil
        nextWorkflowStep = nil
        launchName = nil
        launchBase = nil
        latestFromOrigin = false
        gitNotice = nil
    }

    func fetchOrigin(_ snapshot: RepositorySnapshot) async {
        guard let origin = snapshot.originID, repository == snapshot.repository, checkout?.originID == origin else {
            return
        }
        await gitOperation(.fetching) {
            try await manager.fetchOrigin(in: snapshot.repository, expecting: origin)
            return "Fetched origin"
        }
    }

    func switchNow(_ change: BranchChange) async {
        guard change.repository == repository, change.newName == nil,
            (launchMode == .current && change.base == checkout?.current && change.fetchOrigin != nil)
                || (launchMode == .switchBranch && (try? plan()) == .branch(change))
        else { return }
        await gitOperation(change.fetchOrigin == nil ? .switching : .updating) {
            try await manager.switchBranch(change)
            if operationIndex == activeIndex { launchMode = .current }
            return change.current == change.base
                ? "Up to date with origin/\(change.branch)"
                : "Switched to \(change.branch)"
        }
    }

    private func gitOperation(_ action: Operation, perform: () async throws -> String) async {
        guard operation == nil, selectedID == nil, catalogLoaded else { return }
        operation = action
        gitNotice = nil
        errorMessage = nil
        let notice: String?
        do {
            notice = try await perform()
        } catch {
            errorMessage = error.localizedDescription
            notice = nil
        }
        await refreshCheckout()
        refreshSessionBranches()
        if operationIndex == activeIndex { gitNotice = notice }
        operation = nil
    }

    func plan(suggestedName: String? = nil) throws -> LaunchPlan {
        guard let repository, task.repositoryID == repositoryTask?.id else {
            throw WorkspaceError("Choose a repository before starting a session.")
        }
        if let tree = launchWorkspace { return .saved(tree) }
        if launchMode == .current { return .checkout(repository) }
        guard let checkout, checkout.repository == repository else { throw WorkspaceError.changed }
        guard let base = selectedBase else { throw WorkspaceError("Choose a branch.") }
        let name = GitName.slug(launchName ?? suggestedName ?? task.suggestedName())
        if launchMode != .worktree {
            return .branch(
                try checkout.change(
                    to: base, latest: latestFromOrigin, newName: launchMode == .branch ? name : nil))
        }
        var preview = try checkout.preview(task: task, name: name)
        preview.fetchOrigin = try checkout.fetchOrigin(for: base, latest: latestFromOrigin)
        return .worktree(preview, base: base)
    }

    private func invalidateRefresh() {
        refreshRequest?.cancel()
        refreshRequest = nil
    }

    func refresh() async {
        // A client can exit while another pane is starting or changing Git state.
        guard operation == nil else {
            refreshPending = true
            return
        }
        invalidateRefresh()
        let request = SessionDiscoveryRequest()
        refreshRequest = request
        defer { if request === refreshRequest { invalidateRefresh() } }
        do {
            let (live, unknown) = try await manager.discoverWithGaps(previous: sessions, request: request)
            guard request === refreshRequest else { return }
            for (index, pane) in panes.enumerated() {
                if let session = session(in: pane), !live.contains(where: session.matches) {
                    replacePane(at: index, with: TerminalPane())
                }
            }
            for old in sessions where !live.contains(where: { old.matches($0) && old.observation == $0.observation }) {
                let mayReturn = unknown.contains(old.id) || live.contains(where: old.matches)
                forgetActivity(old, mayReturn: mayReturn)
                // A timed-out server can reappear. Don't treat its old report as new.
                if mayReturn, old.observation == .hooks || old.observation == .terminal {
                    observedSince[old.id] = Date()
                }
            }
            let liveIDs = Set(live.map(\.id))
            focusedAt = focusedAt.filter { liveIDs.contains($0.key) || unknown.contains($0.key) }
            let retained = specialistGaps.keys.filter { unknown.contains($0) }
                .sorted { specialistGaps[$0, default: .distantPast] > specialistGaps[$1, default: .distantPast] }
                .prefix(24)
            let keep = liveIDs.union(retained)
            for id in Array(specialistGaps.keys) where !keep.contains(id) {
                discardSpecialists(for: id)
            }
            undiscoveredSessionIDs = unknown
            sessions = live
            refreshSessionBranches()
        } catch is CancellationError {
            return
        } catch {
            if request === refreshRequest {
                errorMessage = error.localizedDescription
                for session in sessions { lostActivity(session) }
            }
        }
    }

    private func refreshSessionBranches() {
        branchRead?.cancel()
        guard !sessions.isEmpty else {
            sessionBranches = [:]
            inventories = [:]
            acceptedInventoryRequests = [:]
            inventoryDate = nil
            branchRead = nil
            return
        }
        inventoryDate = .now
        inventoryRequest += 1
        let request = inventoryRequest
        branchRead = Task(priority: .utility) { [weak self, manager, sessions, catalog] in
            let result = await manager.sessionBranches(sessions, in: catalog)
            guard !Task.isCancelled, let self,
                self.sessions.map(\.id) == sessions.map(\.id)
            else { return }
            sessionBranches = result.labels
            for session in sessions {
                acceptInventory(result.locations[session.id], for: session.id, request: request)
            }
            branchRead = nil
        }
    }

    private func acceptInventory(_ inventory: SessionCheckoutInventory?, for sessionID: UUID, request: Int) {
        guard request > acceptedInventoryRequests[sessionID, default: 0] else { return }
        acceptedInventoryRequests[sessionID] = request
        inventories[sessionID] = inventory
    }

    var retainedSessionIDs: Set<UUID> {
        undiscoveredSessionIDs.union(sessions.map(\.id))
    }

    var observedSessions: [UUID] {
        sessions.map(\.id)
    }

    func activeTab(in session: WorkspaceSession) -> TerminalTab? {
        tabs[session.id]?.first(where: \.active)
    }

    func reading(_ tab: TerminalTab) -> AgentReading {
        guard let agent = tab.agent else { return AgentReading(.off) }
        return activity[agent.id] ?? AgentReading(.listening)
    }

    // A background tab asking a question takes precedence over a busy or completed one.
    func reportingTab(in session: WorkspaceSession) -> TerminalTab? {
        let agents = (tabs[session.id] ?? []).filter { $0.agent != nil }
        for state in [AgentReading.Indicator.attention, .working, .done] {
            if let tab = agents.first(where: { reading($0).indicator == state }) { return tab }
        }
        return agents.first(where: \.active) ?? agents.first
    }

    func reading(_ session: WorkspaceSession) -> AgentReading {
        switch session.observation {
        case .off: AgentReading(.off)
        case .unsupported: AgentReading(.unsupported)
        case .unavailable: AgentReading(.unavailable)
        case .hooks: activity[session.id] ?? AgentReading(.listening)
        case .terminal: reportingTab(in: session).map(reading) ?? activity[session.id] ?? AgentReading(.off)
        }
    }

    // The sidebar summarizes the session. The terminal bar belongs only to
    // the visible tab, even when a different tab needs attention.
    func paneActivity(_ session: WorkspaceSession) -> (reading: AgentReading, tab: TerminalTab?) {
        guard session.observation == .terminal else { return (reading(session), nil) }
        guard let tab = activeTab(in: session) else { return (AgentReading(.off), nil) }
        return (reading(tab), tab)
    }

    private func updateActivity(_ id: UUID, state: AgentActivity?, sinceSession: Date? = nil) {
        let now = Date()
        guard let state else {
            observedSince[id] = now
            activity[id] = AgentReading(.unavailable)
            return
        }
        let since = max(observedSince[id] ?? opened, sinceSession ?? opened)
        let reading = state.reading(since: since, now: now)
        if reading.state == .future, let date = state.observed {
            // A future-dated signal must not become fresh when the clock catches up.
            let after = Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.nextUp)
            observedSince[id] = max(since, now, after)
        } else if let date = state.observed, date > since {
            observedSince[id] = date
        }
        if activity[id] != reading { activity[id] = reading }
    }

    private func specialistInvocation(in session: WorkspaceSession) -> UUID? {
        switch session.observation {
        case .hooks: return session.id
        case .terminal:
            guard let agent = activeTab(in: session)?.agent, agent.observation == .hooks else { return nil }
            return agent.id
        default: return nil
        }
    }

    func specialistActivity(in session: WorkspaceSession) -> SpecialistObservation? {
        specialistInvocation(in: session).flatMap { specialists[$0] }
    }

    func specialistScope(in session: WorkspaceSession) -> SpecialistTabScope {
        SpecialistTabScope(session: session.id, window: activeTab(in: session)?.id)
    }

    private func recordSpecialists(_ observation: SpecialistObservation?, in scope: SpecialistTabScope, at now: Date) {
        var history = specialistHistory[scope] ?? SpecialistTabHistory()
        history.observe(observation, at: now)
        if (!history.workers.isEmpty || history.limited), history != specialistHistory[scope] {
            specialistHistory[scope] = history
        }
    }

    private func updateSpecialists(
        _ id: UUID, snapshot: SpecialistSnapshot, scope: SpecialistTabScope, at now: Date
    ) {
        let since = specialistGaps[scope.session] ?? opened
        var observation = specialists[id] ?? SpecialistObservation(since: since)
        switch snapshot {
        case .available(let value): observation.update(value, sinceSession: since, now: now)
        case .unavailable: observation.lose(at: now)
        }
        if observation != specialists[id] { specialists[id] = observation }
        recordSpecialists(observation, in: scope, at: now)
    }

    private func forgetActivity(_ session: WorkspaceSession, mayReturn: Bool = false) {
        sessionActivity[session.id] = nil
        inventories[session.id] = nil
        acceptedInventoryRequests[session.id] = nil
        locationHistory[session.id] = nil
        activitySampleDates[session.id] = nil
        if mayReturn {
            loseSpecialists(session)
        } else {
            discardSpecialists(for: session.id)
        }
        for id in [session.id] + (tabs[session.id] ?? []).compactMap({ $0.agent?.id }) {
            activity[id] = nil
            observedSince[id] = nil
        }
        if activeTab(in: session) != nil { pane(showing: session)?.display?.discardLeftGesture() }
        tabs[session.id] = nil
    }

    private func discardSpecialists(for session: UUID) {
        specialists[session] = nil
        for id in (specialistTabs.removeValue(forKey: session) ?? [:]).values { specialists[id] = nil }
        specialistGaps[session] = nil
        specialistHistory = specialistHistory.filter { $0.key.session != session }
    }

    private func loseSpecialists(_ session: WorkspaceSession) {
        let now = Date()
        specialistGaps[session.id] = now
        specialists[session.id]?.lose(at: now)
        for id in (specialistTabs[session.id] ?? [:]).values { specialists[id]?.lose(at: now) }
        for scope in Array(specialistHistory.keys) where scope.session == session.id {
            recordSpecialists(nil, in: scope, at: now)
        }
    }

    private func lostActivity(_ session: WorkspaceSession) {
        loseSpecialists(session)
        if let previous = sessionActivity[session.id] {
            sessionActivity[session.id] = SessionActivity(
                launch: previous.launch, last: previous.last, lastReport: previous.lastReport)
        }
        for agent in (tabs[session.id] ?? []).compactMap(\.agent) {
            updateActivity(agent.id, state: nil)
        }
        if session.observation == .hooks || session.observation == .terminal {
            updateActivity(session.id, state: nil)
        }
    }

    private func apply(_ snapshot: TerminalSnapshot, to session: WorkspaceSession) {
        let now = Date()
        let agents = snapshot.tabs.compactMap(\.agent)
        let windowIDs = Set(snapshot.tabs.map(\.id))
        for scope in Array(specialistHistory.keys) where scope.session == session.id {
            if let window = scope.window, !windowIDs.contains(window) { specialistHistory[scope] = nil }
        }
        let previous = tabs[session.id] ?? []
        for old in previous.compactMap(\.agent) where !agents.contains(old) {
            activity[old.id] = nil
            observedSince[old.id] = nil
        }
        var tracked = specialistTabs[session.id] ?? [:]
        for (tabID, id) in tracked {
            let tab = snapshot.tabs.first { $0.id == tabID }
            if tab == nil || (tab?.agent.map { $0.id != id } ?? false) {
                specialists[id] = nil
                tracked[tabID] = nil
            } else if tab?.agent == nil, previous.contains(where: { $0.agent?.id == id }) {
                specialists[id]?.lose(at: now)
            }
        }
        for tab in snapshot.tabs {
            if let agent = tab.agent, agent.observation == .hooks { tracked[tab.id] = agent.id }
        }
        specialistTabs[session.id] = tracked
        if previous != snapshot.tabs {
            if previous.first(where: \.active)?.id != snapshot.tabs.first(where: \.active)?.id {
                pane(showing: session)?.display?.discardLeftGesture()
            }
            tabs[session.id] = snapshot.tabs
            if var summary = sessionActivity[session.id] {
                let details = summary.tabs
                summary.tabs = snapshot.tabs.map { tab in
                    let unchanged = previous.contains {
                        $0.id == tab.id && $0.processTarget == tab.processTarget && $0.agent == tab.agent
                    }
                    let detail = unchanged ? details.first { $0.id == tab.id } : nil
                    return SessionActivity.Tab(
                        id: tab.id, title: tab.title, active: tab.active, specialists: detail?.specialists ?? [],
                        apps: detail?.apps ?? [], locations: detail?.locations ?? [],
                        complete: detail?.complete ?? false)
                }
                summary.live = summary.tabs.flatMap(\.locations).reduce(into: []) {
                    if !$0.contains($1) { $0.append($1) }
                }
                if let history = locationHistory[session.id] {
                    summary.last = history.lastUsed(in: inventories[session.id], excluding: summary.live)
                    summary.lastReport = history.report(for: summary.last)
                }
                sessionActivity[session.id] = summary
            }
        }
        if activity[session.id] != nil { activity[session.id] = nil }
        for tab in snapshot.tabs {
            let scope = SpecialistTabScope(session: session.id, window: tab.id)
            guard let agent = tab.agent else {
                recordSpecialists(nil, in: scope, at: now)
                continue
            }
            switch agent.observation {
            case .hooks:
                updateActivity(agent.id, state: snapshot.signals[agent.id], sinceSession: observedSince[session.id])
                updateSpecialists(
                    agent.id, snapshot: snapshot.specialists[agent.id] ?? .unavailable, scope: scope, at: now)
            case .unsupported:
                activity[agent.id] = AgentReading(.unsupported)
                recordSpecialists(nil, in: scope, at: now)
            default:
                activity[agent.id] = AgentReading(.unavailable)
                recordSpecialists(nil, in: scope, at: now)
            }
        }
    }

    private struct ActivitySources {
        let tabs: [TerminalTab]
        let locations: [UUID: [HookLocation]]
        var terminal: TerminalSnapshot?
        var agent: AgentActivitySnapshot?
    }

    private func activitySources(for session: WorkspaceSession) async throws -> ActivitySources? {
        if session.program == .shell {
            guard let snapshot = try await manager.terminalSnapshot(session) else { return nil }
            return ActivitySources(tabs: snapshot.tabs, locations: snapshot.locations, terminal: snapshot)
        }
        guard let panes = try await manager.sessionTabs(session) else { return nil }
        let state = session.observation == .hooks && !Task.isCancelled ? try? await manager.activity(session) : nil
        return ActivitySources(tabs: panes, locations: state.map { [session.id: $0.locations] } ?? [:], agent: state)
    }

    private func scanActivity(_ tabs: [TerminalTab]) async -> [UInt32: TerminalProcessActivity] {
        let worker = Task.detached(priority: .utility) {
            var scans: [UInt32: TerminalProcessActivity] = [:]
            let deadline = ContinuousClock.now + .milliseconds(400)
            for tab in tabs where !Task.isCancelled && .now < deadline {
                if let target = tab.processTarget { scans[tab.id] = TerminalProcessScanner.scan(target) }
            }
            return scans
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private func updateSessionActivity(
        _ session: WorkspaceSession, sources: ActivitySources,
        scans: [UInt32: TerminalProcessActivity], sampled: Date
    ) {
        guard sampled >= (activitySampleDates[session.id] ?? .distantPast) else { return }
        let inventory = inventories[session.id]
        let now = Date()
        let since = specialistGaps[session.id] ?? opened
        var history = locationHistory[session.id] ?? SessionLocationHistory()
        for (invocation, reports) in sources.locations {
            let title = sources.tabs.first { $0.agent?.id == invocation }?.title
            for report in reports where report.date >= since && report.date <= now {
                _ = history.report(report.prefixes, at: report.date, tabTitle: title, in: inventory)
            }
        }
        var summary = SessionActivity(launch: inventory?.launch)
        for tab in sources.tabs {
            let program = tab.agent?.program ?? session.program
            let invocation = session.program == .shell ? tab.agent?.id : session.id
            var detail = SessionActivity.Tab(
                id: tab.id, title: session.program == .shell ? tab.title : program.title,
                active: tab.active, complete: scans[tab.id]?.complete ?? false)
            if let invocation, let reading = specialists[invocation]?.reading(at: now) {
                detail.specialists = reading.rows.compactMap { row in
                    let status = row.status(at: now)
                    guard status.live else { return nil }
                    return SessionActivity.Specialist(
                        id: row.id, role: row.role, status: status, number: row.number)
                }
            }
            if let scan = scans[tab.id], let target = tab.processTarget {
                detail.apps = scan.apps(target: target, roots: inventory?.checkouts.map(\.prefixes) ?? [])
                for process in scan.processes {
                    guard let prefixes = process.location,
                        let location = history.report(prefixes, at: sampled, tabTitle: tab.title, in: inventory)
                    else { continue }
                    if !detail.locations.contains(location) { detail.locations.append(location) }
                    if !summary.live.contains(location) { summary.live.append(location) }
                }
            }
            summary.tabs.append(detail)
        }
        summary.last = history.lastUsed(in: inventory, excluding: summary.live)
        summary.lastReport = history.report(for: summary.last)
        locationHistory[session.id] = history
        activitySampleDates[session.id] = sampled
        if summary != sessionActivity[session.id] { sessionActivity[session.id] = summary }
    }

    func reviewChoices(for context: ReviewContext) -> SessionReviewChoices {
        guard let id = context.sessionID else { return SessionReviewChoices(context: context, inventory: nil) }
        let live = sessionActivity[id]?.live ?? []
        let inventory = inventories[id]
        return SessionReviewChoices(
            context: context, inventory: inventory,
            live: live, last: locationHistory[id]?.lastUsed(in: inventory, excluding: live))
    }

    func initialReviewCheckout(for context: ReviewContext, isCurrent: () -> Bool) async -> SessionCheckoutLocation? {
        guard let session = selected, context.sessionID == session.id, context.checkout != nil,
            reviewContext == context, isCurrent(), !Task.isCancelled
        else { return nil }
        func current() -> Bool {
            !Task.isCancelled && isCurrent() && reviewContext == context
                && selected.map({ $0.observation == session.observation && session.matches($0) }) == true
        }
        inventoryRequest += 1
        let request = inventoryRequest
        let refreshed = await manager.sessionBranches([session], in: catalog)
        guard current() else { return nil }
        acceptInventory(refreshed.locations[session.id], for: session.id, request: request)
        let started = Date()
        let sources = try? await activitySources(for: session)
        guard current() else { return nil }
        let sampled = Date()
        let scans = await scanActivity(sources?.tabs ?? [])
        guard current() else { return nil }

        let inventory = inventories[session.id]
        if let sources, (specialistGaps[session.id] ?? opened) <= started,
            let checkout = context.checkout, let inventory,
            inventory.launch.matchesCheckout(checkout)
        {
            updateSessionActivity(session, sources: sources, scans: scans, sampled: sampled)
        }
        return reviewChoices(for: context).suggestion
    }

    func refreshActivity() async {
        let request = UUID()
        activityRequest = request
        if branchRead == nil, inventoryDate.map({ $0.duration(to: .now) >= .seconds(4) }) ?? true {
            refreshSessionBranches()
        }
        var missingSession = false
        for session in sessions {
            func current() -> Bool {
                !Task.isCancelled && request == activityRequest
                    && sessions.contains(where: { $0.observation == session.observation && session.matches($0) })
            }
            do {
                guard let sources = try await activitySources(for: session) else {
                    guard current() else { return }
                    lostActivity(session)
                    missingSession = true
                    continue
                }
                guard current() else { return }
                if let snapshot = sources.terminal {
                    apply(snapshot, to: session)
                } else if session.observation == .hooks {
                    updateActivity(session.id, state: sources.agent?.root)
                    updateSpecialists(
                        session.id, snapshot: sources.agent?.specialistSnapshot ?? .unavailable,
                        scope: specialistScope(in: session), at: Date())
                }
                let sampled = Date()
                let scans = await scanActivity(sources.tabs)
                guard current() else { return }
                updateSessionActivity(session, sources: sources, scans: scans, sampled: sampled)
            } catch {
                guard current() else { return }
                lostActivity(session)
            }
        }
        if missingSession && !refreshing { await refresh() }
    }

    func allowsInteractiveInput(in connectionID: UUID) -> Bool {
        switchingTabIn != connectionID
    }

    func changeTab(_ action: TabAction, in session: WorkspaceSession) async {
        guard operation == nil, session.program == .shell, let pane = pane(showing: session),
            pane.phase == .attached, sessions.contains(where: session.matches)
        else { return }
        let transfersFocus: Bool
        let changesActiveTab: Bool
        switch action {
        case .create:
            transfersFocus = true
            changesActiveTab = true
        case .select(let id):
            guard tabs[session.id]?.contains(where: { $0.id == id }) == true else { return }
            transfersFocus = true
            changesActiveTab = true
        case .close(let id):
            guard let tabs = tabs[session.id], tabs.count > 1, let tab = tabs.first(where: { $0.id == id })
            else { return }
            transfersFocus = false
            changesActiveTab = tab.active
        }
        let display = pane.display
        if changesActiveTab {
            // A release queued on the PTY can reach tmux after it switches tabs.
            display?.discardLeftGesture()
            switchingTabIn = pane.id
        }
        let focusRequest: TerminalFocusRequest?
        if transfersFocus {
            focus(pane, keyboard: false)
            if let window = display?.window, window.attachedSheet == nil {
                focusRequest = TerminalFocusRequest(paneID: pane.id, window: window)
            } else {
                focusRequest = nil
            }
        } else {
            focusRequest = nil
        }
        operation = .tab
        invalidateRefresh()
        activityRequest = nil
        errorMessage = nil
        defer {
            switchingTabIn = nil
            operation = nil
        }
        do {
            let snapshot = try await manager.changeTab(action, in: session)
            guard self.pane(for: pane.id) === pane, pane.phase == .attached, pane.sessionID == session.id,
                sessions.contains(where: session.matches)
            else { return }
            activityRequest = nil
            apply(snapshot, to: session)
            switchingTabIn = nil
            if pane === activePane, pane.display === display,
                focusRequest?.permitsFocus(in: display?.window) == true
            {
                display?.focusTerminal()
            }
        } catch {
            errorMessage = error.localizedDescription
            refreshPending = true
        }
    }

    func toggleSplit() {
        guard operation == nil else { return }
        if isSplit {
            isSplit = false
        } else {
            let initialCount = min(4, max(2, sessions.count))
            setPaneCount(panes.count == 1 ? initialCount : panes.count)
        }
    }

    func setPaneCount(_ count: Int) {
        guard operation == nil, (2...4).contains(count) else { return }
        let firstSplit = panes.count == 1
        isSplit = true
        // Prefer to drop empty slots, and always keep the focused client.
        while panes.count > count {
            let candidates = panes.indices.filter { $0 != activeIndex }
            guard let index = candidates.last(where: { panes[$0].sessionID == nil }) ?? candidates.last else { return }
            closePane(panes[index])
        }
        while panes.count < count { panes.append(TerminalPane()) }
        let available = sessions.filter { pane(showing: $0) == nil }
        let empty = panes.indices.filter { panes[$0].sessionID == nil && (firstSplit || $0 != activeIndex) }
        for (index, session) in zip(empty, available) {
            show(session, at: index)
        }
    }

    func closePane(_ pane: TerminalPane) {
        guard operation == nil, isSplit, let index = panes.firstIndex(where: { $0 === pane }) else { return }
        let closingActive = index == activeIndex
        disconnect(pane)
        if index < activeIndex || activeIndex == panes.count - 1 { activeIndex -= 1 }
        panes.remove(at: index)
        if panes.count == 1 { isSplit = false }
        if closingActive {
            if let selected { follow(selected) }
            focus(activePane)
        }
    }

    func focus(_ pane: TerminalPane, keyboard: Bool = true) {
        guard operation == nil || pane.phase == .attached, let index = panes.firstIndex(where: { $0 === pane })
        else { return }
        if index != activeIndex {
            activatePane(at: index)
            if let selected { follow(selected) }
        }
        if keyboard && phase == .attached { display?.focusTerminal() }
    }

    func requestKeyboardFocus(in window: NSWindow?) {
        guard let window, window.attachedSheet == nil, activePane.sessionID != nil else { return }
        if phase == .attached, let display, !display.isHidden, display.window === window {
            display.focusTerminal()
        } else {
            // Resign the preceding editor once. A later responder change cancels
            // the pending handoff even when AppKit reuses the same field editor.
            if window.firstResponder is NSText, !window.makeFirstResponder(nil) { return }
            pendingFocus = TerminalFocusRequest(paneID: connectionID, window: window)
        }
    }

    func focusWhenReady(_ display: TerminalDisplay, in pane: TerminalPane) {
        guard pane === activePane, pane.display === display, pane.phase == .attached,
            !display.isHidden, display.window != nil
        else { return }
        if let request = pendingFocus, request.paneID == pane.id {
            pendingFocus = nil
            if request.permitsFocus(in: display.window) { display.focusTerminal() }
        } else {
            display.focusTerminal(automatically: true)
        }
    }

    private func activatePane(at index: Int) {
        if index != activeIndex { paneFocusGeneration = UUID() }
        pendingFocus = nil
        activeIndex = index
        // An empty or still-loading pane has no responder of its own yet.
        for pane in panes where pane !== activePane { pane.display?.releaseKeyboard() }
    }

    private func follow(_ session: WorkspaceSession) {
        focusedAt[session.id] = Date().timeIntervalSince1970
        restoreContext(for: session.task)
        task = session.task
        resetLaunch()
        errorMessage = nil
    }

    private var openPane: TerminalPane {
        if isSplit && selectedID != nil, let empty = panes.first(where: { $0.sessionID == nil }) { return empty }
        return activePane
    }

    func newSession(in pane: TerminalPane? = nil) {
        guard operation == nil else { return }
        let source = pane.flatMap { session(in: $0) }.flatMap { catalog.repository(for: $0.task) }
        select(source.map(WorkspaceTask.init(repository:)) ?? repositoryTask ?? .explore, in: pane)
        launchMode = .current
    }

    func startRepository(in pane: TerminalPane? = nil) async {
        guard operation == nil, !refreshing, catalogLoaded else { return }
        let initialSize = (pane ?? openPane).size ?? size ?? TerminalSize(columns: 100, rows: 30)
        newSession(in: pane)
        if let initialSize, size == nil { activePane.resize(to: initialSize) }
        await start(launchRequest())
    }

    @discardableResult
    func quickOpen(_ repository: LocalRepository, in window: NSWindow? = nil) async -> Bool {
        guard operation == nil, catalogLoaded else { return false }
        let startingPane = connectionID
        let startingFocus = paneFocusGeneration
        let requester = window.map { TerminalFocusRequest(paneID: startingPane, window: $0) }
        let initialSize = openPane.size ?? size ?? TerminalSize(columns: 100, rows: 30)
        guard let initialSize else { return false }
        let attached = Set(panes.filter { $0.phase == .attached }.compactMap(\.sessionID))
        if refreshing { refreshPending = true }
        operation = .choosing
        invalidateRefresh()
        catalogRequest = nil
        errorMessage = nil

        do {
            let (session, matching, saved) = try await manager.quickOpen(
                repository, previous: sessions, attached: attached, focusedAt: focusedAt, size: initialSize,
                observe: observeAgentCommands)
            let task = WorkspaceTask(repository: repository)
            let old = sessions.filter {
                $0.task == task && $0.directory.path == repository.path && $0.worktreeID == nil
                    && !matching.contains(where: $0.matches)
            }
            for retired in old where pane(showing: retired) == nil { remove(retired) }
            for discovered in matching {
                if let index = sessions.firstIndex(where: { $0.id == discovered.id }) {
                    var live = discovered
                    if discovered.matches(sessions[index]) { live.clients = sessions[index].clients }
                    sessions[index] = live
                } else {
                    sessions.append(discovered)
                }
            }
            applyCatalog(saved)
            if old.contains(where: { pane(showing: $0) != nil }) { refreshPending = true }
            operation = nil
            guard connectionID == startingPane, paneFocusGeneration == startingFocus,
                requester?.permitsFocus(in: window) ?? true
            else { return false }
            let visible = pane(showing: session).flatMap { isSplit || $0 === activePane ? $0 : nil }
            let refreshCurrent = self.repository == repository
            resume(session, in: visible ?? openPane, keyboard: false)
            if refreshCurrent { Task { await refreshCheckout() } }
            return selectedID == session.id
        } catch {
            if let failure = error as? SessionManager.QuickOpenLaunchFailure { applyCatalog(failure.catalog) }
            operation = nil
            errorMessage = error.localizedDescription
            return false
        }
    }

    func select(_ task: WorkspaceTask, in target: TerminalPane? = nil) {
        let destination = target ?? openPane
        guard operation == nil, let index = panes.firstIndex(where: { $0 === destination }) else { return }
        activatePane(at: index)
        if selectedID != nil { replacePane(at: index, with: TerminalPane()) }
        if task.repositoryID != nil { restoreContext(for: task) }
        self.task = task.repositoryID == nil ? contextualTask(task) : task
        resetLaunch()
        if !needsReload { errorMessage = nil }
    }

    // Sidebar selections focus an existing pane. An explicit destination swaps
    // the two panes if the requested session is already on screen.
    func resume(_ session: WorkspaceSession, in target: TerminalPane? = nil, keyboard: Bool = true) {
        guard operation == nil, sessions.contains(where: session.matches) else { return }
        let existing = pane(showing: session)
        let destination = target ?? existing ?? openPane
        guard let index = panes.firstIndex(where: { $0 === destination }) else { return }
        if let existing, existing !== destination, let source = panes.firstIndex(where: { $0 === existing }) {
            panes.swapAt(index, source)
        }
        activatePane(at: index)
        show(session, at: index)
        if keyboard && phase == .attached { display?.focusTerminal() }
    }

    private func show(_ session: WorkspaceSession, at index: Int) {
        if panes[index].sessionID != session.id || panes[index].phase == .idle {
            replacePane(at: index, with: TerminalPane(sessionID: session.id, connecting: true))
        }
        if activeIndex == index { follow(session) }
    }

    private func replacePane(at index: Int, with replacement: TerminalPane) {
        disconnect(panes[index])
        panes[index] = replacement
    }

    private func disconnect(_ pane: TerminalPane) {
        if pane.phase == .attached { updateClients(for: pane, by: -1) }
        pane.detach()
    }

    private func updateClients(for pane: TerminalPane, by delta: Int) {
        guard let index = sessions.firstIndex(where: { $0.id == pane.sessionID }) else { return }
        sessions[index].clients = max(0, sessions[index].clients + delta)
    }

    func markWorkflowStep(_ step: WorkflowStep?, task: WorkspaceTask, sessionID: UUID?) async {
        guard self.task == task, selectedID == sessionID, operation == nil else { return }
        guard let session = selected else {
            nextWorkflowStep = step
            return
        }
        operation = .marking
        invalidateRefresh()
        defer { operation = nil }
        do {
            try await manager.markWorkflowStep(step, in: session)
            if let index = sessions.firstIndex(where: session.matches) { sessions[index].workflowStep = step }
        } catch {
            errorMessage = "Could not update the workflow stage. \(error.localizedDescription)"
        }
    }

    func rename(_ session: WorkspaceSession, to name: String) async {
        guard operation == nil, sessions.contains(where: session.matches) else { return }
        operation = .marking
        invalidateRefresh()
        defer { operation = nil }
        do {
            let saved = try await manager.rename(session, to: name)
            if let index = sessions.firstIndex(where: session.matches) { sessions[index].customName = saved }
        } catch {
            errorMessage = "Could not rename the session. \(error.localizedDescription)"
        }
    }

    func launchRequest(suggestedName: String? = nil, program: Program = .shell) -> LaunchRequest? {
        guard let plan = try? plan(suggestedName: suggestedName) else { return nil }
        return LaunchRequest(
            paneID: connectionID, task: task, program: program, suggestedName: suggestedName,
            plan: plan, workflowStep: nextWorkflowStep)
    }

    func start(_ request: LaunchRequest?, observe: Bool? = nil) async {
        // A queued click belongs to the exact task, checkout and options shown when Start was pressed.
        guard canStart, let request,
            request == launchRequest(suggestedName: request.suggestedName, program: request.program)
        else { return }
        await launch(.start(request), observe: observe ?? (request.program == .shell && observeAgentCommands))
    }

    func restart(_ session: WorkspaceSession, observe: Bool = false) async {
        guard selected?.matches(session) == true else { return }
        await launch(.restart(session), observe: observe)
    }

    private func remove(_ session: WorkspaceSession) {
        undiscoveredSessionIDs.remove(session.id)
        sessions.removeAll { $0.id == session.id }
        focusedAt[session.id] = nil
        forgetActivity(session)
    }

    private enum Launch {
        case start(LaunchRequest)
        case restart(WorkspaceSession)
    }

    private func launch(_ action: Launch, observe: Bool) async {
        guard canLaunch, let size else { return }
        // Layout edits are disabled during the operation, but the user can
        // still respond in a different terminal while a launch is in flight.
        let destination = activeIndex
        let sourceConnection = connectionID
        let launchCheckout = selectedID == nil ? reviewContext.checkout : nil
        lastSessionStart = nil
        invalidateRefresh()
        errorMessage = nil
        do {
            let live: WorkspaceSession
            switch action {
            case .restart(let previous):
                operation = .restarting
                live = try await manager.restart(previous, size: size, observe: observe)
                if previous.task.repositoryID == nil { await reloadWorkspaces() }
                remove(previous)
            case .start(let request):
                operation = request.plan.fetchesOrigin ? .fetchingAndStarting : .starting
                live = try await manager.start(
                    task: request.task, program: request.program, plan: request.plan, size: size, observe: observe,
                    workflowStep: request.workflowStep)
                if case .worktree = request.plan { await reloadWorkspaces() }
                if case .branch = request.plan { await refreshCheckout() }
            }
            sessions.append(live)
            refreshSessionBranches()
            if panes.indices.contains(destination) {
                if case .start = action, panes[destination].id == sourceConnection, let launchCheckout,
                    ReviewContext(
                        task: launchCheckout.task, repository: launchCheckout.repository,
                        managed: launchCheckout.managed, session: live
                    ).checkout == launchCheckout
                {
                    lastSessionStart = SessionStart(id: live.id, checkout: launchCheckout)
                }
                show(live, at: destination)
            }
            operation = nil
        } catch {
            if case .start(let request) = action {
                await reloadWorkspaces()
                if activeIndex == destination, case .branch(let change) = request.plan, change.newName != nil,
                    checkout?.current?.name == change.branch
                {
                    launchMode = .current
                }
            }
            operation = nil
            errorMessage = error.localizedDescription
            await refresh()
        }
    }

    func stop(_ session: WorkspaceSession) async {
        guard operation == nil, selected?.matches(session) == true else { return }
        operation = .stopping
        invalidateRefresh()
        errorMessage = nil
        do {
            try await manager.stop(session)
            if let index = panes.firstIndex(where: { $0.sessionID == session.id }) {
                replacePane(at: index, with: TerminalPane())
            }
            remove(session)
            refreshSessionBranches()
            operation = nil
        } catch {
            operation = nil
            errorMessage = error.localizedDescription
            await refresh()
        }
    }

    func connect(
        _ id: UUID, size: TerminalSize, render: @escaping (Data) async throws -> Void
    ) async {
        guard let pane = pane(for: id), pane.phase == .connecting, let session = session(in: pane) else { return }
        pane.resize(to: size)
        do {
            let process = try await manager.attachment(to: session)
            let directAgent = session.program == .shell ? nil : try? await manager.directReviewAgent(in: session)
            guard pane.phase == .connecting else { return }
            pane.directReviewAgent = directAgent
            try pane.attach(
                process, size: size,
                render: { [weak self] bytes in
                    guard self?.pane(for: id) != nil else { return }
                    try await render(bytes)
                },
                completion: { [weak self] result in self?.clientExited(result, for: id) })
            updateClients(for: pane, by: 1)
        } catch {
            guard pane.phase == .connecting else { return }
            detach(pane, failure: error.localizedDescription)
            await refresh()
        }
    }

    func detach() {
        detach(activePane)
    }

    private func detach(_ pane: TerminalPane, failure: String? = nil, needsReload: Bool = false) {
        guard let index = panes.firstIndex(where: { $0 === pane }) else { return }
        replacePane(
            at: index, with: TerminalPane(sessionID: pane.sessionID, needsReload: needsReload, failure: failure))
    }

    func detachAll() {
        for pane in panes { disconnect(pane) }
        activeIndex = 0
        panes = [TerminalPane()]
        isSplit = false
    }

    func send(_ bytes: Data, for id: UUID) {
        pane(for: id)?.send(bytes)
    }

    func resize(to newSize: TerminalSize, for id: UUID) {
        pane(for: id)?.resize(to: newSize)
    }

    func rendererFailed(for id: UUID) {
        guard let pane = pane(for: id) else { return }
        detach(pane, needsReload: true)
    }

    func reload(_ pane: TerminalPane) {
        guard pane.needsReload, let index = panes.firstIndex(where: { $0 === pane }) else { return }
        replacePane(at: index, with: TerminalPane(sessionID: pane.sessionID, connecting: pane.sessionID != nil))
    }

    func clientExited(_ result: Result<Int32, Error>, for id: UUID) {
        guard let pane = pane(for: id) else { return }
        let failure: String?
        switch result {
        case .success(let status) where status != 0:
            failure = "The tmux client exited with status \(status)."
        case .failure(let error):
            failure = "Terminal disconnected: \(error.localizedDescription)"
        default:
            failure = nil
        }
        detach(pane, failure: failure)
        Task { await refresh() }
    }

    func openInGhostty(
        _ session: WorkspaceSession,
        application: URL? = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.mitchellh.ghostty")
    ) async {
        guard selected?.matches(session) == true, operation == nil else { return }
        guard let application else {
            errorMessage = "Ghostty is not installed. Use Copy Attach Command in another terminal."
            return
        }
        do {
            let command = try await manager.attachment(to: session)
            guard selectedID == session.id, let tmux = command.executableURL, let arguments = command.arguments
            else { return }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            configuration.arguments = ["-e", tmux.path] + arguments
            _ = try await NSWorkspace.shared.openApplication(at: application, configuration: configuration)
        } catch {
            guard selectedID == session.id else { return }
            errorMessage = "\(error.localizedDescription) Use Copy Attach Command in another terminal."
            await refresh()
        }
    }
}
