import Darwin
import Foundation

enum Program: String, CaseIterable, Codable, Sendable {
    case shell = "Shell"
    case codex = "Codex"
    case copilot = "GitHub Copilot"

    // The raw value also identifies older sessions in tmux.
    var title: String { self == .shell ? "Terminal" : rawValue }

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
            "Could not find \(name). Install it on the app's PATH, in ~/.local/bin or with Homebrew."
        case .resources:
            "Terminal resources are missing. Rebuild supermega3000."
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
    static let directAgentPIDOption = "@aw-direct-agent-pid"

    private static func directCommand(program: Program, observation: ObservationMode) -> String {
        let launch = #"cd "$AGENT_WORKSPACE_DIRECTORY" && exec "$AGENT_WORKSPACE_CLI""#
        guard observation == .hooks else { return launch }
        return launch
            + (program == .codex
                ? #" --no-daemon -c "$AGENT_WORKSPACE_HOOKS""# : #" --plugin-dir "$AGENT_WORKSPACE_HOOKS""#)
    }

    static func isDirectAgentCommand(_ command: Substring, in session: WorkspaceSession) -> Bool {
        // tmux exposes the startup argument vector as a quoted command.
        var escaped = ""
        for character in directCommand(program: session.program, observation: session.observation) {
            if character == "$" || character == "\"" || character == "\\" { escaped += "\\" }
            escaped.append(character)
        }
        return command == "/bin/sh -c \"\(escaped)\""
    }

    let session: WorkspaceSession
    let tmux: URL
    let environment: [String: String]
    let paneArguments: [String]

    init(
        task: WorkspaceTask, program: Program, directory: URL, worktreeID: UUID? = nil,
        observer: AgentActivityStore? = nil, workflowStep: WorkflowStep? = nil,
        environment inherited: [String: String] = TerminalLaunch.appEnvironment()
    ) throws {
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        guard directory.isFileURL, files.fileExists(atPath: directory.path, isDirectory: &isDirectory),
            isDirectory.boolValue, files.isExecutableFile(atPath: directory.path)
        else { throw LaunchError.directory(directory.path) }
        let id = UUID()
        var observation = ObservationMode.off
        let shell = inherited["SHELL"] ?? getpwuid(getuid()).map { String(cString: $0.pointee.pw_shell) } ?? "/bin/zsh"
        guard Self.isExecutable(shell) else { throw LaunchError.shell(shell) }
        tmux = try Self.tmux(in: inherited)

        var env = Self.checkoutEnvironment(Self.clientEnvironment(inherited), directory: directory.path)
        env["SHELL"] = shell
        if let name = program.executable {
            guard let executable = Self.find(name, in: env["PATH"] ?? "") else { throw LaunchError.missing(name) }
            env["AGENT_WORKSPACE_DIRECTORY"] = directory.path
            if let observer {
                if !AgentActivityStore.supports(program, executable: executable, environment: env) {
                    observation = .unsupported
                } else if let config = try? observer.prepare(id: id, program: program) {
                    if program == .codex { env[AgentActivityStore.route] = id.uuidString }
                    env[AgentActivityStore.configuration] = config
                    observation = .hooks
                } else {
                    observation = .unavailable
                }
            }
            env["AGENT_WORKSPACE_CLI"] = executable
            // User shell startup scripts can make network requests attributed to the app.
            paneArguments = ["/bin/sh", "-c", Self.directCommand(program: program, observation: observation)]
        } else {
            if let helper = observer?.helper,
                ShellAgent.configure(shell: shell, id: id, tmuxPath: tmux.path, helper: helper, environment: &env)
            {
                observation = .terminal
            }
            paneArguments = observation == .terminal ? ["/bin/sh", "-c", ShellAgent.login] : [shell, "-il"]
        }
        session = WorkspaceSession(
            id: id, task: task, program: program, directory: directory, worktreeID: worktreeID,
            observation: observation, workflowStep: workflowStep)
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
        if session.program != .shell {
            process.arguments?.append(contentsOf: [
                ";", "set-option", "-F", "-t", "=workspace:",
                Self.directAgentPIDOption, "#{pane_pid}",
            ])
        }
        return process
    }

    // Finder's PATH often omits installed tools. Never run a login shell just to locate them.
    static func appEnvironment(_ inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String]
    {
        var env = inherited
        var paths = [inherited["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]
        if let home = inherited["HOME"], home.hasPrefix("/"), !home.contains(":") {
            paths.append(home + "/.local/bin")
        }
        paths += ["/opt/homebrew/bin", "/usr/local/bin"]
        env["PATH"] = paths.filter { !$0.isEmpty }.joined(separator: ":")
        return env
    }

    static func checkoutEnvironment(_ inherited: [String: String], directory: String) -> [String: String] {
        var env = inherited
        env["PWD"] = directory
        // A parent Git command can redirect a checkout or index.
        for key in [
            "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_PREFIX", "GIT_IMPLICIT_WORK_TREE",
            "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE", "GIT_SHALLOW_FILE",
            "GIT_GRAFT_FILE", "GIT_REPLACE_REF_BASE", "GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT",
        ] { env[key] = nil }
        return env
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
        ShellAgent.clearRouting(in: &env)
        return env
    }

    static func tmux(in environment: [String: String]) throws -> URL {
        guard let path = find("tmux", in: environment["PATH"] ?? "") else { throw LaunchError.missing("tmux") }
        return URL(fileURLWithPath: path)
    }

    private static func isExecutable(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return path.hasPrefix("/") && FileManager.default.fileExists(atPath: path, isDirectory: &directory)
            && !directory.boolValue && FileManager.default.isExecutableFile(atPath: path)
    }

    static func find(_ tool: String, in path: String) -> String? {
        path.split(separator: ":").lazy.map { "\($0)/\(tool)" }.first(where: isExecutable)
    }
}
