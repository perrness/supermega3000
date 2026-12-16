import AppKit
import Observation

@MainActor
@Observable
final class TerminalController {
    enum Phase { case idle, connecting, attached }
    enum LaunchMode { case current, switchBranch, branch, worktree }
    struct LaunchRequest: Equatable {
        let task: WorkspaceTask
        let program: Program
        let suggestedName: String?
        let plan: LaunchPlan
        let workflowStep: WorkflowStep?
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
    }

    var program: Program = .shell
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
    private var activity: [UUID: AgentReading] = [:]
    private(set) var selectedID: UUID?
    private(set) var phase = Phase.idle
    private(set) var operation: Operation?
    private(set) var connectionID = UUID()
    private(set) var size: TerminalSize?
    private(set) var needsReload = false
    var errorMessage: String?

    @ObservationIgnored weak var display: TerminalDisplay?
    @ObservationIgnored private var client: PTYClient?
    let manager: SessionManager
    private var refreshID: UUID?
    @ObservationIgnored private let opened = Date()
    @ObservationIgnored private var observedSince: [UUID: Date] = [:]
    @ObservationIgnored private var activityRequest: UUID?

    var selected: WorkspaceSession? { sessions.first { $0.id == selectedID } }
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
        if let selected, let id = selected.worktreeID {
            return catalog.worktrees.first { $0.id == id && $0.matches(selected.task) }
        }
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
    var refreshing: Bool { refreshID != nil }
    var canLaunch: Bool {
        operation == nil && phase != .connecting && !refreshing && size != nil && !needsReload && Assets.tmux != nil
    }
    var canStart: Bool {
        canLaunch && selectedID == nil && catalogLoaded && repository != nil
            && task.repositoryID == repositoryTask?.id && checkoutError == nil
    }

