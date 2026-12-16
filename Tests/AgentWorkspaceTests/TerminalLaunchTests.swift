import Foundation
import Testing

@testable import AgentWorkspace

final class TerminalLaunchTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    @Test(.enabled(if: PrivateTmux.available), arguments: [Program.codex, .copilot])
    func startsAgentWithoutRunningUserShell(_ program: Program) async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let fixture = try GitFixture()
        let repo = try LocalRepository(path: fixture.repository.path)
        let shell = tmux.folder.appendingPathComponent("user-shell")
        let marker = tmux.folder.appendingPathComponent("shell-ran")
        try fixture.script(shell, ": > '\(marker.path)'\nexec /bin/sh \"$@\"")
        let name = try #require(program.executable)
        try fixture.script(tmux.folder.appendingPathComponent(name), "echo agent-ready\nexec /bin/cat")
        var env = tmux.environment
        env["SHELL"] = shell.path
        env["PATH"] = tmux.folder.path + ":" + (env["PATH"] ?? "")

        let session = try await fixture.manager(environment: env).start(
            task: WorkspaceTask(repository: repo), program: program, plan: .checkout(repo), size: tmux.size)
        try await waitUntil {
            (try? tmux.command(session.socket, ["capture-pane", "-pt", "=workspace:"]))?.contains("agent-ready") == true
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test(arguments: [Program.codex, .copilot])
    func resolvesLocalToolsFromFinderWithoutInterpretingPaths(_ program: Program) throws {
        let home = folder.appendingPathComponent("home ' #() ; $user")
        let tools = home.appendingPathComponent(".local/bin")
        let work = folder.appendingPathComponent("task #() ; $(pwd)")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        let name = try #require(program.executable)
        for tool in ["tmux", name] {
            try FileManager.default.createSymbolicLink(
                atPath: tools.appendingPathComponent(tool).path, withDestinationPath: "/bin/sh")
        }

        let env = TerminalLaunch.appEnvironment([
            "HOME": home.path, "SHELL": "/bin/zsh", "PATH": "/usr/bin:/bin", "TMUX": "other", "TMUX_PANE": "%1",
        ])
        let launch = try TerminalLaunch(task: .explore, program: program, directory: work, environment: env)
        let client = launch.create(
            config: folder.appendingPathComponent("tmux.conf"), size: try #require(TerminalSize(columns: 80, rows: 24)))
        #expect(client.currentDirectoryURL?.path == work.path)
        #expect(client.executableURL?.path == tools.appendingPathComponent("tmux").path)
        #expect(client.environment?["AGENT_WORKSPACE_CLI"] == tools.appendingPathComponent(name).path)
        #expect(client.environment?["TMUX"] == nil)
        #expect(client.environment?["TMUX_PANE"] == nil)
        let arguments = try #require(client.arguments)
        #expect(!arguments.contains { $0.contains(work.path) || $0.contains(tools.path) })
    }

    @Test func shellStartsAnInteractiveLoginWithoutRequiringAgents() throws {
        try FileManager.default.createSymbolicLink(
            atPath: folder.appendingPathComponent("tmux").path, withDestinationPath: "/bin/sh")
        let launch = try TerminalLaunch(
            task: .explore, program: .shell, directory: folder,
            environment: ["SHELL": "/bin/zsh", "PATH": folder.path])
        #expect(launch.paneArguments == ["/bin/zsh", "-il"])
    }

    @Test func reportsMissingToolsAndSkipsDirectoriesAndNonExecutables() throws {
        let env = ["SHELL": "/bin/zsh", "PATH": ".::\(folder.path)"]
        #expect(throws: LaunchError.missing("tmux")) {
            try TerminalLaunch(task: .change, program: .shell, directory: folder, environment: env)
        }
        try FileManager.default.createSymbolicLink(
            atPath: folder.appendingPathComponent("tmux").path, withDestinationPath: "/bin/sh")
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("codex"), withIntermediateDirectories: false)
        try Data().write(to: folder.appendingPathComponent("copilot"))
        #expect(throws: LaunchError.missing("codex")) {
            try TerminalLaunch(task: .change, program: .codex, directory: folder, environment: env)
        }
        #expect(throws: LaunchError.missing("copilot")) {
            try TerminalLaunch(task: .change, program: .copilot, directory: folder, environment: env)
        }
    }

    @Test func rejectsInvalidWorkingDirectoryAndShellBeforeLookup() {
        let missing = folder.appendingPathComponent("deleted")
        #expect(throws: LaunchError.directory(missing.path)) {
            try TerminalLaunch(task: .explore, program: .shell, directory: missing)
        }
        #expect(throws: LaunchError.shell("relative")) {
            try TerminalLaunch(task: .explore, program: .shell, directory: folder, environment: ["SHELL": "relative"])
        }
    }
}
