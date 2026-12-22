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

@Test func missingOrInvalidNamesKeepTheProgramAndOtherSessionMetadata() throws {
    let socket = "aw-" + UUID().uuidString.lowercased()
    let metadata = "workspace\t0\t0\t\(socket)\tLOCAL-01\tGitHub Copilot\tL3RtcA==\t\thooks\treview"
    let control = Data("name\0suffix".utf8).base64EncodedString()
    for suffix in ["", "\t", "\tinvalid!", "\t\(control)"] {
        let session = try #require(WorkspaceSession.parse(socket: socket, output: metadata + suffix + "\n"))
        #expect(session.displayName == "GitHub Copilot")
        #expect(session.observation == .hooks && session.workflowStep == .review)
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

    // Construct old tmux metadata directly. New app launches always require a scoped repository plan.
    func startLegacy(_ task: WorkspaceTask, in directory: URL? = nil, worktreeID: UUID? = nil) async throws
        -> WorkspaceSession
    {
        let launch = try TerminalLaunch(
            task: task, program: .shell, directory: directory ?? folder, worktreeID: worktreeID,
            environment: environment)
        let process = launch.create(config: try #require(Assets.tmux), size: size)
        try #require(try CommandOutput(process, timeout: 2).status == 0)
        let sessions = try await manager.discover()
        return try #require(sessions.first(where: launch.session.matches))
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

// Hold each selected discovery worker at its first result, even after cancellation.
final class DiscoveryProbeGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var armed: Set<String> = []
    private var held: Set<String> = []
    private var released: Set<String> = []
    private var holds: [String: Int] = [:]
    private var active = 0
    private var peak = 0
    private var queueIDs: Set<ObjectIdentifier> = []
    private var queueLimits: Set<Int> = []

    func arm(_ sockets: [String]) {
        condition.lock()
        defer { condition.unlock() }
        armed = Set(sockets)
        peak = 0
        queueIDs.removeAll()
        queueLimits.removeAll()
    }

    var holding: Set<String> {
        condition.lock()
        defer { condition.unlock() }
        return held
    }

    func holding(_ socket: String, forVisit visit: Int) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return held.contains(socket) && holds[socket] == visit
    }

    var maximumActive: Int {
        condition.lock()
        defer { condition.unlock() }
        return peak
    }

    var usedSingleTwoWorkerQueue: Bool {
        condition.lock()
        defer { condition.unlock() }
        return queueIDs.count == 1 && queueLimits == [2]
    }

    func didProbe(_ socket: String) {
        condition.lock()
        active += 1
        peak = max(peak, active)
        if let queue = OperationQueue.current {
            queueIDs.insert(ObjectIdentifier(queue))
            queueLimits.insert(queue.maxConcurrentOperationCount)
        } else {
            queueLimits.insert(0)
        }
        defer {
            active -= 1
            condition.unlock()
        }
        guard armed.remove(socket) != nil else { return }
        held.insert(socket)
        holds[socket, default: 0] += 1
        let deadline = Date().addingTimeInterval(10)
        while !released.contains(socket) && condition.wait(until: deadline) {}
        held.remove(socket)
        released.remove(socket)
    }

    func release(_ socket: String) {
        condition.lock()
        released.insert(socket)
        condition.broadcast()
        condition.unlock()
    }

    func releaseAll() {
        condition.lock()
        released.formUnion(held)
        armed.removeAll()
        condition.broadcast()
        condition.unlock()
    }
}

@Suite(.enabled(if: PrivateTmux.available, "Requires tmux on PATH"))
struct SessionTests {
    @Test @MainActor func discoveryReportsAReplacedSocketAsUnknown() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let session = try await tmux.startLegacy(.explore)
        let gate = DiscoveryProbeGate()
        gate.arm([session.socket])
        let manager = SessionManager(environment: tmux.environment, discoveryDidProbe: gate.didProbe)
        let read = Task { try await manager.discoverWithGaps(previous: [session]) }
        defer { gate.releaseAll() }
        try await waitUntil { gate.holding == [session.socket] }

        let socket = tmux.folder.appendingPathComponent("tmux-\(getuid())").appendingPathComponent(session.socket)
        let original = try #require(SocketFingerprint.read(socket.path))
        let server = try #require(Int32(tmux.command(session.socket, ["display-message", "-p", "#{pid}"])))
        try #require(server > 1)
        let oldSocket = socket.appendingPathExtension("old")
        try FileManager.default.moveItem(at: socket, to: oldSocket)
        defer {
            if SocketFingerprint.read(socket.path) == nil {
                try? FileManager.default.moveItem(at: oldSocket, to: socket)
            }
        }
        try #require(kill(server, SIGUSR1) == 0)
        try await waitUntil {
            guard let replacement = SocketFingerprint.read(socket.path) else { return false }
            return replacement.identity != original.identity
        }
        gate.releaseAll()
        let gap = try await read.value
        #expect(gap.sessions.isEmpty)
        #expect(gap.unknown == [session.id])
        #expect(try await manager.discover().contains(where: session.matches))
    }

    @Test @MainActor func namesFollowIndividualPanesWithoutSwitchingOrRestartingThem() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let first = try await tmux.startLegacy(.investigate)
        let second = try await tmux.startLegacy(.investigate)
        let pid = try tmux.pid(second)
        let terminal = TerminalController(manager: tmux.manager)
        defer { terminal.detach() }
        await terminal.refresh()
        terminal.resume(first)
        let connection = terminal.connectionID
        await terminal.connect(connection, size: tmux.size) { _ in }
        try #require(terminal.phase == .attached)

        let title = "S\u{f8}k / API; '#{pane_pid}'"
        await terminal.rename(second, to: "  \(title)  ")
        #expect(terminal.sessions.first(where: second.matches)?.displayName == title)
        #expect(terminal.selected?.customName == nil && terminal.selectedID == first.id)
        #expect(try tmux.pid(second) == pid)
        await terminal.rename(first, to: "UI\nreview")
        #expect(terminal.selected?.displayName == "UI review")
        #expect(terminal.phase == .attached && terminal.connectionID == connection)
        terminal.detach()

        let reopened = TerminalController(manager: SessionManager(environment: tmux.environment))
        await reopened.refresh()
        let restored = try #require(reopened.sessions.first(where: second.matches))
        #expect(restored.displayName == title && restored.attachCommand == second.attachCommand)
        await reopened.rename(restored, to: " \t ")
        await reopened.refresh()
        #expect(reopened.sessions.first(where: second.matches)?.displayName == "Terminal")
        #expect(reopened.sessions.first(where: first.matches)?.displayName == "UI review")
    }

    @Test @MainActor func workflowMarksFollowIndividualSessionsAcrossSwitchesAndRediscovery() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let fixture = try GitFixture()
        let manager = fixture.manager(environment: tmux.environment)
        let terminal = TerminalController(manager: manager)
        await terminal.selectRepository(at: fixture.repository)
        let task = terminal.task
        terminal.resize(to: tmux.size, for: terminal.connectionID)
        await terminal.markWorkflowStep(.review, task: task, sessionID: nil)
        await terminal.start(terminal.launchRequest())
        let first = try #require(terminal.selected)
        #expect(first.workflowStep == .review)

        terminal.select(task)
        terminal.resize(to: tmux.size, for: terminal.connectionID)
        await terminal.start(terminal.launchRequest())
        let second = try #require(terminal.selected)
        #expect(second.workflowStep == nil)
        await terminal.markWorkflowStep(.plan, task: task, sessionID: second.id)
        #expect(terminal.workflowStep == .plan)
        terminal.resume(first)
        await terminal.markWorkflowStep(.verify, task: task, sessionID: second.id)
        #expect(terminal.workflowStep == .review)
        terminal.detach()
        await terminal.markWorkflowStep(.investigate, task: task, sessionID: first.id)

        let reopened = TerminalController(manager: manager)
        await reopened.refresh()
        let restored = try #require(reopened.sessions.first(where: first.matches))
        #expect(restored.workflowStep == .investigate)
        #expect(reopened.sessions.first(where: second.matches)?.workflowStep == .plan)
        reopened.resume(restored)
        await reopened.markWorkflowStep(nil, task: task, sessionID: first.id)
        await reopened.refresh()
        #expect(reopened.selectedID == first.id && reopened.workflowStep == nil)
        #expect(reopened.sessions.first(where: second.matches)?.workflowStep == .plan)
    }

    @Test @MainActor func resumesJiraAndLocalShellsWithoutJiraAndStopsOnlyOne() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let task = WorkspaceTask(cloudID: UUID(), issueID: 12345)
        let issue = try await tmux.startLegacy(task)
        let local = try await tmux.startLegacy(.change)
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
        let first = try await tmux.startLegacy(.investigate, in: work)
        let second = try await tmux.startLegacy(.explore)
        let ended = try await tmux.startLegacy(.change)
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
        await #expect(throws: LaunchError.unavailable) { try await reopened.rename(first, to: "Other") }
        await #expect(throws: LaunchError.unavailable) { try await reopened.stop(first) }
    }

    @Test func restartPreflightsOriginalDirectoryAndOnlyReplacesItsTarget() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let fixture = try GitFixture()
        let work = fixture.repository
        let moved = fixture.root.appendingPathComponent("moved")
        let repo = try LocalRepository(path: work.path)
        let task = WorkspaceTask(repository: repo)
        let first = try await tmux.manager.start(task: task, program: .shell, plan: .checkout(repo), size: tmux.size)
        let second = try await tmux.manager.start(
            task: WorkspaceTask.investigate.scoped(to: task), program: .shell, plan: .checkout(repo), size: tmux.size)
        let firstPID = try tmux.pid(first)
        let secondPID = try tmux.pid(second)
        try FileManager.default.moveItem(at: work, to: moved)
        await #expect(throws: WorkspaceError.stale) {
            try await tmux.manager.restart(first, size: tmux.size, observe: false)
        }
        #expect(try tmux.pid(first) == firstPID)
        _ = try await tmux.manager.attachment(to: first)
        try FileManager.default.moveItem(at: moved, to: work)
        let replacement = try await tmux.manager.restart(first, size: tmux.size, observe: false)
        #expect(replacement.task == task)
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
        let fixture = try GitFixture()
        let repo = try LocalRepository(path: fixture.repository.path)
        let session = try await tmux.manager.start(
            task: WorkspaceTask(repository: repo), program: .shell, plan: .checkout(repo), size: tmux.size)
        let pid = try tmux.pid(session)
        var externalOutput = Data()
        let external = try PTYClient(
            process: try await tmux.manager.attachment(to: session), size: tmux.size,
            render: { externalOutput.append($0) }, completion: { _ in })
        defer { external.detach() }
        try await waitUntil { !externalOutput.isEmpty }

        var environment = tmux.environment
        let missing = tmux.folder.appendingPathComponent("missing-shell").path
        environment["SHELL"] = missing
        let terminal = TerminalController(manager: fixture.manager(environment: environment))
        defer { terminal.detach() }
        await terminal.refresh()
        let reopened = try #require(terminal.sessions.first)
        #expect(reopened.clients == 1)
        terminal.resume(reopened)
        var output = Data()
        await terminal.connect(terminal.connectionID, size: tmux.size) { output.append($0) }
        try await waitUntil { !output.isEmpty }
        await terminal.restart(reopened)
        #expect(terminal.errorMessage == LaunchError.shell(missing).localizedDescription)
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
        let first = try await tmux.startLegacy(.explore)
        let second = try await tmux.startLegacy(.investigate)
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
