import Darwin
import Foundation
import Testing

@testable import AgentWorkspace

@Test func acceptsOriginalTaskMetadataAndOnlyCanonicalJiraReferences() throws {
    let socket = "aw-" + UUID().uuidString.lowercased()
    func parse(_ value: String) -> WorkspaceTask? {
        let output = "workspace\t0\t0\t\(socket)\t\(value)\tShell\tL3RtcA==\n"
        return WorkspaceSession.parse(socket: socket, output: output)?.task
    }
    #expect(parse("LOCAL-01") == .explore)
    #expect(parse("LOCAL-02") == .investigate)
    #expect(parse("LOCAL-03") == .change)
    let cloud = UUID()
    let issue = WorkspaceTask(cloudID: cloud, issueID: 87)
    #expect(parse(issue.id) == WorkspaceTask(cloudID: cloud, issueID: 87))
    #expect(issue != WorkspaceTask(cloudID: UUID(), issueID: 87))
    #expect(issue != WorkspaceTask(cloudID: cloud, issueID: 88))
    for value in ["LOCAL-04", "DEV-17", "jira-v1-", issue.id.uppercased(), issue.id + ";", issue.id + "\t"] {
        #expect(parse(value) == nil)
    }
}

struct PrivateTmux: Sendable {
    private static let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
    static let available = TerminalLaunch.find("tmux", in: path) != nil

    // Keep the socket path below Darwin's sockaddr_un limit, even with the UUID label.
    let folder = URL(fileURLWithPath: "/tmp/aw-test-\(UUID().uuidString.prefix(12))")
    let environment: [String: String]
    let manager: SessionManager
    let size: TerminalSize
    private let executable: URL

    init() throws {
        executable = URL(fileURLWithPath: try #require(TerminalLaunch.find("tmux", in: Self.path)))
        size = try #require(TerminalSize(columns: 90, rows: 25))
        environment = ["SHELL": "/bin/sh", "HOME": folder.path, "TMUX_TMPDIR": folder.path, "PATH": Self.path]
        manager = SessionManager(
            environment: environment, store: WorkspaceStore(location: folder.appendingPathComponent("Support")))
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    func cleanup() {
        let sockets = folder.appendingPathComponent("tmux-\(getuid())")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: sockets.path)) ?? []
        for socket in names where WorkspaceSession.socketID(socket) != nil {
            _ = try? command(socket, ["kill-session", "-t", "=workspace"])
        }
        try? FileManager.default.removeItem(at: folder)
    }

    func start(_ task: WorkspaceTask, in directory: URL? = nil) async throws -> WorkspaceSession {
        try await manager.start(task: task, program: .shell, directory: directory ?? folder, size: size)
    }

    func pid(_ session: WorkspaceSession) throws -> String {
        try command(session.socket, ["display-message", "-p", "-t", "=workspace:", "#{pane_pid}"])
    }

    @discardableResult
    func command(_ socket: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        process.environment = environment
        process.arguments = ["-N", "-L", socket] + arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw LaunchError.unavailable }
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .newlines)
    }
}

@Suite(.enabled(if: PrivateTmux.available, "Requires tmux on PATH"))
struct SessionTests {
    @Test @MainActor func resumesJiraAndLocalShellsWithoutJiraAndStopsOnlyOne() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let task = WorkspaceTask(cloudID: UUID(), issueID: 12345)
        let issue = try await tmux.start(task)
        let local = try await tmux.start(.change)
        let issuePID = try tmux.pid(issue)
        let localPID = try tmux.pid(local)
        let metadata = try tmux.command(issue.socket, ["show-options", "-v", "-t", "=workspace:", "@aw-task"])
        #expect(metadata == task.id)
        #expect(!issue.attachCommand.contains(metadata))

