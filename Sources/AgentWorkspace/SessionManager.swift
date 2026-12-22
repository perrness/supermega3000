import Darwin
import Foundation

// Serialize tmux mutations off the main actor. Interactive clients belong to the UI.
actor SessionManager {
    private let environment: [String: String]
    private let sockets: URL
    private var tmux: URL?
    private var staleSockets: [String: SocketFingerprint] = [:]
    private var pendingHookRetirements: [String: (session: WorkspaceSession, identity: DirectoryID)] = [:]

    private let discovery: SessionDiscovery
    private var discoveryRequest: SessionDiscoveryRequest?
    private let activityStore: AgentActivityStore
    let store: WorkspaceStore
    let git: GitClient

    init(
        environment: [String: String] = TerminalLaunch.appEnvironment(),
        store: WorkspaceStore = WorkspaceStore(), git: GitClient = GitClient(),
        agentHelper: URL? = Bundle.main.executableURL, discoveryDidProbe: (@Sendable (String) -> Void)? = nil
    ) {
        discovery = SessionDiscovery(didProbe: discoveryDidProbe)
        self.environment = environment
        self.store = store
        self.git = git
        activityStore = AgentActivityStore(support: store, helper: agentHelper)
        let root = environment["TMUX_TMPDIR"] ?? "/tmp"
        sockets = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent("tmux-\(getuid())")
    }

    private func candidates() throws -> [String] {
        _ = try executable()
        let files = FileManager.default
        guard try fileInfo(sockets.path) != nil else { return [] }
        let directory = try files.attributesOfItem(atPath: sockets.path)
        guard directory[.type] as? FileAttributeType == .typeDirectory,
            (directory[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
            let permissions = directory[.posixPermissions] as? NSNumber, permissions.intValue & 0o007 == 0
        else { throw CocoaError(.fileReadNoPermission) }

        return try files.contentsOfDirectory(atPath: sockets.path).filter { WorkspaceSession.socketID($0) != nil }
            .sorted()
    }

    private func invalidateDiscovery() {
        discoveryRequest?.cancel()
        discoveryRequest = nil
    }

    func discover(previous: [WorkspaceSession] = []) async throws -> [WorkspaceSession] {
        try await discoverWithGaps(previous: previous).sessions
    }

    func discoverWithGaps(
        previous: [WorkspaceSession], request: SessionDiscoveryRequest = SessionDiscoveryRequest()
    ) async throws -> (sessions: [WorkspaceSession], unknown: Set<UUID>) {
        try request.checkCancellation()
        invalidateDiscovery()
        discoveryRequest = request
        defer { if discoveryRequest === request { discoveryRequest = nil } }

        let names = try candidates()
        let inputs = names.map { socket in
            SessionDiscovery.Candidate(
                socket: socket, path: sockets.appendingPathComponent(socket).path,
                hookSession: pendingHookRetirements[socket] == nil
                    ? previous.first(where: { $0.socket == socket && $0.observation == .hooks }) : nil)
        }
        let executable = try executable()
        let environment = TerminalLaunch.clientEnvironment(environment)
        var probes = try await scanDiscovery(inputs, executable: executable, environment: environment, request: request)

        // tmux changes the socket mode as clients attach and detach. Re-probe a live
        // observation once when only its change time drifted.
        let retries = inputs.compactMap { candidate -> SessionDiscovery.Candidate? in
            guard let probe = probes[candidate.socket], probe.session != nil,
                let before = probe.fingerprint, let current = SocketFingerprint.read(candidate.path),
                current.identity == before.identity, current != before
            else { return nil }
            return SessionDiscovery.Candidate(socket: candidate.socket, path: candidate.path, hookSession: nil)
        }
        if !retries.isEmpty {
            let repeated = try await scanDiscovery(
                retries, executable: executable, environment: environment, request: request)
            for candidate in retries {
                guard let reply = repeated[candidate.socket], reply.session != nil,
                    reply.fingerprint?.identity == probes[candidate.socket]?.fingerprint?.identity
                else {
                    let original = probes[candidate.socket]?.fingerprint
                    probes[candidate.socket] = SessionDiscovery.Probe(fingerprint: original)
                    continue
                }
                probes[candidate.socket] = reply
            }
        }

        var unknown = Set(names.compactMap(WorkspaceSession.socketID))
        var stale: [String: SocketFingerprint] = [:]
        var live: [WorkspaceSession] = []
        var exited: [String: SocketFingerprint] = [:]
        var gaps: [String: DirectoryID] = [:]
        var retirements: [(session: WorkspaceSession, socket: SocketFingerprint)] = []

        for candidate in inputs {
            let socket = candidate.socket
            guard let probe = probes[socket] else { continue }
            let current = SocketFingerprint.read(candidate.path)
            guard let current, current == probe.fingerprint else {
                // A second change, or one during another socket's retry, should leave attached clients alone.
                if let current, current.identity == probe.fingerprint?.identity {
                    if probe.session != nil { throw CancellationError() }
                    gaps[socket] = current.identity
                }
                continue
            }
            if probe.noServer || probe.fallbackExit {
                if probe.noServer { stale[socket] = current }
                exited[socket] = current
                if let id = WorkspaceSession.socketID(socket) { unknown.remove(id) }
                if let pending = pendingHookRetirements[socket], pending.identity == current.identity {
                    retirements.append((pending.session, current))
                }
                if let session = probe.session { live.append(session) }
                continue
            }
            gaps[socket] = current.identity
            guard let session = probe.session else { continue }
            live.append(session)
            unknown.remove(session.id)
            // Keep a pending record until a caller has seen the recovered hook session.
            if session.observation != .hooks || pendingHookRetirements[socket]?.session.matches(session) != true
                || previous.contains(where: { $0.observation == .hooks && $0.matches(session) })
            {
                gaps[socket] = nil
            }
        }

        var pending = pendingHookRetirements.filter { gaps[$0.key] == $0.value.identity }
        for old in previous
        where old.observation == .hooks && pendingHookRetirements[old.socket] == nil
            && !live.contains(where: old.matches)
        {
            if let fingerprint = exited[old.socket] {
                retirements.append((old, fingerprint))
            } else if let identity = gaps[old.socket] {
                pending[old.socket] = (old, identity)
            }
        }

        guard request.claimCommit() else { throw CancellationError() }
        staleSockets = stale
        pendingHookRetirements = pending
        for retirement in retirements {
            let path = sockets.appendingPathComponent(retirement.session.socket).path
            if SocketFingerprint.read(path) == retirement.socket { activityStore.retire(retirement.session) }
        }
        return (live, unknown)
    }

    private func scanDiscovery(
        _ inputs: [SessionDiscovery.Candidate], executable: URL, environment: [String: String],
        request: SessionDiscoveryRequest
    ) async throws -> [String: SessionDiscovery.Probe] {
        try request.checkCancellation()
        let probes = try await withTaskCancellationHandler {
            try await discovery.scan(inputs, executable: executable, environment: environment, request: request)
        } onCancel: {
            request.cancel()
        }
        guard discoveryRequest === request else { throw CancellationError() }
        return probes
    }

    struct QuickOpenLaunchFailure: LocalizedError {
        let catalog: WorkspaceCatalog
        let underlying: any Error

        var errorDescription: String? { underlying.localizedDescription }
    }

    func quickOpen(
        _ repository: LocalRepository, previous: [WorkspaceSession], attached: Set<UUID>,
        focusedAt: [UUID: TimeInterval],
        size: TerminalSize, observe: Bool
    ) throws -> (session: WorkspaceSession, matching: [WorkspaceSession], catalog: WorkspaceCatalog) {
        invalidateDiscovery()
        let checked = try git.repository(at: repository.url, expecting: repository)
        try store.checkLocation(of: checked)
        let task = WorkspaceTask(repository: checked)
        func matches(_ session: WorkspaceSession) -> Bool {
            session.task == task && session.directory.path == checked.path && session.worktreeID == nil
        }
        func recency(_ session: WorkspaceSession) -> TimeInterval {
            max(focusedAt[session.id] ?? 0, session.activityTime ?? 0, session.creationTime ?? 0)
        }

        let uncertain = WorkspaceError("Could not verify existing repository terminals. Check tmux and try again.")
        let knownMatching = Set(previous.filter(matches).map(\.id))
        let knownOthers = Set(previous.filter { !matches($0) }.map(\.socket))
        var matching: [WorkspaceSession] = []
        for socket in try candidates() where !knownOthers.contains(socket) {
            let path = sockets.appendingPathComponent(socket).path
            guard let info = try fileInfo(path) else { continue }
            let before = SocketFingerprint(info)
            if let before, staleSockets[socket] == before, let id = WorkspaceSession.socketID(socket),
                !knownMatching.contains(id), !attached.contains(id)
            {
                continue
            }
            staleSockets[socket] = nil
            let reply: CommandOutput?
            do {
                reply = try queryResult(socket, WorkspaceSession.query)
            } catch LaunchError.timeout {
                throw uncertain
            }
            guard let result = reply else {
                if try fileInfo(path) == nil { continue }
                throw uncertain
            }
            if SessionDiscovery.noServer(result) {
                guard let before, (try? fileInfo(path)).flatMap(SocketFingerprint.init) == before else {
                    throw uncertain
                }
                staleSockets[socket] = before
                continue
            }
            guard let output = SessionDiscovery.text(result), result.stderr.isEmpty else { throw uncertain }
            if output.isEmpty { continue }
            if let session = WorkspaceSession.parse(socket: socket, output: output) {
                if matches(session) { matching.append(session) }
            } else if !WorkspaceSession.isUnmarkedQueryOutput(output),
                WorkspaceSession.parse(socket: socket, output: output, includingDead: true) == nil
            {
                throw uncertain
            }
        }
        // An attached client can outlive the socket pathname. Verify its exact session before proceeding.
        for session in previous where attached.contains(session.id) && matches(session) {
            guard matching.contains(where: session.matches) else { throw uncertain }
        }

        try checked.verify()
        let catalog = try store.update { $0.select(checked) }
        if let session = matching.max(by: { lhs, rhs in
            if recency(lhs) != recency(rhs) { return recency(lhs) < recency(rhs) }
            let left = lhs.creationTime ?? 0, right = rhs.creationTime ?? 0
            if left != right { return left < right }
            return lhs.socket < rhs.socket
        }) {
            return (session, matching, catalog)
        }
        do {
            let session = try start(task: task, program: .shell, plan: .checkout(checked), size: size, observe: observe)
            return (session, [session], catalog)
        } catch {
            throw QuickOpenLaunchFailure(catalog: catalog, underlying: error)
        }
    }

    func start(
        task: WorkspaceTask, program: Program, plan: LaunchPlan, size: TerminalSize, observe: Bool = false,
        workflowStep: WorkflowStep? = nil
    ) throws -> WorkspaceSession {
        invalidateDiscovery()
        guard task.belongs(to: plan.repository) else { throw WorkspaceError.changed }
        func run(_ directory: URL, tree: UUID? = nil, expected: LocalBranch? = nil) throws -> WorkspaceSession {
            try launch(
                task: task, program: program, directory: directory, size: size, worktreeID: tree,
                expected: expected, observe: observe, workflowStep: workflowStep)
        }
        // Check for missing tools before making any Git changes. Hook setup belongs to the actual launch only.
        func preflight(_ repository: LocalRepository) throws {
            guard let config = Assets.tmux, FileManager.default.isReadableFile(atPath: config.path)
            else { throw LaunchError.resources }
            _ = try TerminalLaunch(task: task, program: program, directory: repository.url, environment: environment)
        }
        switch plan {
        case .checkout(let repository):
            return try run(repository.url)
        case .saved(let tree):
            guard tree.matches(task) else { throw WorkspaceError.changed }
            return try run(tree.url, tree: tree.id)
        case .branch(let change):
            try preflight(change.repository)
            return try store.locked { _ in
                let expected = try prepare(change)
                do {
                    return try run(change.repository.url, expected: expected)
                } catch {
                    throw WorkspaceError("Switched to \(expected.name). \(error.localizedDescription)")
                }
            }
        case .worktree(let preview, let base):
            guard preview.task == task else { throw WorkspaceError.changed }
            try preflight(preview.repository)
            let catalog = try create(preview, from: base)
            guard let tree = catalog.workspace(for: task, in: preview.repository) else { throw WorkspaceError.changed }
            do {
                return try run(tree.url, tree: tree.id)
            } catch {
                throw WorkspaceError("The worktree is saved at \(tree.path). \(error.localizedDescription)")
            }
        }
    }

    func restart(_ session: WorkspaceSession, size: TerminalSize, observe: Bool) throws -> WorkspaceSession {
        invalidateDiscovery()
        var task = session.task
        // Old panes can always be attached. A fresh process needs a verified main checkout,
        // including when the original directory is an existing managed worktree.
        if task.repositoryID == nil {
            try requireLive(session)
            let repository: LocalRepository
            if let id = session.worktreeID {
                guard let tree = try store.load().worktrees.first(where: { $0.id == id }),
                    tree.matches(task), tree.path == session.directory.path
                else { throw WorkspaceError.stale }
                repository = tree.repository
            } else {
                guard let original = try? git.repository(at: session.directory) else {
                    throw WorkspaceError(
                        "This older session has no verified repository. Choose one and use New Session.")
                }
                try store.checkLocation(of: original)
                repository = original
            }
            task = task.scoped(to: WorkspaceTask(repository: repository))
            _ = try store.update { $0.remember(repository) }
        }
        return try launch(
            task: task, program: session.program, directory: session.directory, size: size,
            worktreeID: session.worktreeID, replacing: session, observe: observe)
    }

    private func launch(
        task: WorkspaceTask, program: Program, directory: URL, size: TerminalSize,
        worktreeID: UUID?, expected: LocalBranch? = nil, replacing previous: WorkspaceSession? = nil, observe: Bool,
        workflowStep: WorkflowStep? = nil
    ) throws -> WorkspaceSession {
        guard task.repositoryID != nil else { throw WorkspaceError.changed }
        guard let config = Assets.tmux, FileManager.default.isReadableFile(atPath: config.path)
        else { throw LaunchError.resources }
        let main = worktreeID == nil ? try git.repository(at: directory) : nil
        if let repository = main {
            try store.checkLocation(of: repository)
            guard task.belongs(to: repository) else { throw WorkspaceError.stale }
        }
        let launch = try TerminalLaunch(
            task: task, program: program, directory: directory, worktreeID: worktreeID,
            observer: observe ? activityStore : nil, workflowStep: workflowStep, environment: environment)
        if previous != nil && observe && program != .shell && launch.session.observation != .hooks {
            throw LaunchError.observation
        }
        var attempted = false
        defer { if !attempted { activityStore.retire(launch.session) } }
        tmux = launch.tmux
        func create(_ attempted: inout Bool) throws -> WorkspaceSession {
            // Hook probes can take seconds. Don't replace a pane if the checkout changed.
            try main?.verify()
            if let expected, let main {
                let head = try git.trees(in: main).first
                guard head?.branch == expected.name, head?.tip == expected.tip else { throw WorkspaceError.changed }
            }
            if let previous { try stop(previous) }
            attempted = true
            guard try output(launch.create(config: config, size: size)) != nil,
                let live = try lookup(launch.session.socket), live.matches(launch.session)
            else {
                _ = retireIfExited(launch.session)
                throw LaunchError.start
            }
            return live
        }
        guard worktreeID != nil || store.containsWorktreePath(directory) else { return try create(&attempted) }
        return try store.locked { catalog in
            guard let worktreeID else { return try create(&attempted) }
            guard let tree = catalog.worktrees.first(where: { $0.id == worktreeID }),
                task.belongs(to: tree.repository), tree.matches(task), tree.path == directory.path
            else { throw WorkspaceError.stale }
            if let problem = try status(of: tree).problem { throw WorkspaceError(problem) }
            return try create(&attempted)
        }
    }

    // Discovery is best effort. Deletion instead requires a conclusive answer from every candidate.
    func requireUnused(_ tree: ManagedWorktree) throws {
        do {
            for socket in try candidates() {
                let path = sockets.appendingPathComponent(socket).path
                guard let info = try fileInfo(path) else { continue }
                guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() else { throw WorkspaceError.sessions }
                let format = "#{@aw-worktree-v1}\t#{@aw-directory}\t#{pane_current_path}"
                let process = try command(socket, ["list-panes", "-a", "-F", format])
                let result = try CommandOutput(process, timeout: 2)
                // tmux leaves socket files behind on normal exit. Never unlink them.
                if result.status == 1, result.stdout.isEmpty, result.stderr.starts(with: "no server running on ".utf8) {
                    continue
                }
                guard result.status == 0, result.stderr.isEmpty,
                    let rows = String(data: result.stdout, encoding: .utf8), rows.last == "\n"
                else { throw WorkspaceError.sessions }
                for row in rows.dropLast().split(separator: "\n", omittingEmptySubsequences: false) {
                    let fields = row.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                    guard fields.count == 3, let bytes = Data(base64Encoded: String(fields[1])),
                        let original = String(data: bytes, encoding: .utf8)
                    else { throw WorkspaceError.sessions }
                    if fields[0] == tree.id.uuidString { throw WorkspaceError.inUse }
                    for directory in [original, String(fields[2])] {
                        if try containsPath(tree.path, directory) || containsPath(tree.path, physicalPath(directory)) {
                            throw WorkspaceError.inUse
                        }
                    }
                }
            }
        } catch let error as WorkspaceError where error == .inUse {
            throw WorkspaceError.inUse
        } catch {
            throw WorkspaceError.sessions
        }
    }

    func attachment(to session: WorkspaceSession) throws -> Process {
        try requireLive(session)
        return try command(session.socket, session.attachArguments)
    }

    func markWorkflowStep(_ step: WorkflowStep?, in session: WorkspaceSession) throws {
        try update(session, with: session.workflowArguments(step))
    }

    func rename(_ session: WorkspaceSession, to input: String) throws -> String? {
        let name = try WorkspaceSession.normalizedName(input)
        try update(session, with: session.nameArguments(name))
        return name
    }

    private func update(_ session: WorkspaceSession, with arguments: [String]) throws {
        invalidateDiscovery()
        try requireLive(session)
        guard try output(command(session.socket, arguments)) == "updated\n"
        else { throw LaunchError.unavailable }
    }

    func stop(_ session: WorkspaceSession) throws {
        invalidateDiscovery()
        try requireLive(session)
        guard try output(command(session.socket, session.stopArguments)) == "stopped\n"
        else { throw LaunchError.stop }
        activityStore.retire(session)
    }

    // A failed read isn't an exit. Only a confirmed absent server may retire a detached session's files.
    private func retireIfExited(_ session: WorkspaceSession) -> Bool {
        guard session.observation == .hooks,
            let info = try? fileInfo(sockets.appendingPathComponent(session.socket).path),
            info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid(),
            let result = try? CommandOutput(command(session.socket, ["list-sessions"]), timeout: 2, limit: 64 * 1024),
            SessionDiscovery.noServer(result)
        else { return false }
        activityStore.retire(session)
        return true
    }

    func activity(_ session: WorkspaceSession) throws -> AgentActivitySnapshot? {
        guard session.observation == .hooks, let live = try lookup(session.socket), live.matches(session),
            live.observation == .hooks
        else { return nil }
        return try activityStore.snapshot(id: live.id, program: live.program)
    }

    // Get the session identity and its windows in a single tmux client round trip.
    func sessionTabs(_ session: WorkspaceSession) throws -> [TerminalTab]? {
        guard let result = try query(session.socket, WorkspaceSession.query + [";"] + TerminalTab.query),
            let end = result.firstIndex(of: "\n"),
            let live = WorkspaceSession.parse(socket: session.socket, output: String(result[...end])),
            live.matches(session), live.observation == session.observation
        else { return nil }
        return try TerminalTab.parse(String(result[result.index(after: end)...]), session: live)
    }

    func directReviewAgent(in session: WorkspaceSession) throws -> TerminalProcessScanner.Identity? {
        guard session.program != .shell,
            let result = try query(
                session.socket,
                WorkspaceSession.query + [";"] + [
                    "list-panes", "-s", "-t", "=workspace:", "-F",
                    "#{window_id}\t#{pane_id}\t#{pane_pid}\t#{pid}\t#{\(TerminalLaunch.directAgentPIDOption)}\t#{pane_start_command}",
                ]),
            result.last == "\n", let separator = result.firstIndex(of: "\n"),
            separator < result.index(before: result.endIndex),
            let live = WorkspaceSession.parse(socket: session.socket, output: String(result[...separator])),
            live.matches(session), live.observation == session.observation
        else { return nil }
        let pane = result[result.index(after: separator)..<result.index(before: result.endIndex)]
        let fields = pane.split(separator: "\t", omittingEmptySubsequences: false)
        guard !pane.contains("\n"), fields.count == 6, fields[0] == "@0", fields[1] == "%0",
            let pid = Int32(fields[2]), pid > 1, let server = Int32(fields[3]), server > 1,
            fields[4].isEmpty || Int32(fields[4]) == pid,
            TerminalLaunch.isDirectAgentCommand(fields[5], in: session),
            let identity = TerminalProcessScanner.Identity(pid), identity.parent == server
        else { return nil }
        return identity
    }

    func terminalSnapshot(_ session: WorkspaceSession) throws -> TerminalSnapshot? {
        guard session.program == .shell, let current = try sessionTabs(session) else { return nil }
        var snapshot = TerminalSnapshot(tabs: current)
        for agent in snapshot.tabs.compactMap(\.agent) where agent.observation == .hooks {
            if let signal = try? activityStore.snapshot(id: agent.id, program: agent.program) {
                snapshot.signals[agent.id] = signal.root
                snapshot.specialists[agent.id] = signal.specialistSnapshot
                snapshot.locations[agent.id] = signal.locations
            }
        }
        return snapshot
    }

    func changeTab(_ action: TabAction, in session: WorkspaceSession) throws -> TerminalSnapshot {
        guard session.program == .shell, let before = try sessionTabs(session) else { throw LaunchError.unavailable }
        switch action {
        case .create:
            if let id = session.worktreeID {
                guard let tree = try store.load().worktrees.first(where: { $0.id == id }),
                    tree.matches(session.task), tree.path == session.directory.path, try status(of: tree).problem == nil
                else { throw WorkspaceError.stale }
            } else if session.task.repositoryID != nil {
                let repository = try git.repository(at: session.directory)
                guard session.task.belongs(to: repository) else { throw WorkspaceError.stale }
            }
        case .close(let id), .select(let id):
            guard before.contains(where: { $0.id == id }) else { throw LaunchError.unavailable }
        }
        try update(session, with: session.tabArguments(action))
        guard let after = try terminalSnapshot(session) else { throw LaunchError.unavailable }
        switch action {
        case .create:
            guard after.tabs.contains(where: { tab in !before.contains(where: { $0.id == tab.id }) })
            else { throw LaunchError.start }
        case .select(let id):
            guard after.tabs.contains(where: { $0.id == id && $0.active }) else { throw LaunchError.unavailable }
        case .close(let id):
            guard !after.tabs.contains(where: { $0.id == id }) else { throw LaunchError.stop }
        }
        return after
    }

    private func requireLive(_ session: WorkspaceSession) throws {
        guard let live = try lookup(session.socket), live.matches(session) else { throw LaunchError.unavailable }
    }

    private func lookup(_ socket: String) throws -> WorkspaceSession? {
        guard let result = try query(socket, WorkspaceSession.query) else { return nil }
        return WorkspaceSession.parse(socket: socket, output: result)
    }

    private func query(_ socket: String, _ arguments: [String]) throws -> String? {
        try queryResult(socket, arguments).flatMap(SessionDiscovery.text)
    }

    private func queryResult(_ socket: String, _ arguments: [String]) throws -> CommandOutput? {
        let path = sockets.appendingPathComponent(socket).path
        guard let file = try? FileManager.default.attributesOfItem(atPath: path),
            file[.type] as? FileAttributeType == .typeSocket,
            (file[.ownerAccountID] as? NSNumber)?.uint32Value == getuid()
        else { return nil }
        return try SessionDiscovery.commandResult(command(socket, arguments))
    }

    private func executable() throws -> URL {
        if let tmux, FileManager.default.isExecutableFile(atPath: tmux.path) { return tmux }
        let resolved = try TerminalLaunch.tmux(in: environment)
        tmux = resolved
        return resolved
    }

    private func command(_ socket: String, _ arguments: [String]) throws -> Process {
        try SessionDiscovery.command(
            executable(), TerminalLaunch.clientEnvironment(environment), sockets.appendingPathComponent(socket).path,
            arguments)
    }

    private func output(_ process: Process) throws -> String? {
        try SessionDiscovery.commandResult(process).flatMap(SessionDiscovery.text)
    }
}
