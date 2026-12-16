import Darwin
import Foundation

// An invocation is shorter lived than either the tmux session or its terminal tab.
// Only these generated fields are published on the originating tmux pane.
struct ShellAgent: Equatable, Sendable {
    let id: UUID
    let program: Program
    let pid: pid_t
    let observation: ObservationMode

    static let option = "@aw-agent-v1"
    static let terminalID = "AGENT_WORKSPACE_TERMINAL"
    static let app = "AGENT_WORKSPACE_APP"
    static let integration = "AGENT_WORKSPACE_SHELL"
    static let tmux = "AGENT_WORKSPACE_TMUX"

    static func clearRouting(in environment: inout [String: String]) {
        for key in [terminalID, app, integration, tmux, AgentActivityStore.route, AgentActivityStore.configuration] {
            environment[key] = nil
        }
    }

    // A suspended job is still alive, but input now belongs to the shell.
    // Check only the registered helper's controlling tty and process group.
    var isForeground: Bool {
        var info = kinfo_proc()
        var length = MemoryLayout<kinfo_proc>.size
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&query, 4, &info, &length, nil, 0) == 0, length == MemoryLayout<kinfo_proc>.size else {
            return false
        }
        return info.kp_eproc.e_pgid > 0 && info.kp_eproc.e_pgid == info.kp_eproc.e_tpgid
    }

    var marker: String {
        "\(program.executable ?? ""):\(id.uuidString):\(pid):\(observation.rawValue)"
    }

    static func parse(_ marker: String) -> Self? {
        let fields = marker.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 4, let id = UUID(uuidString: String(fields[1])),
            let program = Program.allCases.first(where: { $0.executable == String(fields[0]) }),
            let pid = pid_t(fields[2]), pid > 1,
            let mode = ObservationMode(rawValue: String(fields[3])),
            [.hooks, .unsupported, .unavailable].contains(mode)
        else { return nil }
        let value = Self(id: id, program: program, pid: pid, observation: mode)
        return value.marker == marker ? value : nil
    }

    // Run the user's interactive login shell. No provider, profile or project files are installed.
    static func configure(
        shell: String, id: UUID, tmuxPath: String, helper: URL, environment: inout [String: String]
    ) -> Bool {
        guard ["zsh", "bash", "sh", "fish"].contains(URL(fileURLWithPath: shell).lastPathComponent),
            FileManager.default.isExecutableFile(atPath: helper.path),
            let script = Assets.bundle.url(forResource: "login", withExtension: "sh", subdirectory: "Shell")
        else { return false }
        environment[app] = helper.path
        environment[integration] = script.deletingLastPathComponent().path
        environment[terminalID] = id.uuidString
        environment[tmux] = tmuxPath
        return true
    }

    // Use the same entry point in the first tab and every new tmux window.
    // Refer to the saved environment, never interpolate a user's path in tmux syntax.
    static let login =
        #"[ ! -r "$AGENT_WORKSPACE_SHELL/login.sh" ] || . "$AGENT_WORKSPACE_SHELL/login.sh"; exec "$SHELL" -il"#

    // Leave CLI maintenance, non-interactive jobs and explicit hook configurations alone.
    static func interactive(_ arguments: [String], program: Program) -> Bool {
        let utilities: Set<String> = [
            "help", "version", "agents", "exec", "e", "review", "login", "logout", "mcp", "plugin", "app-server",
            "app", "completion", "update", "doctor", "debug", "sandbox", "exec-server", "features",
            "remote-control", "queue", "archive", "unarchive", "delete", "migrate-rollouts", "migrate-nfs-db",
        ]
        let skip: Set<String> = [
            "-h", "--help", "-V", "-v", "--version", "--remote", "--cloud", "--plugin-dir", "--acp",
        ]
        for argument in arguments {
            let key = String(argument.prefix { $0 != "=" })
            if utilities.contains(argument) || skip.contains(key) { return false }
            if program == .copilot && ["-p", "--prompt", "sessions"].contains(key) { return false }
            if program == .codex, argument.firstMatch(of: /^(-c|--config=)?\s*hooks(\.|\s*=)/) != nil { return false }
        }
        return true
    }

    // This headless entry point runs as a foreground job in the shell. Keep the CLI in
    // the same process group and on the original tty, so job control and raw input work.
    static func run(_ command: [String]) -> Int32 {
        let environment = ProcessInfo.processInfo.environment
        guard let name = command.first, let program = Program.allCases.first(where: { $0.executable == name }),
            let executable = TerminalLaunch.find(name, in: environment["PATH"] ?? "")
        else {
            FileHandle.standardError.write(Data("Agent Workspace could not locate the CLI on PATH.\n".utf8))
            return 127
        }
        let arguments = Array(command.dropFirst())
        var child = environment
        clearRouting(in: &child)
        func plain() -> Int32 {
            execute(executable, arguments: arguments, environment: child, replace: true)
        }
        guard interactive(arguments, program: program), isatty(STDIN_FILENO) != 0, isatty(STDOUT_FILENO) != 0,
            tcgetpgrp(STDIN_FILENO) == getpgrp(),
            let value = environment[terminalID], let terminal = UUID(uuidString: value), value == terminal.uuidString,
            let pane = environment["TMUX_PANE"], pane.wholeMatch(of: /%[0-9]{1,10}/) != nil,
            let tool = environment[tmux], tool.hasPrefix("/")
        else { return plain() }

        let id = UUID()
        let store = AgentActivityStore(support: WorkspaceStore())
        let mode: ObservationMode
        var flags: [String] = []
        if !AgentActivityStore.supports(program, executable: executable, environment: child) {
            mode = .unsupported
        } else if let config = try? store.prepare(id: id, program: program) {
            mode = .hooks
            if program == .codex {
                flags = arguments.contains("--no-daemon") ? ["-c", config] : ["--no-daemon", "-c", config]
            } else {
                flags = ["--plugin-dir", config]
            }
        } else {
            mode = .unavailable
        }
        let agent = Self(id: id, program: program, pid: getpid(), observation: mode)
        guard agent.publish(true, tool: tool, terminal: terminal, pane: pane, environment: environment) else {
            if mode == .hooks { store.retire(id: id, program: program) }
            return plain()
        }
        if mode == .hooks && program == .codex { child[AgentActivityStore.route] = id.uuidString }
        defer {
            _ = agent.publish(false, tool: tool, terminal: terminal, pane: pane, environment: environment)
            if mode == .hooks { store.retire(id: id, program: program) }
        }
        return execute(executable, arguments: flags + arguments, environment: child, replace: false)
    }

    private func publish(
        _ active: Bool, tool: String, terminal: UUID, pane: String, environment: [String: String]
    ) -> Bool {
        let socket = "aw-" + terminal.uuidString.lowercased()
        let owned = "#{==:#{@agent-workspace-v1},\(socket)}"
        let enabled = "#{==:#{@aw-activity-v1},terminal}"
        let condition = active ? "#{&&:\(owned),\(enabled)}" : "#{&&:\(owned),#{==:#{\(Self.option)},\(marker)}}"
        // Only canonical UUIDs, numeric pane IDs and enum values enter tmux syntax.
        let change =
            active ? "set-option -p -t \(pane) \(Self.option) \(marker)" : "set-option -pu -t \(pane) \(Self.option)"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.environment = TerminalLaunch.clientEnvironment(environment)
        process.arguments = [
            "-N", "-L", socket, "if-shell", "-F", "-t", pane, condition, change + " ; display-message -p updated",
        ]
        guard let result = try? CommandOutput(process, timeout: 1, limit: 1024) else { return false }
        return result.status == 0 && result.stdout == Data("updated\n".utf8)
    }

    private static func execute(
        _ executable: String, arguments: [String], environment: [String: String], replace: Bool
    ) -> Int32 {
        var argv = ([executable] + arguments).map { strdup($0) } + [nil]
        var envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for value in argv + envp { free(value) }
        }
        if replace {
            execve(executable, &argv, &envp)
            return 126
        }
        var pid: pid_t = 0
        guard posix_spawn(&pid, executable, nil, nil, &argv, &envp) == 0 else { return 126 }
        // The child already inherited the shell's signal dispositions. Let it
        // handle interrupts and wait for its actual exit before retiring hooks.
        signal(SIGINT, SIG_IGN)
        signal(SIGQUIT, SIG_IGN)
        signal(SIGHUP, SIG_IGN)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 {
            if errno != EINTR { return 1 }
        }
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }
}
