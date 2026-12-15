import Darwin
import Foundation

// Serialize short-lived tmux commands off the main actor. Interactive clients belong to the UI.
actor SessionManager {
    private let environment: [String: String]
    private let sockets: URL
    private var tmux: URL?

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.environment = environment
        let root = environment["TMUX_TMPDIR"] ?? "/tmp"
        sockets = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent("tmux-\(getuid())")
    }

    func discover() throws -> [WorkspaceSession] {
        _ = try executable()
        let files = FileManager.default
        guard files.fileExists(atPath: sockets.path) else { return [] }
        let directory = try files.attributesOfItem(atPath: sockets.path)
        guard directory[.type] as? FileAttributeType == .typeDirectory,
            (directory[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
            let permissions = directory[.posixPermissions] as? NSNumber, permissions.intValue & 0o007 == 0
        else { throw CocoaError(.fileReadNoPermission) }

        return try files.contentsOfDirectory(atPath: sockets.path).sorted().compactMap { socket in
            guard WorkspaceSession.socketID(socket) != nil else { return nil }
            do {
                return try lookup(socket)
            } catch LaunchError.timeout {
                // One unresponsive candidate must not hide the other live sessions.
                return nil
            }
        }
    }

    func start(
        task: WorkspaceTask, program: Program, directory: URL, size: TerminalSize,
        replacing previous: WorkspaceSession? = nil
    ) throws -> WorkspaceSession {
        guard let config = Assets.tmux, FileManager.default.isReadableFile(atPath: config.path)
        else { throw LaunchError.resources }
        let launch = try TerminalLaunch(task: task, program: program, directory: directory, environment: environment)
        tmux = launch.tmux
        if let previous { try stop(previous) }
        guard try output(launch.create(config: config, size: size)) != nil,
            let live = try lookup(launch.session.socket), live.matches(launch.session)
        else { throw LaunchError.start }
        return live
    }

    func attachment(to session: WorkspaceSession) throws -> Process {
        try requireLive(session)
        return try command(session.socket, session.attachArguments)
    }

    func stop(_ session: WorkspaceSession) throws {
        try requireLive(session)
        guard try output(command(session.socket, session.stopArguments)) == "stopped\n"
        else { throw LaunchError.stop }
    }

    private func requireLive(_ session: WorkspaceSession) throws {
        guard let live = try lookup(session.socket), live.matches(session) else { throw LaunchError.unavailable }
    }

    private func lookup(_ socket: String) throws -> WorkspaceSession? {
        let path = sockets.appendingPathComponent(socket).path
        guard let file = try? FileManager.default.attributesOfItem(atPath: path),
            file[.type] as? FileAttributeType == .typeSocket,
            (file[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
            let result = try output(command(socket, WorkspaceSession.query))
        else { return nil }
        return WorkspaceSession.parse(socket: socket, output: result)
    }

    private func executable() throws -> URL {
        if let tmux, FileManager.default.isExecutableFile(atPath: tmux.path) { return tmux }
        let resolved = try TerminalLaunch.tools(environment).tmux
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

    private func output(_ process: Process) throws -> String? {
        let pipe = Pipe()
        let finished = DispatchSemaphore(value: 0)
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        // Each query returns at most one metadata row. Never wait indefinitely on a stale server.
        guard finished.wait(timeout: .now() + 2) == .success else {
            if process.isRunning { process.terminate() }
            throw LaunchError.timeout
        }
        guard process.terminationStatus == 0 else { return nil }
        let bytes = try pipe.fileHandleForReading.readToEnd() ?? Data()
        return String(data: bytes, encoding: .utf8)
    }
}
