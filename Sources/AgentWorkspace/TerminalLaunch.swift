import Darwin
import Foundation

enum Program: String, CaseIterable, Sendable {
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
    case stop

    var errorDescription: String? {
        switch self {
        case .directory(let path):
            "Cannot open \(path). Choose an accessible working directory."
        case .shell(let path):
            "Cannot run the login shell at \(path). Check your SHELL setting."
        case .missing(let name):
            "Could not find an executable named \(name). Install \(name) and make sure it is on your login shell's PATH."
        case .loginPath:
            "Could not read the login shell's PATH. Check that shell startup works without a prompt."
        case .resources:
            "Terminal resources are missing. Rebuild Agent Workspace."
        case .stop:
            "tmux could not stop this session. Check the session in an external terminal."
        }
    }
}

struct TerminalLaunch: Sendable {
    let directory: URL
    let tmux: URL
    let environment: [String: String]
    let paneArguments: [String]
    let socket = "aw-" + UUID().uuidString.lowercased()

    var attachCommand: String { "tmux -L \(socket) attach-session -t workspace" }

    init(
        program: Program, directory: URL,
        environment inherited: [String: String] = ProcessInfo.processInfo.environment,
        loginPath: (String) throws -> String = TerminalLaunch.loginPath
    ) throws {
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        guard directory.isFileURL, files.fileExists(atPath: directory.path, isDirectory: &isDirectory),
            isDirectory.boolValue, files.isExecutableFile(atPath: directory.path)
        else { throw LaunchError.directory(directory.path) }
        self.directory = directory

        let shell = inherited["SHELL"] ?? getpwuid(getuid()).map { String(cString: $0.pointee.pw_shell) } ?? "/bin/zsh"
        guard Self.isExecutable(shell) else { throw LaunchError.shell(shell) }

        var path = inherited["PATH"] ?? ""
        let tools = ["tmux", program.executable].compactMap { $0 }
        if tools.contains(where: { Self.find($0, in: path) == nil }) {
            path = try [loginPath(shell), path].filter { !$0.isEmpty }.joined(separator: ":")
        }
        guard let tmuxPath = Self.find("tmux", in: path) else { throw LaunchError.missing("tmux") }
        tmux = URL(fileURLWithPath: tmuxPath)

        var env = inherited
        env["SHELL"] = shell
        env["PATH"] = path
        env["PWD"] = directory.path
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["TMUX"] = nil
        env["TMUX_PANE"] = nil
        env["TERM_PROGRAM"] = nil
        env["TERM_PROGRAM_VERSION"] = nil
        if let name = program.executable {
            guard let executable = Self.find(name, in: path) else { throw LaunchError.missing(name) }
            env["AGENT_WORKSPACE_CLI"] = executable
            paneArguments = [shell, "-ilc", #"exec "$AGENT_WORKSPACE_CLI""#]
        } else {
            paneArguments = [shell, "-il"]
        }
        environment = env
    }

    func client(config: URL) -> Process {
        let client = command(["-u", "-f", config.path, "new-session", "-s", "workspace"] + paneArguments)
        client.currentDirectoryURL = directory
        return client
    }

    func stop() throws {
        let stop = command(["kill-session", "-t", "=workspace"])
        stop.standardInput = FileHandle.nullDevice
        stop.standardOutput = FileHandle.nullDevice
        stop.standardError = FileHandle.nullDevice
        try stop.run()
        stop.waitUntilExit()
        guard stop.terminationStatus == 0 else { throw LaunchError.stop }
    }

    private func command(_ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = tmux
        process.environment = environment
        process.arguments = ["-L", socket] + arguments
        return process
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