    init(manager: SessionManager = SessionManager()) {
        self.manager = manager
        if Assets.page == nil || Assets.tmux == nil {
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
            if let old = launchBase, let refreshed = result.choices.first(where: {
                $0.name == old.name && $0.remote == old.remote
            }) {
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
            launchMode = .current
            return change.current == change.base ? "Up to date with origin/\(change.branch)"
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
        gitNotice = notice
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
            return .branch(try checkout.change(
                to: base, latest: latestFromOrigin, newName: launchMode == .branch ? name : nil))
        }
        var preview = try checkout.preview(task: task, name: name)
        preview.fetchOrigin = try checkout.fetchOrigin(for: base, latest: latestFromOrigin)
        return .worktree(preview, base: base)
    }

    func refresh() async {
        guard operation == nil else { return }
        let request = UUID()
        refreshID = request
        defer { if request == refreshID { refreshID = nil } }
        do {
            let live = try await manager.discover(previous: sessions)
            guard request == refreshID else { return }
            if let selected, !live.contains(where: selected.matches) {
                if phase != .idle { detach() }
                selectedID = nil
            }
            for old in sessions
            where old.observation == .hooks
                && !live.contains(where: { old.matches($0) && $0.observation == .hooks })
            {
                activity[old.id] = nil
                observedSince[old.id] = Date()
            }
            sessions = live
        } catch {
            if request == refreshID {
                errorMessage = error.localizedDescription
                for session in sessions where session.observation == .hooks {
                    activity[session.id] = AgentReading(.unavailable)
                    observedSince[session.id] = Date()
                }
            }
        }
    }

    var observedSessions: [UUID] { sessions.filter { $0.observation == .hooks }.map(\.id) }

    func reading(_ session: WorkspaceSession) -> AgentReading {
        switch session.observation {
        case .off: AgentReading(.off)
        case .unsupported: AgentReading(.unsupported)
        case .unavailable: AgentReading(.unavailable)
        case .hooks: activity[session.id] ?? AgentReading(.listening)
        }
    }

    func refreshActivity() async {
        let request = UUID()
        activityRequest = request
        for session in sessions where session.observation == .hooks {
            let result: Result<AgentActivity?, Error>
            do {
                result = .success(try await manager.activity(session))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled, request == activityRequest,
                sessions.contains(where: { $0.observation == .hooks && session.matches($0) })
            else { return }
            let now = Date()
            let reading: AgentReading
            switch result {
            case .success(let state?):
                let since = observedSince[session.id] ?? opened
                reading = state.reading(since: since, now: now)
                if reading.state == .stale, let date = state.observed {
                    // A future-dated signal must not become fresh when the clock catches up.
                    let after = Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.nextUp)
                    observedSince[session.id] = max(since, now, after)
                } else if let date = state.observed, date > since {
                    observedSince[session.id] = date
                }
            case .success(nil):
                activity[session.id] = nil
                observedSince[session.id] = now
                if !refreshing { await refresh() }
                return
            case .failure:
                observedSince[session.id] = now
                reading = AgentReading(.unavailable)
            }
            if activity[session.id] != reading { activity[session.id] = reading }
        }
    }

    func select(_ task: WorkspaceTask) {
        guard operation == nil else { return }
        if selectedID != nil { detach() }
        if task.repositoryID != nil { restoreContext(for: task) }
        self.task = task.repositoryID == nil ? contextualTask(task) : task
        resetLaunch()
        selectedID = nil
        if !needsReload { errorMessage = nil }
    }

    func resume(_ session: WorkspaceSession) {
        guard operation == nil, sessions.contains(where: session.matches),
            selectedID != session.id || phase == .idle
        else { return }
        detach()
        restoreContext(for: session.task)
        task = session.task
        resetLaunch()
        selectedID = session.id
        guard !needsReload else { return }
        errorMessage = nil
        phase = .connecting
    }

    func markWorkflowStep(_ step: WorkflowStep?, task: WorkspaceTask, sessionID: UUID?) async {
        guard self.task == task, selectedID == sessionID, operation == nil else { return }
        guard let session = selected else {
            nextWorkflowStep = step
            return
        }
        operation = .marking
        refreshID = nil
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
        refreshID = nil
        defer { operation = nil }
        do {
            let saved = try await manager.rename(session, to: name)
            if let index = sessions.firstIndex(where: session.matches) { sessions[index].customName = saved }
        } catch {
            errorMessage = "Could not rename the session. \(error.localizedDescription)"
        }
    }

    func launchRequest(suggestedName: String? = nil) -> LaunchRequest? {
        guard let plan = try? plan(suggestedName: suggestedName) else { return nil }
        return LaunchRequest(
            task: task, program: program, suggestedName: suggestedName, plan: plan, workflowStep: nextWorkflowStep)
    }

    func start(_ request: LaunchRequest?, observe: Bool = false) async {
        // A queued click belongs to the exact task, checkout and options shown when Start was pressed.
        guard canStart, let request, request == launchRequest(suggestedName: request.suggestedName) else { return }
        await launch(.start(request), observe: observe)
    }

    func restart(_ session: WorkspaceSession, observe: Bool = false) async {
        guard selected?.matches(session) == true else { return }
        await launch(.restart(session), observe: observe)
    }

    private func remove(_ session: WorkspaceSession) {
        sessions.removeAll { $0.id == session.id }
        activity[session.id] = nil
        observedSince[session.id] = nil
    }

    private enum Launch {
        case start(LaunchRequest)
        case restart(WorkspaceSession)
    }

    private func launch(_ action: Launch, observe: Bool) async {
        guard canLaunch, let size else { return }
        refreshID = nil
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
            operation = nil
            resume(live)
        } catch {
            if case .start(let request) = action {
                await reloadWorkspaces()
                if case .branch(let change) = request.plan, change.newName != nil,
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
        refreshID = nil
        errorMessage = nil
        do {
            try await manager.stop(session)
            detach()
            selectedID = nil
            remove(session)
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
        guard id == connectionID, phase == .connecting, let session = selected else { return }
        self.size = size
        do {
            let process = try await manager.attachment(to: session)
            guard id == connectionID, phase == .connecting else { return }
            client = try PTYClient(
                process: process, size: self.size ?? size,
                render: { [weak self] bytes in
                    guard self?.connectionID == id else { return }
                    try await render(bytes)
                },
                completion: { [weak self] result in self?.clientExited(result, for: id) })
            phase = .attached
            updateClients(by: 1)
        } catch {
            guard id == connectionID else { return }
            detach()
            errorMessage = error.localizedDescription
            await refresh()
        }
    }

    func detach() {
        if phase == .attached { updateClients(by: -1) }
        connectionID = UUID()
        client?.detach()
        client = nil
        display = nil
        size = nil
        phase = .idle
    }

    func send(_ bytes: Data, for id: UUID) {
        guard id == connectionID else { return }
        client?.send(bytes)
    }

    func resize(to newSize: TerminalSize, for id: UUID) {
        guard id == connectionID, size != newSize else { return }
        size = newSize
        client?.resize(to: newSize)
    }

    func rendererFailed(for id: UUID) {
        guard id == connectionID else { return }
        detach()
        needsReload = true
        errorMessage = "The terminal display stopped. Reload it, then resume the session."
    }

    func reload() {
        needsReload = false
        errorMessage = nil
    }

    func clientExited(_ result: Result<Int32, Error>, for id: UUID) {
        guard id == connectionID else { return }
        detach()
        guard operation == nil else { return }
        switch result {
        case .success(let status) where status != 0:
            errorMessage = "The tmux client exited with status \(status)."
        case .failure(let error):
            errorMessage = "Terminal disconnected: \(error.localizedDescription)"
        default:
            break
        }
        Task { await refresh() }
    }

    private func updateClients(by delta: Int) {
        guard let index = sessions.firstIndex(where: { $0.id == selectedID }) else { return }
        sessions[index].clients = max(0, sessions[index].clients + delta)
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