        let terminal = TerminalController(manager: SessionManager(environment: tmux.environment))
        defer { terminal.detach() }
        await terminal.refresh()
        let restored = try #require(terminal.sessions.first { $0.task == task })
        terminal.resume(restored)
        var output = Data()
        await terminal.connect(terminal.connectionID, size: tmux.size) { output.append($0) }
        terminal.send(Data("echo resumed:$$\r".utf8), for: terminal.connectionID)
        try await waitUntil { String(decoding: output, as: UTF8.self).contains("resumed:\(issuePID)") }
        await terminal.stop(restored)
        #expect(try await tmux.manager.discover().map(\.id) == [local.id])
        #expect(try tmux.pid(local) == localPID)
    }

    @Test func reconcilesOnlyOwnedLiveSessionsAndRechecksBeforeActing() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let work = tmux.folder.appendingPathComponent("folder #() ' ; $(pwd)\t\n")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        let first = try await tmux.start(.investigate, in: work)
        let second = try await tmux.start(.explore)
        let ended = try await tmux.start(.change)
        try await tmux.manager.stop(ended)
        let pid = try tmux.pid(second)
        try tmux.command(second.socket, ["set-option", "-u", "-t", "=workspace:", "@agent-workspace-v1"])

        let reopened = SessionManager(environment: tmux.environment)
        let live = try await reopened.discover()
        try #require(live.count == 1)
        #expect(live[0].id == first.id)
        #expect(live[0].task == .investigate)
        #expect(live[0].program == .shell)
        #expect(live[0].directory.path == work.path)
        #expect(!live[0].attachCommand.contains(work.path))
        await #expect(throws: LaunchError.unavailable) { try await reopened.stop(second) }
        #expect(try tmux.pid(second) == pid)

        try tmux.command(first.socket, ["set-option", "-t", "=workspace:", "@agent-workspace-v1", second.socket])
        #expect(try await reopened.discover().isEmpty)
        await #expect(throws: LaunchError.unavailable) { try await reopened.attachment(to: first) }
        await #expect(throws: LaunchError.unavailable) { try await reopened.stop(first) }
    }

    @Test func restartPreflightsOriginalDirectoryAndOnlyReplacesItsTarget() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let work = tmux.folder.appendingPathComponent("original")
        let moved = tmux.folder.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        let first = try await tmux.start(.explore, in: work)
        let second = try await tmux.start(.investigate)
        let firstPID = try tmux.pid(first)
        let secondPID = try tmux.pid(second)
        try FileManager.default.moveItem(at: work, to: moved)
        await #expect(throws: LaunchError.directory(work.path)) {
            try await tmux.manager.start(
                task: first.task, program: first.program, directory: first.directory, size: tmux.size, replacing: first)
        }
        #expect(try tmux.pid(first) == firstPID)
        _ = try await tmux.manager.attachment(to: first)
        try FileManager.default.moveItem(at: moved, to: work)
        let replacement = try await tmux.manager.start(
            task: first.task, program: first.program, directory: first.directory, size: tmux.size, replacing: first)
        #expect(replacement.id != first.id)
        #expect(try tmux.pid(replacement) != firstPID)
        #expect(try tmux.pid(second) == secondPID)
        try await tmux.manager.stop(replacement)
        #expect(try await tmux.manager.discover().map(\.id) == [second.id])
        #expect(try tmux.pid(second) == secondPID)
    }

    @Test @MainActor func resumeNeedsOnlyTmuxAndAnExternalExitReconcilesWithoutRelaunch() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let session = try await tmux.start(.explore)
        let pid = try tmux.pid(session)
        var externalOutput = Data()
        let external = try PTYClient(
            process: try await tmux.manager.attachment(to: session), size: tmux.size,
            render: { externalOutput.append($0) }, completion: { _ in })
        defer { external.detach() }
        try await waitUntil { !externalOutput.isEmpty }

        var environment = tmux.environment
        environment["SHELL"] = tmux.folder.appendingPathComponent("missing-shell").path
        let terminal = TerminalController(manager: SessionManager(environment: environment))
        defer { terminal.detach() }
        await terminal.refresh()
        let reopened = try #require(terminal.sessions.first)
        #expect(reopened.clients == 1)
        terminal.resume(reopened)
        var output = Data()
        await terminal.connect(terminal.connectionID, size: tmux.size) { output.append($0) }
        try await waitUntil { !output.isEmpty }
        await terminal.restart(reopened)
        #expect(terminal.errorMessage != nil)
        #expect(terminal.phase == .attached)
        #expect(terminal.selected?.clients == 2)

        external.send(Data("echo shared:$$\r".utf8))
        try await waitUntil { String(decoding: output, as: UTF8.self).contains("shared:\(pid)") }
        external.send(Data("exit\r".utf8))
        try await waitUntil { terminal.phase == .idle && terminal.sessions.isEmpty }
        #expect(try await tmux.manager.discover().isEmpty)
    }

    @Test @MainActor func switchRejectsStaleCallbacksAndResumePreservesShellState() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let first = try await tmux.start(.explore)
        let second = try await tmux.start(.investigate)
        let pid = try tmux.pid(first)
        let terminal = TerminalController(manager: tmux.manager)
        defer { terminal.detach() }
        await terminal.refresh()
        terminal.resume(first)
        let old = terminal.connectionID
        var output = Data()
        await terminal.connect(old, size: tmux.size) { output.append($0) }
        try await waitUntil { !output.isEmpty }
        terminal.send(Data("value=one; echo $$:$value\r".utf8), for: old)
        try await waitUntil { String(decoding: output, as: UTF8.self).contains("\(pid):one") }

        terminal.resume(second)
        let current = terminal.connectionID
        var other = Data()
        await terminal.connect(current, size: tmux.size) { other.append($0) }
        try await waitUntil { !other.isEmpty }
        terminal.send(Data("value=leaked\r".utf8), for: old)
        terminal.resize(to: try #require(TerminalSize(columns: 41, rows: 11)), for: old)
        terminal.clientExited(.success(1), for: old)
        terminal.rendererFailed(for: old)
        await terminal.stop(first)
        #expect(terminal.phase == .attached)
        #expect(terminal.selectedID == second.id)
        #expect(terminal.size == tmux.size)
        terminal.send(Data("echo ${value:-clean}:$$; stty size\r".utf8), for: current)
        let otherPID = try tmux.pid(second)
        try await waitUntil {
            let text = String(decoding: other, as: UTF8.self)
            return text.contains("clean:\(otherPID)") && text.contains("25 90")
        }

        terminal.select(.change)
        #expect(terminal.phase == .idle)
        #expect(try await tmux.manager.discover().count == 2)
        terminal.resume(first)
        output.removeAll()
        await terminal.connect(terminal.connectionID, size: tmux.size) { output.append($0) }
        try await waitUntil { !output.isEmpty }
        terminal.send(Data("echo back:$value:$$\r".utf8), for: terminal.connectionID)
        try await waitUntil { String(decoding: output, as: UTF8.self).contains("back:one:\(pid)") }
        await terminal.openInGhostty(first, application: nil)
        #expect(terminal.errorMessage?.contains("Copy Attach Command") == true)
        terminal.rendererFailed(for: terminal.connectionID)
        #expect(terminal.needsReload)
        #expect(try tmux.pid(first) == pid)
        try tmux.command(first.socket, ["kill-session", "-t", "=workspace"])
        await terminal.refresh()
        #expect(terminal.selected == nil)
        #expect(terminal.sessions.map(\.id) == [second.id])
    }
}
