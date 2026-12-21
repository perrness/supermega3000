import Darwin
import Foundation

// Serialize short-lived tmux commands off the main actor. Interactive clients belong to the UI.
actor SessionManager {
    private let environment: [String: String]
    private let sockets: URL
    private var tmux: URL?
    private var staleSockets: [String: SocketFingerprint] = [:]
    private var pendingHookRetirements: [String: (session: WorkspaceSession, identity: DirectoryID)] = [:]

    private struct SocketFingerprint: Equatable {
        let identity: DirectoryID
        let changeSeconds: Int
        let changeNanoseconds: Int

        init?(_ info: stat) {
            guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() else { return nil }
            identity = DirectoryID(stat: info)
            changeSeconds = info.st_ctimespec.tv_sec
            changeNanoseconds = info.st_ctimespec.tv_nsec
        }
    }
    private let activityStore: AgentActivityStore
    let store: WorkspaceStore
    let git: GitClient

    init(
        environment: [String: String] = TerminalLaunch.appEnvironment(),
        store: WorkspaceStore = WorkspaceStore(), git: GitClient = GitClient(),
        agentHelper: URL? = Bundle.main.executableURL
    ) {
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

    func discover(previous: [WorkspaceSession] = []) throws -> [WorkspaceSession] {
        try discoverWithGaps(previous: previous).sessions
    }

    func discoverWithGaps(previous: [WorkspaceSession]) throws -> (sessions: [WorkspaceSession], unknown: Set<UUID>) {
        let sockets = try candidates()
        let names = Set(sockets)
        staleSockets = staleSockets.filter { names.contains($0.key) }
        var unknown = Set(sockets.compactMap(WorkspaceSession.socketID))
        var exited = Set<UUID>()
        var gaps: [String: DirectoryID] = [:]
        var timedOut = Set<String>()
        let live = try sockets.compactMap { socket -> WorkspaceSession? in
            do {
                staleSockets[socket] = nil
                let path = self.sockets.appendingPathComponent(socket).path
                let before = (try? fileInfo(path)).flatMap(SocketFingerprint.init)
                gaps[socket] = before?.identity
                guard let result = try queryResult(socket, WorkspaceSession.query) else { return nil }
                if Self.noServer(result), let id = WorkspaceSession.socketID(socket) {
                    let after = (try? fileInfo(path)).flatMap(SocketFingerprint.init)
                    if let before, before == after {
                        staleSockets[socket] = before
                        gaps[socket] = nil
                        if let retirement = pendingHookRetirements[socket], retirement.identity == before.identity {
                            activityStore.retire(retirement.session)
                        }
                    } else if before?.identity != after?.identity {
                        gaps[socket] = nil
                    }
                    unknown.remove(id)
                    exited.insert(id)
                    return nil
                }
                guard let output = Self.text(result),
                    let session = WorkspaceSession.parse(socket: socket, output: output)
                else { return nil }
                unknown.remove(session.id)
                // A concurrent refresh can discard this result before the caller sees the session again.
                if session.observation != .hooks || pendingHookRetirements[socket]?.session.matches(session) != true
                    || previous.contains(where: { $0.observation == .hooks && $0.matches(session) })
                {
                    gaps[socket] = nil
                }
                return session
            } catch LaunchError.timeout {
                // One unresponsive candidate must not hide the other live sessions.
                timedOut.insert(socket)
                return nil
            }
        }
        // Keep unresolved hook sessions after the caller drops them from its live list.
        var pending = pendingHookRetirements.filter { gaps[$0.key] == $0.value.identity }
        for old in previous
        where old.observation == .hooks && pendingHookRetirements[old.socket] == nil
            && !live.contains(where: old.matches)
        {
            if exited.contains(old.id) {
                activityStore.retire(old)
            } else if !timedOut.contains(old.socket), retireIfExited(old) {
                unknown.remove(old.id)
            } else if let identity = gaps[old.socket] {
                pending[old.socket] = (old, identity)
            }
        }
        pendingHookRetirements = pending
        return (live, unknown)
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
            if Self.noServer(result) {
                guard let before, (try? fileInfo(path)).flatMap(SocketFingerprint.init) == before else {
                    throw uncertain
                }
                staleSockets[socket] = before
                continue
            }
            guard let output = Self.text(result), result.stderr.isEmpty else { throw uncertain }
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
        try requireLive(session)
        guard try output(command(session.socket, arguments)) == "updated\n"
        else { throw LaunchError.unavailable }
    }

    func stop(_ session: WorkspaceSession) throws {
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
            Self.noServer(result)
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
        try queryResult(socket, arguments).flatMap(Self.text)
    }

    private func queryResult(_ socket: String, _ arguments: [String]) throws -> CommandOutput? {
        let path = sockets.appendingPathComponent(socket).path
        guard let file = try? FileManager.default.attributesOfItem(atPath: path),
            file[.type] as? FileAttributeType == .typeSocket,
            (file[.ownerAccountID] as? NSNumber)?.uint32Value == getuid()
        else { return nil }
        return try commandResult(command(socket, arguments))
    }

    private func executable() throws -> URL {
        if let tmux, FileManager.default.isExecutableFile(atPath: tmux.path) { return tmux }
        let resolved = try TerminalLaunch.tmux(in: environment)
        tmux = resolved
        return resolved
    }

    private func command(_ socket: String, _ arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = try executable()
        process.environment = TerminalLaunch.clientEnvironment(environment)
        // The absolute socket also works in Ghostty when its TMUX_TMPDIR differs.
        process.arguments = ["-N", "-u", "-S", sockets.appendingPathComponent(socket).path] + arguments
        return process
    }

    private static func text(_ result: CommandOutput) -> String? {
        guard result.status == 0 else { return nil }
        return String(data: result.stdout, encoding: .utf8)
    }

    private static func noServer(_ result: CommandOutput) -> Bool {
        result.status == 1 && result.stdout.isEmpty && result.stderr.starts(with: "no server running on ".utf8)
    }

    private func output(_ process: Process) throws -> String? {
        try commandResult(process).flatMap(Self.text)
    }

    private func commandResult(_ process: Process) throws -> CommandOutput? {
        do {
            return try CommandOutput(process, timeout: 2, limit: 64 * 1024)
        } catch CommandOutput.Failure.timeout {
            throw LaunchError.timeout
        } catch is CommandOutput.Failure {
            return nil
        }
    }
}
