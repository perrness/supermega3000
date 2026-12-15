import Darwin
import Foundation

enum Program: String, CaseIterable, Codable, Sendable {
    case shell = "Shell"
    case codex = "Codex"
    case copilot = "GitHub Copilot"

    var executable: String? {
        switch self {
        case .shell: nil
        case .codex: "codex"
        case .copilot: "copilot"
        }
    }
}

enum LaunchError: LocalizedError, Equatable {
    case directory(String)
    case shell(String)
    case missing(String)
    case loginPath
    case resources
    case start
    case unavailable
    case timeout
    case stop
    case observation

    var errorDescription: String? {
        switch self {
        case .directory(let path):
            "Cannot open \(path). Check permissions or choose another repository."
        case .shell(let path):
            "Cannot run the login shell at \(path). Check your SHELL setting."
        case .missing(let name):
            "Could not find an executable named \(name). Install \(name) and make sure it is on your login shell's PATH."
        case .loginPath:
            "Could not read the login shell's PATH. Check that shell startup works without a prompt."
        case .resources:
            "Terminal resources are missing. Rebuild Agent Workspace."
        case .start:
            "Could not start a live tmux session. Check the program and working directory, then refresh."
        case .unavailable:
            "This workspace session is no longer available. Refresh the session list."
        case .timeout:
            "tmux did not respond. Refresh the session list to check the connection."
        case .stop:
            "tmux could not stop this session. Check the session in an external terminal."
        case .observation:
            "Cannot prepare activity hooks. Check the CLI version and app location, or restart without hooks."
        }
    }
}

struct TerminalLaunch: Sendable {
    let session: WorkspaceSession
    let tmux: URL
    let environment: [String: String]
    let paneArguments: [String]

    init(
        task: WorkspaceTask, program: Program, directory: URL, worktreeID: UUID? = nil,
        observer: AgentActivityStore? = nil,
        environment inherited: [String: String] = ProcessInfo.processInfo.environment,
        loginPath: (String) throws -> String = TerminalLaunch.loginPath
    ) throws {
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        guard directory.isFileURL, files.fileExists(atPath: directory.path, isDirectory: &isDirectory),
            isDirectory.boolValue, files.isExecutableFile(atPath: directory.path)
        else { throw LaunchError.directory(directory.path) }
        let id = UUID()
        var observation = ObservationMode.off
        let (shell, path, executable) = try Self.tools(inherited, program: program, loginPath: loginPath)
        tmux = executable

        var env = Self.clientEnvironment(inherited)
        env["SHELL"] = shell
        env["PATH"] = path
        env["PWD"] = directory.path
        // A parent Git command can redirect even a main-checkout launch to a different index or checkout.
        for key in [
            "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_PREFIX", "GIT_IMPLICIT_WORK_TREE",
            "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE", "GIT_SHALLOW_FILE",
            "GIT_GRAFT_FILE", "GIT_REPLACE_REF_BASE", "GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT",
        ] { env[key] = nil }
        if let name = program.executable {
            guard let executable = Self.find(name, in: path) else { throw LaunchError.missing(name) }
            // Login startup scripts can change directories before the CLI runs.
            env["AGENT_WORKSPACE_DIRECTORY"] = directory.path
            var command = #"cd "$AGENT_WORKSPACE_DIRECTORY" && exec "$AGENT_WORKSPACE_CLI""#
            if let observer {
                if !AgentActivityStore.supports(program, executable: executable, environment: env) {
                    observation = .unsupported
                } else if let config = try? observer.prepare(id: id, program: program) {
                    if program == .codex { env[AgentActivityStore.route] = id.uuidString }
                    env[AgentActivityStore.configuration] = config
                    command +=
                        program == .codex
                        ? #" --no-daemon -c "$AGENT_WORKSPACE_HOOKS""# : #" --plugin-dir "$AGENT_WORKSPACE_HOOKS""#
                    observation = .hooks
                } else {
                    observation = .unavailable
                }
            }
            env["AGENT_WORKSPACE_CLI"] = executable
            paneArguments = [shell, "-ilc", command]
        } else {
            paneArguments = [shell, "-il"]
        }
        session = WorkspaceSession(
            id: id, task: task, program: program, directory: directory, worktreeID: worktreeID,
            observation: observation)
        environment = env
    }

    func create(config: URL, size: TerminalSize) -> Process {
        let process = Process()
        process.executableURL = tmux
        process.environment = environment
        process.currentDirectoryURL = session.directory
        process.arguments =
            [
                "-u", "-L", session.socket, "-f", config.path, "new-session", "-d", "-s", "workspace",
                "-x", String(size.columns), "-y", String(size.rows),
            ] + paneArguments + session.tagArguments
        return process
    }

    static func clientEnvironment(_ inherited: [String: String]) -> [String: String] {
        var env = inherited
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["TMUX"] = nil
        env["TMUX_PANE"] = nil
        env["TERM_PROGRAM"] = nil
        env["TERM_PROGRAM_VERSION"] = nil
        env["AGENT_WORKSPACE_CLI"] = nil
        env["AGENT_WORKSPACE_DIRECTORY"] = nil
        env[AgentActivityStore.route] = nil
        env[AgentActivityStore.configuration] = nil
        return env
    }

    static func tools(
        _ inherited: [String: String], program: Program? = nil,
        loginPath: (String) throws -> String = TerminalLaunch.loginPath
    ) throws -> (shell: String, path: String, tmux: URL) {
        let shell = inherited["SHELL"] ?? getpwuid(getuid()).map { String(cString: $0.pointee.pw_shell) } ?? "/bin/zsh"
        var path = inherited["PATH"] ?? ""
        let tools = ["tmux", program?.executable].compactMap { $0 }
        let needsLogin = tools.contains { find($0, in: path) == nil }
        if (program != nil || needsLogin) && !isExecutable(shell) { throw LaunchError.shell(shell) }
        if needsLogin {
            path = try [loginPath(shell), path].filter { !$0.isEmpty }.joined(separator: ":")
        }
        guard let tmux = find("tmux", in: path) else { throw LaunchError.missing("tmux") }
        return (shell, path, URL(fileURLWithPath: tmux))
    }

    private static func isExecutable(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return path.hasPrefix("/") && FileManager.default.fileExists(atPath: path, isDirectory: &directory)
            && !directory.boolValue && FileManager.default.isExecutableFile(atPath: path)
    }

    static func find(_ tool: String, in path: String) -> String? {
        path.split(separator: ":").lazy.map { "\($0)/\(tool)" }.first(where: isExecutable)
    }

    private static func loginPath(_ shell: String) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: shell)
        // Separate arbitrary startup messages from PATH, without dumping other environment variables.
        process.arguments = ["-ilc", #"/usr/bin/printf '\000'; exec /usr/bin/printenv PATH"#]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = output
        try process.run()

        let reader = output.fileHandleForReading
        var pollFD = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        var data = Data()
        while data.count < 256 * 1024 {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0, poll(&pollFD, 1, Int32(remaining * 1000)) > 0 else { break }
            let chunk = reader.availableData
            guard !chunk.isEmpty else { break }
            data.append(chunk)
            if let marker = data.lastIndex(of: 0), data.last == 10 {
                return String(decoding: data[(marker + 1)...].dropLast(), as: UTF8.self)
            }
        }
        if process.isRunning { process.terminate() }
        throw LaunchError.loginPath
    }
}
