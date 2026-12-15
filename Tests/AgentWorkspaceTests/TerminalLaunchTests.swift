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

    @Test(arguments: [Program.codex, .copilot])
    func resolvesLoginToolsWithoutInterpretingPaths(_ program: Program) throws {
        let tools = folder.appendingPathComponent("tools ' #() ; $user")
        let work = folder.appendingPathComponent("task #() ; $(pwd)")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        let name = try #require(program.executable)
        for tool in ["tmux", name] {
            try FileManager.default.createSymbolicLink(
                atPath: tools.appendingPathComponent(tool).path, withDestinationPath: "/bin/sh")
        }

        let launch = try TerminalLaunch(
            task: .explore, program: program, directory: work,
            environment: ["SHELL": "/bin/zsh", "PATH": "/usr/bin:/bin", "TMUX": "other", "TMUX_PANE": "%1"],
            loginPath: { _ in tools.path })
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

    @Test func shellDoesNotRequireAgentsOrLoginProbeWhenTmuxIsAvailable() throws {
        try FileManager.default.createSymbolicLink(
            atPath: folder.appendingPathComponent("tmux").path, withDestinationPath: "/bin/sh")
        let launch = try TerminalLaunch(
            task: .explore, program: .shell, directory: folder,
            environment: ["SHELL": "/bin/zsh", "PATH": folder.path],
            loginPath: { _ in throw LaunchError.loginPath })
        #expect(launch.paneArguments == ["/bin/zsh", "-il"])
    }

    @Test func reportsMissingToolsAndSkipsDirectoriesAndNonExecutables() throws {
        let env = ["SHELL": "/bin/zsh", "PATH": ".::\(folder.path)"]
        #expect(throws: LaunchError.missing("tmux")) {
            try TerminalLaunch(
                task: .change, program: .shell, directory: folder, environment: env, loginPath: { _ in "" })
        }
        try FileManager.default.createSymbolicLink(
            atPath: folder.appendingPathComponent("tmux").path, withDestinationPath: "/bin/sh")
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("codex"), withIntermediateDirectories: false)
        try Data().write(to: folder.appendingPathComponent("copilot"))
        #expect(throws: LaunchError.missing("codex")) {
            try TerminalLaunch(
                task: .change, program: .codex, directory: folder, environment: env, loginPath: { _ in "" })
        }
        #expect(throws: LaunchError.missing("copilot")) {
            try TerminalLaunch(
                task: .change, program: .copilot, directory: folder, environment: env, loginPath: { _ in "" })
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
