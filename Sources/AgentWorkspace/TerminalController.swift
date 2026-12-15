import AppKit
import Observation

@MainActor
@Observable
final class TerminalController {
    enum Phase { case idle, connecting, attached }
    enum Operation: String {
        case starting = "Starting"
        case stopping = "Stopping"
        case restarting = "Restarting"
    }

    var program: Program = .shell
    private var folders: [WorkspaceTask: URL] = [:]
    private(set) var catalog = WorkspaceCatalog()
    private(set) var catalogLoaded = false
    private(set) var catalogError: String?
    private var catalogRequest: UUID?
    private(set) var task: WorkspaceTask = .explore
    private(set) var sessions: [WorkspaceSession] = []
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

    var selected: WorkspaceSession? { sessions.first { $0.id == selectedID } }
    var workspace: ManagedWorktree? { catalog.workspace(for: task) }
    var hasManualFolder: Bool { folders[task] != nil }
    var launchWorkspace: ManagedWorktree? { folders[task] == nil ? workspace : nil }
    var directory: URL {
        get { folders[task] ?? workspace?.url ?? FileManager.default.homeDirectoryForCurrentUser }
        set { folders[task] = newValue }
    }
    var refreshing: Bool { refreshID != nil }
    var canLaunch: Bool {
        operation == nil && phase != .connecting && !refreshing && size != nil && !needsReload && Assets.tmux != nil
    }
    var canStart: Bool { canLaunch && selectedID == nil && (catalogLoaded || folders[task] != nil) }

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
            if request == catalogRequest { applyCatalog(saved) }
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
    }

    func useWorkspace(_ tree: ManagedWorktree) {
        guard workspace == tree else { return }
        folders[task] = nil
    }

    func refresh() async {
        guard operation == nil else { return }
        let request = UUID()
        refreshID = request
        defer { if request == refreshID { refreshID = nil } }
        do {
            let live = try await manager.discover()
            guard request == refreshID else { return }
            if let selected, !live.contains(where: selected.matches) {
                if phase != .idle { detach() }
                selectedID = nil
            }
            sessions = live
        } catch {
            if request == refreshID { errorMessage = error.localizedDescription }
        }
    }

    func select(_ task: WorkspaceTask) {
        guard operation == nil else { return }
        if selectedID != nil { detach() }
        self.task = task
        selectedID = nil
        if !needsReload { errorMessage = nil }
    }

    func resume(_ session: WorkspaceSession) {
        guard operation == nil, sessions.contains(where: session.matches),
            selectedID != session.id || phase == .idle
        else { return }
        detach()
        task = session.task
        selectedID = session.id
        guard !needsReload else { return }
        errorMessage = nil
        phase = .connecting
    }

    func start() async {
        guard canStart else { return }
        await launch(replacing: nil)
    }

    func restart(_ session: WorkspaceSession) async {
        guard selected?.matches(session) == true else { return }
        await launch(replacing: session)
    }

    private func launch(replacing previous: WorkspaceSession?) async {
        guard canLaunch, let size else { return }
        operation = previous == nil ? .starting : .restarting
        refreshID = nil
        errorMessage = nil
        do {
            let live = try await manager.start(
                task: task, program: previous?.program ?? program, directory: previous?.directory ?? directory,
                size: size, worktreeID: previous == nil ? launchWorkspace?.id : previous?.worktreeID,
                replacing: previous)
            if let previous { sessions.removeAll { $0.id == previous.id } }
            sessions.append(live)
            operation = nil
            resume(live)
        } catch {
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
            sessions.removeAll { $0.id == session.id }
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
