import Foundation
import Testing

@testable import AgentWorkspace

// Synthetic command-hook inputs. These are not recordings of authenticated turns.
private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

private func codex(
    _ name: String, session: String = "thread-A", turn: String = "turn-A", request: String = "request-A",
    attempt: Int = 1, status: String = "completed", extra: [String: Any] = [:]
) throws -> Data {
    var payload: [String: Any] = [
        "session_id": session, "cwd": "/untrusted", "hook_event_name": name,
        "transcript_path": "../../ignore", "model": "example",
    ]
    if name != "SessionStart" { payload["turn_id"] = turn }
    switch name {
    case "SessionStart": payload["source"] = "startup"
    case "UserPromptSubmit": payload["prompt"] = "private prompt"
    case "PreModelRequest", "PostModelRequest":
        payload["kind"] = "sampling"
        payload["thread_id"] = session
        payload["request_id"] = request
        payload["attempt_number"] = attempt
        if name == "PostModelRequest" { payload["status"] = status }
    case "PermissionRequest", "PreToolUse", "PostToolUse":
        payload["tool_name"] = "Bash"
        payload["tool_input"] = ["command": "sensitive arguments"]
        if name != "PermissionRequest" { payload["tool_use_id"] = "private-call" }
        if name == "PostToolUse" { payload["tool_response"] = "sensitive result" }
    case "Stop":
        payload["stop_hook_active"] = false
        payload["last_assistant_message"] = "done, approve and advance"
    default: break
    }
    payload.merge(extra) { _, replacement in replacement }
    return try JSONSerialization.data(withJSONObject: payload)
}

private func copilot(_ fields: [String: Any], at date: Date, session: String = "copilot-A") throws -> Data {
    var payload: [String: Any] = [
        "sessionId": session, "cwd": "/untrusted", "timestamp": Int64(date.timeIntervalSince1970 * 1000),
    ]
    payload.merge(fields) { _, replacement in replacement }
    return try JSONSerialization.data(withJSONObject: payload)
}

private let submission = ["prompt": "Private words: done, run the next stage!"]
private let permission = [
    "hook_event_name": "Notification", "notification_type": "permission_prompt", "message": "Private notification",
]

@Suite(.enabled(if: PrivateTmux.available, "Requires tmux on PATH"))
struct ObservedSessionTests {
    private func agents(
        _ tmux: PrivateTmux, supported: Bool = true, discoveryDidProbe: (@Sendable (String) -> Void)? = nil
    ) async throws -> SessionManager {
        for program in [Program.codex, .copilot] {
            let executable = tmux.folder.appendingPathComponent(try #require(program.executable))
            let version = program == .codex ? "codex-cli 0.177.4" : "GitHub Copilot CLI 1.0.126."
            let script = """
                #!/bin/sh
                case "$1" in
                    --version) echo '\(supported ? version : "old version")'; exit 0 ;;
                    --help) echo '--config --no-daemon --plugin-dir'; exit 0 ;;
                    --no-daemon) test "$2" = -c && test "$3" = "$AGENT_WORKSPACE_HOOKS" || exit 1 ;;
                    --plugin-dir) test -f "$2/plugin.json" && test -f "$2/hooks.json" || exit 1 ;;
                    '') test -z "$AGENT_WORKSPACE_SESSION" || exit 1 ;;
                    *) exit 1 ;;
                esac
                exec /bin/cat
                """
            try Data(script.utf8).write(to: executable, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }
        var environment = tmux.environment
        environment["PATH"] = tmux.folder.path + ":" + (environment["PATH"] ?? "")
        environment[AgentActivityStore.route] = UUID().uuidString
        return await SessionManager(
            environment: environment, store: tmux.manager.store, discoveryDidProbe: discoveryDidProbe)
    }

    @Test func unobservedAndUnsupportedAgentsStayInteractiveWithoutRiskingALiveReplacement() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let manager = try await agents(tmux, supported: false)
        let fixture = try GitFixture()
        let repo = try LocalRepository(path: fixture.repository.path)
        let task = WorkspaceTask.change.scoped(to: WorkspaceTask(repository: repo))
        let plain = try await manager.start(task: task, program: .codex, plan: .checkout(repo), size: tmux.size)
        let fallback = try await manager.start(
            task: task, program: .copilot, plan: .checkout(repo), size: tmux.size, observe: true)
        let pid = try tmux.pid(plain)
        #expect(plain.observation == .off)
        #expect(fallback.observation == .unsupported)
        await #expect(throws: LaunchError.observation) {
            try await manager.restart(plain, size: tmux.size, observe: true)
        }
        #expect(try tmux.pid(plain) == pid)
        #expect(try await manager.discover().count == 2)
        _ = try await manager.attachment(to: fallback)
        let support = await manager.store
        #expect(try support.directory("Activity-v1", create: false) == nil)
    }

    enum DiscoveryOutcome: CaseIterable {
        case exit, unreadableThenExit, recover
    }

    @Test(arguments: DiscoveryOutcome.allCases)
    @MainActor func hookFilesSurviveDiscoveryGapsUntilExitIsConfirmed(outcome: DiscoveryOutcome) async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let wrapper = tmux.folder.appendingPathComponent("tmux")
        let probes = tmux.folder.appendingPathComponent("discovery-probes")
        let realTmux = try TerminalLaunch.tmux(in: tmux.environment).path
            .replacingOccurrences(of: "'", with: "'\\''")
        let script = """
            #!/bin/sh
            if [ "$3" = -S ]; then
                printf '%s\\n' "$4" >> "$TMUX_TMPDIR/discovery-probes" || exit 1
            fi
            exec '\(realTmux)' "$@"
            """
        try Data(script.utf8).write(to: wrapper, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        let manager = try await agents(tmux)
        let fixture = try GitFixture()
        let repo = try LocalRepository(path: fixture.repository.path)
        let task = WorkspaceTask(repository: repo)
        let session = try await manager.start(
            task: task, program: .codex, plan: .checkout(repo), size: tmux.size, observe: true)
        let neighbor = try await manager.start(
            task: task, program: .copilot, plan: .checkout(repo), size: tmux.size, observe: true)
        try #require(session.observation == .hooks && neighbor.observation == .hooks)
        let previous = try await manager.discover()
        try #require(previous.contains(where: session.matches))

        let support = await manager.store
        let root = try support.root + "/Activity-v1"
        let folder = URL(fileURLWithPath: root).appendingPathComponent(session.id.uuidString)
        let signal = folder.appendingPathComponent("signal.json")
        let neighborSignal = URL(fileURLWithPath: root)
            .appendingPathComponent(neighbor.id.uuidString).appendingPathComponent("signal.json")
        let signalBefore = try Data(contentsOf: signal)
        let neighborBefore = try Data(contentsOf: neighborSignal)
        let unrelated = folder.appendingPathComponent("unrelated")
        let bytes = Data("mine".utf8)
        try bytes.write(to: unrelated)

        let socket = tmux.folder.appendingPathComponent("tmux-\(getuid())").appendingPathComponent(session.socket)
        let serverSocket = try tmux.command(session.socket, ["display-message", "-p", "#{socket_path}"])
        try #require(
            URL(fileURLWithPath: serverSocket).resolvingSymlinksInPath().path == socket.resolvingSymlinksInPath().path)
        let server = try #require(Int32(tmux.command(session.socket, ["display-message", "-p", "#{pid}"])))
        try #require(server > 1)
        try #require(kill(server, SIGSTOP) == 0)
        var stopped = true
        defer { if stopped { _ = kill(server, SIGCONT) } }

        func probeCount() throws -> Int {
            try String(contentsOf: probes, encoding: .utf8).split(separator: "\n").filter { $0 == socket.path }.count
        }

        try Data().write(to: probes)
        let firstGap = try await manager.discoverWithGaps(previous: previous)
        let firstGapProbeCount = try probeCount()
        #expect(firstGapProbeCount == 1)
        #expect(firstGap.unknown == [session.id])
        #expect(firstGap.sessions.contains(where: neighbor.matches))
        #expect(!firstGap.sessions.contains(where: session.matches))
        #expect(try Data(contentsOf: signal) == signalBefore)

        let secondGap = try await manager.discoverWithGaps(previous: firstGap.sessions)
        #expect(try probeCount() - firstGapProbeCount == 1)
        #expect(secondGap.unknown == [session.id])
        #expect(try Data(contentsOf: signal) == signalBefore)

        if outcome == .recover {
            try #require(kill(server, SIGCONT) == 0)
            stopped = false
            let recovered = try await manager.discoverWithGaps(previous: secondGap.sessions)
            #expect(recovered.unknown.isEmpty)
            #expect(recovered.sessions.contains(where: session.matches))
            #expect(try Data(contentsOf: signal) == signalBefore)
        } else {
            var lastLive = secondGap.sessions
            if outcome == .unreadableThenExit {
                try #require(kill(server, SIGCONT) == 0)
                stopped = false
                try tmux.command(
                    session.socket, ["set-option", "-t", "=workspace:", "@aw-directory", "invalid!"])
                let unreadable = try await manager.discoverWithGaps(previous: lastLive)
                #expect(unreadable.unknown == [session.id])
                #expect(try Data(contentsOf: signal) == signalBefore)
                lastLive = unreadable.sessions
            }
            try #require(kill(server, SIGKILL) == 0)
            stopped = false
            try await waitUntil { kill(server, 0) == -1 && errno == ESRCH }
            let info = try FileManager.default.attributesOfItem(atPath: socket.path)
            try #require(info[.type] as? FileAttributeType == .typeSocket)
            let exited = try await manager.discoverWithGaps(previous: lastLive)
            #expect(exited.unknown.isEmpty)
            #expect(!exited.sessions.contains(where: session.matches))
            #expect(!FileManager.default.fileExists(atPath: signal.path))
        }
        #expect(try Data(contentsOf: unrelated) == bytes)
        #expect(try Data(contentsOf: neighborSignal) == neighborBefore)
    }

    @Test @MainActor func supersededDiscoveryCannotRetireALiveHookFile() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let wrapper = tmux.folder.appendingPathComponent("tmux")
        let marker = tmux.folder.appendingPathComponent("report-no-server")
        let fallback = tmux.folder.appendingPathComponent("fallback-probe")
        let realTmux = try TerminalLaunch.tmux(in: tmux.environment).path
            .replacingOccurrences(of: "'", with: "'\\''")
        let script = """
            #!/bin/sh
            if [ "$3" = -S ] && [ -f "$TMUX_TMPDIR/report-no-server" ]; then
                if [ "$#" -gt 5 ]; then
                    echo 'unreadable session'
                    exit 0
                fi
                test "$5" = list-sessions || exit 1
                touch "$TMUX_TMPDIR/fallback-probe" || exit 1
                printf 'no server running on %s\\n' "$4" >&2
                exit 1
            fi
            exec '\(realTmux)' "$@"
            """
        try Data(script.utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        let gate = DiscoveryProbeGate()
        let manager = try await agents(tmux, discoveryDidProbe: gate.didProbe)
        let fixture = try GitFixture()
        let repo = try LocalRepository(path: fixture.repository.path)
        let session = try await manager.start(
            task: WorkspaceTask(repository: repo), program: .codex, plan: .checkout(repo),
            size: tmux.size, observe: true)
        try #require(session.observation == .hooks)
        let support = await manager.store
        let signal = URL(fileURLWithPath: try support.root)
            .appendingPathComponent("Activity-v1").appendingPathComponent(session.id.uuidString)
            .appendingPathComponent("signal.json")
        let before = try Data(contentsOf: signal)

        gate.arm([session.socket])
        try Data().write(to: marker)
        let old = Task { try await manager.discoverWithGaps(previous: [session]) }
        defer { gate.releaseAll() }
        try await waitUntil { gate.holding == [session.socket] }
        try #require(FileManager.default.fileExists(atPath: fallback.path))
        try FileManager.default.removeItem(at: marker)
        let new = try await manager.discoverWithGaps(previous: [session])
        #expect(new.unknown.isEmpty)
        #expect(new.sessions.contains(where: session.matches))
        try #require(gate.holding == [session.socket])

        gate.releaseAll()
        await #expect(throws: CancellationError.self) { try await old.value }
        #expect(try Data(contentsOf: signal) == before)
    }

    @Test @MainActor func restoringAnInterruptedObserverRequiresFreshEvidenceNotReattachment() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let manager = try await agents(tmux)
        let terminal = TerminalController(manager: manager)
        let support = await manager.store
        let store = AgentActivityStore(support: support)
        let fixture = try GitFixture()
        let repo = try LocalRepository(path: fixture.repository.path)
        let session = try await manager.start(
            task: WorkspaceTask(repository: repo), program: .codex, plan: .checkout(repo), size: tmux.size,
            observe: true)
        let pid = try tmux.pid(session)
        await terminal.refresh()
        store.receive(id: session.id, hook: "codex", data: try codex("SessionStart"), now: Date())
        store.receive(id: session.id, hook: "codex", data: try codex("PreModelRequest"), now: Date())
        await terminal.refreshActivity()
        #expect(terminal.reading(session).state == .signal(.working))
        #expect(terminal.paneActivity(session).tab == nil)
        #expect(terminal.paneActivity(session).reading.indicator == .working)
        store.receive(id: session.id, hook: "codex", data: try codex("PostModelRequest"), now: Date())
        await terminal.refreshActivity()
        #expect(terminal.reading(session).indicator == .working)

        let specialist: [String: Any] = ["agent_id": "worker", "agent_type": "tester"]
        store.receive(
            id: session.id, hook: "codex-specialist", data: try codex("SubagentStart", extra: specialist), now: Date())
        await terminal.refreshActivity()
        #expect(terminal.specialistActivity(in: session)?.visible == true)
        let scope = terminal.specialistScope(in: session)
        let workerID = try #require(terminal.specialistHistory[scope]?.workers.first?.id)

        let path = try support.root + "/Activity-v1/\(session.id)/signal.json"
        let backup = tmux.folder.appendingPathComponent("backup").path
        try FileManager.default.moveItem(atPath: path, toPath: backup)
        await terminal.refreshActivity()
        #expect(terminal.reading(session).state == .unavailable)
        _ = try await manager.attachment(to: session)
        try FileManager.default.moveItem(atPath: backup, toPath: path)
        await terminal.refreshActivity()
        #expect(terminal.reading(session).state == .previous)
        #expect(terminal.reading(session).history == .requestEnded)
        #expect(terminal.reading(session).indicator == .quiet)
        store.receive(id: session.id, hook: "codex", data: try codex("PermissionRequest"), now: Date())
        await terminal.refreshActivity()
        #expect(terminal.reading(session).state == .signal(.permissionCheck))
        #expect(terminal.specialistActivity(in: session)?.visible == false)
        #expect(terminal.specialistHistory[scope]?.workers.first?.id == workerID)
        #expect(terminal.specialistHistory[scope]?.workers.first?.status(at: Date()) == .lastReported)
        var stop = specialist
        stop["stop_hook_active"] = false
        store.receive(
            id: session.id, hook: "codex-specialist", data: try codex("SubagentStop", extra: stop), now: Date())
        await terminal.refreshActivity()
        let refreshed = try #require(terminal.specialistActivity(in: session))
        #expect(refreshed.visible)
        #expect(terminal.specialistHistory[scope]?.workers.first?.status(at: Date()) == .stopped)
        #expect(refreshed.reading(at: Date())?.rows.first?.stopped == true)
        #expect(refreshed.reading(at: Date())?.rows.first?.started == nil)
        #expect(terminal.phase == .idle && terminal.selectedID == nil)
        #expect(try tmux.pid(session) == pid)
    }

    @Test @MainActor func detachedSameTaskAgentsRestartAndExitCannotVerifyOrDecideARun() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let manager = try await agents(tmux)
        let support = await manager.store
        let store = AgentActivityStore(support: support)
        let terminal = TerminalController(manager: manager)
        let fixture = try GitFixture()
        let catalog = try await manager.selectRepository(at: fixture.repository)
        let repository = try #require(catalog.activeRepository)
        let task = WorkspaceTask.explore.scoped(to: WorkspaceTask(repository: repository))
        terminal.applyCatalog(catalog)
        let flows = WorkflowController(store: WorkflowStore(support: support))
        await flows.load(task)
        let choice = try #require(flows.library.definitions.first { $0.id == "structured" })
        await flows.perform(.start(choice), visit: flows.visit)
        flows.edit(.output("investigation"), text: "Evidence", visit: flows.visit)
        await flows.perform(.stage(.submit), visit: flows.visit)
        await flows.perform(.stage(.advance), visit: flows.visit)
        flows.edit(.output("plan"), text: "Pending decision", visit: flows.visit)
        await flows.perform(.stage(.submit), visit: flows.visit)
        let saved = try #require(flows.document?.revision)
        let first = try await manager.start(
            task: task, program: .codex, plan: .checkout(repository), size: tmux.size, observe: true)
        let second = try await manager.start(
            task: task, program: .copilot, plan: .checkout(repository), size: tmux.size, observe: true)
        let pid = try tmux.pid(second)
        await terminal.refresh()
        terminal.resume(first)
        terminal.detach()
        store.receive(id: first.id, hook: "codex", data: try codex("SessionStart"), now: Date())
        store.receive(id: first.id, hook: "codex", data: try codex("PreModelRequest"), now: Date())
        let now = Date()
        let start = try copilot(["source": "startup"], at: now.addingTimeInterval(-0.001))
        store.receive(id: second.id, hook: "sessionStart", data: start, now: now)
        store.receive(id: second.id, hook: "notification", data: try copilot(permission, at: now), now: now)
        await terminal.refreshActivity()
        #expect(terminal.reading(first).state == .signal(.working))
        #expect(terminal.reading(second).state == .signal(.permissionPrompt))
        store.receive(id: first.id, hook: "codex", data: try codex("Stop"), now: Date())
        await terminal.refreshActivity()
        #expect(terminal.reading(first).state == .signal(.stop))
        #expect(terminal.phase == .idle && terminal.selectedID == first.id)
        #expect(flows.resultCheck == nil && flows.run?.current.approval == nil)

        let reopened = TerminalController(manager: manager)
        defer { reopened.detach() }
        await reopened.reloadWorkspaces()
        await reopened.refresh()
        await reopened.refreshActivity()
        #expect(reopened.selectedID == nil)
        #expect(reopened.reading(first).state == .previous)
        #expect(reopened.reading(second).state == .previous)
        #expect(reopened.reading(first).history == .stop && reopened.reading(first).indicator == .quiet)
        #expect(reopened.reading(second).history == .permissionPrompt && reopened.reading(second).indicator == .quiet)
        reopened.resume(first)
        await reopened.connect(reopened.connectionID, size: tmux.size) { _ in }
        try #require(reopened.phase == .attached)
        await reopened.restart(first, observe: true)
        let replacement = try #require(reopened.selected)
        #expect(replacement.id != first.id)
        #expect(replacement.task == task && replacement.directory.path == repository.path)
        store.receive(id: first.id, hook: "codex", data: try codex("Stop"), now: Date())
        await reopened.refreshActivity()
        #expect(reopened.reading(replacement).state == .listening)
        #expect(try store.read(second).last?.kind == .permissionPrompt)
        #expect(try tmux.pid(second) == pid)
        #expect(throws: LaunchError.observation) { try store.read(first) }

        try tmux.command(replacement.socket, ["kill-session", "-t", "=workspace"])
        await reopened.refreshActivity()
        #expect(reopened.selectedID == nil)
        #expect(reopened.sessions.map(\.id) == [second.id])
        #expect(flows.resultCheck == nil)
        #expect(flows.run?.current.state == .review)
        #expect(flows.run?.current.approval == nil)
        #expect(try WorkflowStore(support: support).open(task).revision == saved)
        await flows.perform(.stage(.advance), visit: flows.visit)
        #expect(flows.error != nil)
        #expect(flows.run?.stage.id == "plan")
    }
}

struct AgentActivityTests {
    @Test func runningSessionBadgesDescribeTheTurnInsteadOfIndividualHookEvents() {
        func title(_ kind: AgentEvent.Kind) -> String? {
            AgentReading(.signal(kind)).indicator.badge?.title
        }
        for kind in [AgentEvent.Kind.working, .requestEnded, .processing, .toolUse, .toolResult, .inputReturned] {
            #expect(title(kind) == "Working")
        }
        for kind in [
            AgentEvent.Kind.permissionCheck, .permissionPrompt, .question, .requestFailed, .requestCancelled,
            .toolFailed, .interrupted, .error,
        ] {
            #expect(title(kind) == "Needs attention")
        }
        #expect(title(.stop) == "Done")
        for state in [
            AgentReading.State.signal(.start), .signal(.submitted), .listening, .unsupported, .off,
            .unavailable, .previous, .future, .problem(.sequence), .problem(.ended),
        ] {
            #expect(AgentReading(state).indicator.badge == nil)
        }
    }

    @Test func longCodexTurnKeepsItsStatusThroughSilenceAndFinishesOnlyOnStop() throws {
        var state = AgentActivity(id: UUID(), program: .codex, now: epoch)
        func deliver(_ data: Data, at seconds: TimeInterval) {
            state.receive(data, hook: "codex", now: epoch.addingTimeInterval(seconds))
        }
        func reading(at seconds: TimeInterval) -> AgentReading {
            state.reading(since: epoch, now: epoch.addingTimeInterval(seconds))
        }

        deliver(try codex("PreModelRequest"), at: 1)
        deliver(try codex("PostModelRequest"), at: 5)
        let reply = reading(at: 5)
        #expect(reply.indicator == .working)
        #expect(reading(at: 600) == reply)
        deliver(try codex("PreToolUse"), at: 601)
        #expect(reading(at: 1200).indicator == .working)
        deliver(try codex("PostToolUse"), at: 1201)
        let question = ["tool_name": "request_user_input", "tool_use_id": "prompt"]
        deliver(try codex("PreToolUse", extra: question), at: 1202)
        #expect(reading(at: 2400).indicator == .attention)
        deliver(try codex("PostToolUse", extra: question), at: 2401)
        #expect(reading(at: 2402).indicator == .working)
        deliver(try codex("Stop"), at: 2403)
        #expect(reading(at: 3600).indicator == .done)
        deliver(try codex("PreModelRequest", turn: "next"), at: 3601)
        deliver(try codex("Stop"), at: 3602)
        #expect(reading(at: 3602).indicator == .working)
    }

    @Test func codexCanJoinAtAPromptAndTracksAnInputRequestAcrossParallelToolResults() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let store = AgentActivityStore(support: WorkspaceStore(location: root.appendingPathComponent("Support")))
        let session = WorkspaceSession(
            id: UUID(), task: .explore, program: .codex, directory: root, worktreeID: nil, observation: .hooks)
        _ = try store.prepare(id: session.id, program: .codex, now: epoch)
        func report(_ data: Data, hook: String = "codex", at seconds: TimeInterval) throws -> AgentReading {
            let now = epoch.addingTimeInterval(seconds)
            store.receive(id: session.id, hook: hook, data: data, now: now)
            return try store.read(session).reading(since: epoch, now: now)
        }

        #expect(try report(codex("UserPromptSubmit"), at: 1).state == .signal(.submitted))
        #expect(try report(codex("PreModelRequest"), at: 2).indicator == .working)
        #expect(try report(codex("SessionStart"), at: 3).state == .signal(.working))
        #expect(try report(codex("PreToolUse"), at: 4).indicator == .working)
        let question = ["tool_name": "request_user_input", "tool_use_id": "private-question"]
        let waiting = try report(codex("PreToolUse", extra: question), hook: "codex-tool", at: 5)
        #expect(waiting.state == .signal(.question) && waiting.indicator == .attention)
        #expect(try report(Data(), hook: "codex-tool", at: 6) == waiting)
        #expect(try report(codex("PermissionRequest"), at: 6) == waiting)
        #expect(try report(codex("PostModelRequest"), at: 6) == waiting)
        #expect(try report(codex("PostToolUse"), at: 7) == waiting)
        let resumed = try report(codex("PostToolUse", extra: question), hook: "codex-tool", at: 8)
        #expect(resumed.state == .signal(.toolResult) && resumed.indicator == .working)
        #expect(try report(codex("PreToolUse", extra: question), at: 9) == resumed)
        let saved = String(decoding: try WorkflowText.encode(store.read(session)), as: UTF8.self)
        #expect(!saved.contains("private") && !saved.contains("sensitive") && !saved.contains("request_user_input"))
        let done = try report(codex("Stop"), at: 10)
        #expect(done.indicator == .done)
        #expect(try report(codex("PreToolUse", extra: ["tool_use_id": "late"]), at: 11) == done)
    }

    @Test func aNewRootRequestRecoversAfterAMissedStartOrGapWithoutRevivingOldTurns() throws {
        var state = AgentActivity(id: UUID(), program: .codex, now: epoch)
        state.receive(try codex("Stop"), hook: "codex", now: epoch)
        state.receive(try codex("PreModelRequest", turn: "B"), hook: "codex", now: epoch)
        #expect(state.reading(since: epoch, now: epoch).indicator == .working)
        state.receive(Data(), hook: "codex", now: epoch)
        #expect(state.reading(since: epoch, now: epoch).indicator == .quiet)
        state.receive(try codex("PreModelRequest", turn: "C"), hook: "codex", now: epoch)
        state.receive(try codex("Stop", turn: "B"), hook: "codex", now: epoch)
        #expect(state.reading(since: epoch, now: epoch).indicator == .working)
        let reopened = state.reading(since: epoch.addingTimeInterval(1), now: epoch.addingTimeInterval(91))
        #expect(reopened.history == .working && reopened.indicator == .quiet)
        let future = state.reading(since: epoch, now: epoch.addingTimeInterval(-1))
        #expect(future.history == nil && future.indicator == .quiet)
    }

    @Test func scopesCodexRequestsToRootTurnsAndDoesNotRefreshOnReplay() throws {
        var state = AgentActivity(id: UUID(), program: .codex, now: epoch)
        func deliver(_ data: Data, after seconds: TimeInterval = 0) {
            state.receive(data, hook: "codex", now: epoch.addingTimeInterval(seconds))
        }
        deliver(try codex("SessionStart"))
        deliver(try codex("PreModelRequest", extra: ["agent_id": "child"]))
        deliver(try codex("PreModelRequest", extra: ["kind": "background_compaction"]))
        #expect(state.last?.kind == .start)
        let working = try codex("PreModelRequest")
        deliver(working, after: 1)
        #expect(state.reading(since: epoch, now: epoch.addingTimeInterval(2)).state == .signal(.working))
        deliver(try codex("PostModelRequest", status: "failed"), after: 3)
        #expect(state.last?.kind == .requestFailed)
        deliver(try codex("PreModelRequest", attempt: 2), after: 4)
        let retry = state
        deliver(working, after: 5)
        deliver(try codex("PostModelRequest", status: "failed"), after: 6)
        #expect(state == retry)
        let completed = try codex("PostModelRequest", attempt: 2)
        deliver(completed, after: 7)
        let reply = state.reading(since: epoch, now: epoch.addingTimeInterval(7))
        #expect(reply.state == .signal(.requestEnded) && reply.indicator == .working)
        deliver(try codex("PermissionRequest"), after: 8)
        deliver(completed, after: 9)
        #expect(state.last?.kind == .permissionCheck)
        let stop = try codex("Stop")
        deliver(stop, after: 9)
        #expect(state.reading(since: epoch, now: epoch.addingTimeInterval(10)).state == .signal(.stop))
        deliver(stop, after: 90)
        let old = state.reading(since: epoch, now: epoch.addingTimeInterval(100))
        #expect(old.observed == epoch.addingTimeInterval(9) && old.indicator == .done)
        deliver(try codex("PreModelRequest", turn: "turn-B"), after: 101)
        let other = state
        deliver(stop, after: 102)
        deliver(working, after: 103)
        #expect(state == other)
        deliver(try codex("PostModelRequest", turn: "turn-B", status: "cancelled"), after: 103)
        #expect(state.last?.kind == .requestCancelled)
        deliver(try codex("Interrupt", turn: "turn-B"), after: 104)
        #expect(state.reading(since: epoch, now: epoch.addingTimeInterval(105)).state == .signal(.interrupted))
        let reopened = epoch.addingTimeInterval(105)
        #expect(state.reading(since: reopened, now: reopened).state == .previous)
        deliver(try codex("SessionStart", session: "another"), after: 106)
        deliver(try codex("PreModelRequest", turn: "turn-C"), after: 107)
        #expect(state.problem == .conflict)
    }

    @Test func missingOrContradictoryTurnEvidenceIsUnknown() throws {
        var state = AgentActivity(id: UUID(), program: .codex, now: epoch)
        state.receive(try codex("Stop"), hook: "codex", now: epoch)
        #expect(state.problem == .missingStart)
        state.receive(try codex("SessionStart"), hook: "codex", now: epoch)
        state.receive(try codex("Stop"), hook: "codex", now: epoch)
        state.receive(try codex("PreModelRequest"), hook: "codex", now: epoch)
        #expect(state.reading(since: epoch, now: epoch).state == .problem(.sequence))
        #expect(state.last?.kind == .start)
    }

    @Test func copilotProgressRefreshesAnOpenPromptButCannotRestartAStoppedTurn() throws {
        var state = AgentActivity(id: UUID(), program: .copilot, now: epoch)
        func report(_ hook: String, _ fields: [String: Any], at seconds: TimeInterval) throws -> AgentReading {
            let date = epoch.addingTimeInterval(seconds)
            state.receive(try copilot(fields, at: date), hook: hook, now: date)
            return state.reading(since: epoch, now: date)
        }
        let tool: [String: Any] = [
            "toolName": "bash", "toolArgs": ["command": "private"],
            "toolResult": ["resultType": "success", "textResultForLlm": "sensitive reply"],
        ]
        #expect(try report("userPromptSubmitted", submission, at: 1).state == .signal(.submitted))
        let prompt = ["prompt": "private", "transformedPrompt": "sensitive"]
        #expect(try report("userPromptTransformed", prompt, at: 2).indicator == .working)
        let waiting = try report("notification", permission, at: 3)
        #expect(waiting.indicator == .attention)
        let child = tool.merging(["agentId": "child"]) { _, value in value }
        #expect(try report("postToolUse", child, at: 4) == waiting)
        let failed = ["toolName": "bash", "toolArgs": "private", "error": "sensitive"]
        #expect(try report("postToolUseFailure", failed, at: 5).indicator == .attention)
        let question = permission.merging(["notification_type": "elicitation_dialog"]) { _, type in type }
        let asking = try report("notification", question, at: 6)
        #expect(asking.indicator == .attention)
        #expect(try report("postToolUse", tool, at: 7) == asking)
        let answer = tool.merging(["toolName": "ask_user"]) { _, name in name }
        #expect(try report("postToolUse", answer, at: 8).indicator == .working)
        #expect(state.reading(since: epoch, now: epoch.addingTimeInterval(99)).indicator == .working)
        let progress = try report("postToolUse", tool, at: 100)
        #expect(progress.indicator == .working && progress.observed == epoch.addingTimeInterval(100))
        let saved = String(decoding: try WorkflowText.encode(state), as: UTF8.self)
        #expect(!saved.contains("private") && !saved.contains("sensitive") && !saved.contains("bash"))
        let done = try report("agentStop", ["stopReason": "end_turn", "stop_hook_active": false], at: 100)
        #expect(done.indicator == .done)
        #expect(try report("postToolUse", tool, at: 101) == done)
    }

    @Test func copilotReportsAttentionNotTurnIdentityAndRejectsAmbiguousStops() throws {
        var state = AgentActivity(id: UUID(), program: .copilot, now: epoch)
        func deliver(_ hook: String, _ fields: [String: Any], at seconds: TimeInterval) throws {
            let date = epoch.addingTimeInterval(seconds)
            state.receive(try copilot(fields, at: date), hook: hook, now: epoch.addingTimeInterval(20))
        }
        let stop: [String: Any] = ["stopReason": "end_turn", "stop_hook_active": false]
        try deliver("sessionStart", ["source": "resume"], at: 0)
        try deliver("userPromptSubmitted", submission, at: 1)
        #expect(state.last?.kind == .submitted)
        try deliver("notification", permission, at: 2)
        #expect(state.last?.kind == .permissionPrompt)
        #expect(state.last?.turn == nil)
        let question = permission.merging(["notification_type": "elicitation_dialog"]) { _, type in type }
        try deliver("notification", question, at: 3)
        #expect(state.last?.kind == .question)
        try deliver("agentStop", stop, at: 4)
        let stopped = state
        try deliver("agentStop", stop, at: 4)
        try deliver("notification", permission, at: 2)
        #expect(state == stopped)
        #expect(state.reading(since: epoch, now: epoch.addingTimeInterval(21)).state == .signal(.stop))
        try deliver("userPromptSubmitted", submission, at: 5)
        try deliver("userPromptSubmitted", submission, at: 6)
        try deliver("agentStop", stop, at: 7)
        #expect(state.problem == .sequence)
        try deliver("userPromptSubmitted", submission, at: 8)
        try deliver("notification", permission, at: 8)
        #expect(state.problem == .sequence)
        try deliver(
            "errorOccurred",
            ["error": ["message": "private", "name": "Timeout"], "recoverable": true, "errorContext": "model_call"],
            at: 10)
        #expect(state.reading(since: epoch, now: epoch.addingTimeInterval(20)).state == .signal(.error))
        try deliver("sessionEnd", ["reason": "abort"], at: 9)
        try deliver("userPromptSubmitted", submission, at: 11)
        #expect(state.problem == .ended)
    }

    @Test func rejectsOversizeMalformedMixedAndMisroutedHookData() throws {
        var state = AgentActivity(id: UUID(), program: .codex, now: epoch)
        state.receive(try codex("SessionStart"), hook: "codex", now: epoch)
        state.receive(try codex("PreModelRequest"), hook: "codex", now: epoch)
        for data in [
            Data("done".utf8), Data(#"{"done":true}"#.utf8), Data(repeating: 32, count: AgentEvent.limit + 1),
            try codex("Stop", extra: ["stop_hook_active": 1]), try codex("Stop", turn: "../unsafe"),
            try codex("Stop", extra: ["sessionId": "other"]), try codex("PreModelRequest", attempt: 0),
            try codex("PreModelRequest", extra: ["thread_id": "other"]), try codex("NewEvent"),
        ] {
            var invalid = state
            invalid.receive(data, hook: "codex", now: epoch)
            #expect(invalid.reading(since: epoch, now: epoch).state == .problem(.invalid))
        }
        state.receive(try copilot(submission, at: epoch), hook: "userPromptSubmitted", now: epoch)
        #expect(state.reading(since: epoch, now: epoch).state == .signal(.working))
        var other = AgentActivity(id: UUID(), program: .copilot, now: epoch)
        other.receive(try copilot(["source": "startup"], at: epoch), hook: "sessionStart", now: epoch)
        for fields: [String: Any] in [
            ["prompt": 1], ["timestamp": true, "prompt": "ok"], ["turnId": "unknown", "prompt": "ok"],
            ["prompt": "ok", "timestamp": 99], ["timestamp": Int64.max, "prompt": "ok"],
        ] {
            var invalid = other
            invalid.receive(try copilot(fields, at: epoch), hook: "userPromptSubmitted", now: epoch)
            #expect(invalid.problem == .invalid)
        }
        other.receive(try copilot(submission, at: epoch, session: "different"), hook: "userPromptSubmitted", now: epoch)
        #expect(other.problem == .conflict)
    }

    @Test func persistsOnlySanitizedEvidenceAndFailsClosedAfterAnInterruptedWrite() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let support = WorkspaceStore(location: root.appendingPathComponent("Support"))
        let store = AgentActivityStore(support: support)
        let session = WorkspaceSession(
            id: UUID(), task: .explore, program: .copilot, directory: root, worktreeID: nil, observation: .hooks)
        let path = try store.prepare(id: session.id, program: .copilot, now: epoch)
        #expect(throws: LaunchError.observation) { try store.prepare(id: session.id, program: .codex) }
        store.receive(id: session.id, hook: "sessionStart", data: try copilot(["source": "new"], at: epoch), now: epoch)
        let date = epoch.addingTimeInterval(1)
        store.receive(id: session.id, hook: "userPromptSubmitted", data: try copilot(submission, at: date), now: date)
        #expect(try store.read(session).last?.kind == .submitted)
        let folder = try #require(
            try support.directory("Activity-v1", create: false)?.child(session.id.uuidString, create: false))
        let bytes = try #require(try folder.read("signal.json", limit: 4096))
        let saved = String(decoding: bytes, as: UTF8.self)
        for text in ["copilot-A", "untrusted", "Private words", "next stage", "prompt"] {
            #expect(!saved.contains(text))
        }
        let oversized = Data(repeating: 32, count: AgentEvent.limit + 1)
        store.receive(id: session.id, hook: "postToolUse", data: oversized, now: date)
        let stop = try copilot(["stopReason": "end_turn", "stop_hook_active": false], at: epoch.addingTimeInterval(2))
        store.receive(id: session.id, hook: "agentStop", data: stop, now: epoch.addingTimeInterval(2))
        #expect(try store.read(session).reading(since: epoch, now: epoch.addingTimeInterval(2)).indicator == .done)
        try folder.locked {
            let later = epoch.addingTimeInterval(2)
            store.receive(id: session.id, hook: "notification", data: try copilot(permission, at: later), now: later)
        }
        #expect(throws: LaunchError.observation) { try store.read(session) }
        let otherWork = URL(fileURLWithPath: path).appendingPathComponent("unrelated")
        try Data("mine".utf8).write(to: otherWork)
        store.retire(session)
        store.receive(id: session.id, hook: "notification", data: try copilot(permission, at: date), now: date)
        #expect(try folder.names(limit: 8) == ["unrelated"])
        let outside = root.appendingPathComponent("other.json")
        try bytes.write(to: outside)
        try files.createSymbolicLink(
            at: URL(fileURLWithPath: path).appendingPathComponent("signal.json"), withDestinationURL: outside)
        store.receive(id: session.id, hook: "sessionEnd", data: try copilot(["reason": "error"], at: date), now: date)
        #expect(throws: (any Error).self) { try store.read(session) }
        #expect(try Data(contentsOf: outside) == bytes)
    }
}

extension AgentActivityTests {
    @Test func canonicalCodexQuestionsAndPermissionReturnsStayCorrelated() throws {
        var state = AgentActivity(id: UUID(), program: .codex, now: epoch)
        var time = epoch
        func send(_ name: String, turn: String = "turn-A", extra: [String: Any] = [:]) throws {
            time = time.addingTimeInterval(1)
            state.receive(try codex(name, turn: turn, extra: extra), hook: "codex", now: time)
            #expect(state.valid)
        }
        try send("UserPromptSubmit")
        let question = ["tool_name": "functionsrequest_user_input_async", "tool_use_id": "question"]
        try send("PreToolUse", extra: question)
        #expect(state.last?.kind == .question)
        try send("PostToolUse", extra: question)
        let input = ["command": "git worktree list", "description": "private description"]
        try send("PreToolUse", extra: ["tool_input": input, "tool_use_id": "awaited"])
        try send(
            "PermissionRequest",
            extra: [
                "tool_input": ["command": "git worktree list", "description": "different human description"]
            ])
        let waiting = state.last
        #expect(waiting?.kind == .permissionCheck && waiting?.tool != nil)
        try send("PostToolUse", extra: ["tool_use_id": "unrelated"])
        #expect(state.last == waiting)
        try send("PostToolUse", extra: ["tool_input": input, "tool_use_id": "awaited"])
        #expect(state.last?.kind == .toolResult)
        try send("PreToolUse", extra: ["tool_use_id": "following"])
        try send("PermissionRequest", extra: ["tool_use_id": "awaited"])
        #expect(state.last?.kind == .toolUse)
        try send("PermissionRequest", extra: ["tool_input": ["command": "unmatched"]])
        let uncorrelated = state.last
        #expect(uncorrelated?.kind == .permissionCheck && uncorrelated?.tool == nil)
        try send("PostToolUse", extra: ["tool_use_id": "another"])
        #expect(state.last == uncorrelated)
        try send("UserPromptSubmit", turn: "turn-B")
        try send("PreToolUse", turn: "turn-B", extra: ["tool_use_id": "same-call"])
        try send("PermissionRequest", turn: "turn-B", extra: ["tool_use_id": "same-call"])
        try send("PostToolUse", extra: ["tool_use_id": "same-call"])
        #expect(state.last?.kind == .permissionCheck)
        try send("PostToolUse", turn: "turn-B", extra: ["tool_use_id": "same-call"])
        #expect(state.last?.kind == .toolResult)
    }

    @Test func copilotSameMillisecondTransformationOnlyAdvancesAnUnambiguousOpenPrompt() throws {
        var state = AgentActivity(id: UUID(), program: .copilot, now: epoch)
        let prompt = ["prompt": "private", "transformedPrompt": "sensitive"]
        let stop = ["stopReason": "end_turn", "stop_hook_active": false] as [String: Any]
        func send(_ hook: String, _ fields: [String: Any], at offset: TimeInterval) throws {
            let date = epoch.addingTimeInterval(offset)
            state.receive(try copilot(fields, at: date), hook: hook, now: date)
        }
        try send("userPromptSubmitted", submission, at: 1)
        try send("userPromptTransformed", prompt, at: 1)
        #expect(state.last?.kind == .processing)
        try send("agentStop", stop, at: 1)
        let done = state
        try send("userPromptTransformed", prompt, at: 1)
        #expect(state == done && state.last?.kind == .stop)
        try send("userPromptSubmitted", submission, at: 2)
        try send("userPromptSubmitted", submission, at: 3)
        try send("userPromptTransformed", prompt, at: 3)
        #expect(state.problem == .sequence && state.last?.kind == .submitted)
    }

    @Test func codexLongHistoryFitsTheActivityRecordAtTheBound() throws {
        var state = AgentActivity(id: UUID(), program: .codex, now: epoch)
        for index in 0...168 {
            state.receive(try codex("UserPromptSubmit", turn: "turn-\(index)"), hook: "codex", now: epoch)
        }
        #expect(state.problem == nil)
        let turn = "turn-168"
        for index in 0..<128 {
            let fields: [String: Any] = [
                "tool_use_id": "tool-\(index)", "tool_input": ["command": "printf 'example'"],
            ]
            state.receive(try codex("PreToolUse", turn: turn, extra: fields), hook: "codex", now: epoch)
            if index < 127 {
                state.receive(try codex("PostToolUse", turn: turn, extra: fields), hook: "codex", now: epoch)
            }
        }
        for index in 0...256 {
            state.receive(
                try codex("PreModelRequest", turn: turn, request: "request-\(index)", attempt: Int.max),
                hook: "codex", now: epoch)
        }
        #expect(state.valid && state.problem == .limit)
        #expect(try WorkflowText.encode(state).count < 48 * 1024)
        let limited = state
        state.receive(try codex("UserPromptSubmit", turn: "turn-0"), hook: "codex", now: epoch)
        #expect(state == limited)
    }

    @Test func copilotLocationsAcceptPinnedSpecialistsAndRejectForeignClaims() throws {
        let fixture = try GitFixture()
        let store = AgentActivityStore(support: WorkspaceStore(location: fixture.support))
        let route = UUID()
        _ = try store.prepare(id: route, program: .copilot, now: epoch)
        func send(_ hook: String, _ object: [String: Any], session: String = "root", after offset: Double) throws {
            let time = epoch.addingTimeInterval(offset)
            store.receive(id: route, hook: hook, data: try copilot(object, at: time, session: session), now: time)
        }
        try send("userPromptSubmitted", submission, after: 1)
        let fields: [String: Any] = [
            "toolName": "view", "toolArgs": ["path": "/repo/sibling/Code.swift"],
            "toolResult": ["resultType": "success"],
        ]
        try send("postToolUse", fields, after: 2)
        let root = try store.snapshot(id: route, program: .copilot, now: epoch.addingTimeInterval(3))
        #expect(root.locations.first?.prefixes == LocationPrefixes("/repo/sibling"))
        let specialist = fields.merging([
            "agentId": "child", "parentAgentId": "root", "agentType": "reviewer",
            "toolName": "edit", "toolArgs": ["path": "/repo/another/Code.swift"],
        ]) { $1 }
        try send("postToolUse", specialist, session: "child", after: 3)
        try send("postToolUse", specialist.merging(["parentAgentId": "foreign"]) { $1 }, session: "child", after: 4)
        let observed = try store.snapshot(id: route, program: .copilot, now: epoch.addingTimeInterval(4))
        #expect(observed.locations.count == 2)
        #expect(observed.locations.last?.prefixes == LocationPrefixes("/repo/another"))
        #expect(observed.root == root.root)
        let failure: [String: Any] = [
            "toolName": "edit", "toolArgs": ["path": "/repo/failed/Code.swift"],
            "error": "private failure",
        ]
        try send("postToolUseFailure", failure, after: 5)
        try send("postToolUseFailure", specialist.merging(failure) { $1 }, session: "child", after: 6)
        #expect(
            try store.snapshot(id: route, program: .copilot, now: epoch.addingTimeInterval(6)).locations
                == observed.locations)
    }

    @Test func hookLocationsKeepOnlyHashedPathsAndNeverReviveLateTurns() throws {
        let fixture = try GitFixture()
        let support = WorkspaceStore(location: fixture.support)
        let helper = AgentActivityStore(support: support)
        let now = epoch.addingTimeInterval(10)
        let id = UUID()
        let sibling = fixture.root.appendingPathComponent("private sibling").path
        let location = try #require(LocationPrefixes(sibling))
        _ = try helper.prepare(id: id, program: .codex, now: epoch)
        func send(_ name: String, _ extra: [String: Any] = [:], turn: String = "turn-A", at offset: Double) throws {
            let hook = name.contains("ToolUse") ? "codex-tool" : "codex"
            helper.receive(
                id: id, hook: hook, data: try codex(name, turn: turn, extra: extra),
                now: epoch.addingTimeInterval(offset))
        }
        try send("UserPromptSubmit", at: 1)
        let input: [String: Any] = [
            "cwd": "/private/cwd",
            "tool_input": ["command": "git -C '\(sibling)' status", "description": "private description"],
        ]
        try send("PreToolUse", input, at: 2)
        #expect(try helper.snapshot(id: id, program: .codex, now: epoch.addingTimeInterval(2)).locations.isEmpty)
        try send("PostToolUse", input, at: 3)
        let state = try helper.snapshot(id: id, program: .codex, now: now)
        #expect(state.locations.count == 1 && state.locations.first?.prefixes.contains(location) == true)
        #expect(state.locations.first?.explicit == true)
        #expect(try helper.snapshot(id: id, program: .codex, now: epoch).locations.isEmpty)
        try send("UserPromptSubmit", turn: "turn-B", at: 4)
        try send("PostToolUse", input.merging(["tool_use_id": "late"]) { $1 }, at: 5)
        try send(
            "PostToolUse", input.merging(["tool_target_is_remote": true, "tool_use_id": "remote"]) { $1 },
            turn: "turn-B", at: 6)
        let remote = try helper.snapshot(id: id, program: .codex, now: now)
        #expect(remote.root.last?.kind == .toolResult && remote.root.observed == epoch.addingTimeInterval(6))
        #expect(remote.locations == state.locations)
        try send(
            "PostToolUse", input.merging(["review_only": true, "tool_use_id": "review"]) { $1 },
            turn: "turn-B", at: 7)
        let review = try helper.snapshot(id: id, program: .codex, now: now)
        #expect(review.root.last?.kind == .toolResult && review.root.observed == epoch.addingTimeInterval(7))
        #expect(review.locations == state.locations)
        let file = fixture.support.appendingPathComponent("Activity-v1/\(id)/locations.json")
        let bytes = try Data(contentsOf: file)
        let saved = String(decoding: bytes, as: UTF8.self)
        #expect(!saved.contains("sibling") && !saved.contains("git -C") && !saved.contains("private description"))
        let foreign = UUID()
        _ = try helper.prepare(id: foreign, program: .codex, now: epoch)
        helper.receive(
            id: foreign, hook: "codex", data: try codex("UserPromptSubmit"),
            now: epoch.addingTimeInterval(8))
        let pinned = try helper.snapshot(id: foreign, program: .codex, now: now)
        let providerSession = try #require(state.root.specialistSession)
        try #require(pinned.root.specialistSession == providerSession && pinned.root.id == foreign)
        let root = try #require(try support.directory("Activity-v1", create: false))
        let foreignFolder = try #require(try root.child(foreign.uuidString, create: false))
        try #require(try foreignFolder.publish(bytes, as: "locations.json"))
        try #require(try foreignFolder.read("locations.json", limit: HookLocations.fileLimit) == bytes)
        #expect(try helper.snapshot(id: foreign, program: .codex, now: now).locations.isEmpty)
        helper.retire(id: id, program: .codex)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}

extension AgentActivityTests {
    @Test(arguments: [true, false])
    func concurrentApprovalsAndQuestionsRemainUntilEachCallReturns(reverse: Bool) throws {
        var state = AgentActivity(id: UUID(), program: .codex, now: epoch)
        var seconds = 0.0
        func send(_ event: String, call: String = "a", name: String = "Bash", turn: String = "turn-A") throws {
            seconds += 1
            state.receive(
                try codex(event, turn: turn, extra: ["tool_use_id": call, "tool_name": name]),
                hook: "codex", now: epoch.addingTimeInterval(seconds))
            #expect(state.valid)
        }
        let a = reverse ? "b" : "a"
        let b = reverse ? "a" : "b"
        try send("UserPromptSubmit")
        try send("PreToolUse", call: "a")
        try send("PreToolUse", call: "b")
        try send("PermissionRequest", call: "a")
        try send("PermissionRequest", call: "b")
        try send("PostToolUse", call: a)
        #expect(state.last?.kind == .permissionCheck)
        try send("PermissionRequest", call: a)
        try send("PostToolUse", call: a)
        #expect(state.last?.kind == .permissionCheck)
        try send("PostToolUse", call: b)
        #expect(state.last?.kind == .toolResult)

        try send("UserPromptSubmit", turn: "turn-B")
        let question = "functionsrequest_user_input_async"
        try send("PreToolUse", call: "a", name: question, turn: "turn-B")
        try send("PreToolUse", call: "b", name: question, turn: "turn-B")
        try send("PostToolUse", call: a, name: question, turn: "turn-B")
        try send("PostToolUse", call: b, name: question)
        #expect(state.last?.kind == .question)
        try send("PostToolUse", call: b, name: question, turn: "turn-B")
        #expect(state.last?.kind == .toolResult)
    }

    @Test func attentionAfterTheNormalToolBudgetAndMaximumOccupancyStaysBounded() throws {
        let turn = "turn-168"
        var state = AgentActivity(id: UUID(), program: .codex, now: epoch)
        func send(_ event: String, _ turn: String, extra: [String: Any] = [:]) throws {
            state.receive(try codex(event, turn: turn, extra: extra), hook: "codex", now: epoch)
        }
        for index in 0...168 { try send("UserPromptSubmit", "turn-\(index)") }
        for index in 0..<140 {
            let id = ["tool_use_id": "tool-\(index)"]
            try send("PreToolUse", turn, extra: id)
            try send("PostToolUse", turn, extra: id)
        }
        let late = ["tool_use_id": "late", "tool_name": "functionsrequest_user_input_async"]
        try send("PreToolUse", turn, extra: late)
        #expect(state.last?.kind == .question)
        try send("PostToolUse", turn, extra: late)
        #expect(state.last?.kind == .toolResult)

        let approval: [String: Any] = ["tool_input": ["command": "git worktree list"]]
        try send("PreToolUse", turn, extra: approval.merging(["tool_use_id": "approve"]) { $1 })
        try send("PermissionRequest", turn, extra: approval)
        #expect(state.last?.kind == .permissionCheck)
        try send("PostToolUse", turn, extra: approval.merging(["tool_use_id": "approve"]) { $1 })
        #expect(state.last?.kind == .toolResult)

        state = AgentActivity(id: UUID(), program: .codex, now: epoch)
        for index in 0...168 { try send("UserPromptSubmit", "turn-\(index)") }
        for index in 0..<256 {
            state.receive(
                try codex("PreModelRequest", turn: turn, request: "request-\(index)", attempt: Int.max),
                hook: "codex", now: epoch)
        }
        try send("PreToolUse", turn, extra: approval.merging(["tool_use_id": "approve"]) { $1 })
        try send("PermissionRequest", turn, extra: approval)
        for index in 1..<136 {
            let ids = ["tool_use_id": "pending-\(index)", "tool_name": "functionsrequest_user_input_async"]
            try send("PreToolUse", turn, extra: ids)
            try send("PermissionRequest", turn, extra: ids)
        }
        state.receive(
            try codex("PreModelRequest", turn: turn, request: "request-last", attempt: Int.max),
            hook: "codex", now: epoch)
        #expect(state.valid && state.problem == .limit)
        #expect(try WorkflowText.encode(state).count < 48 * 1024)
    }

    @Test func onlyConfirmedRootAndSpecialistToolsRecordStructuredLocations() throws {
        let fixture = try GitFixture()
        let store = AgentActivityStore(support: WorkspaceStore(location: fixture.support))
        let route = UUID()
        _ = try store.prepare(id: route, program: .codex, now: epoch)
        let sibling = "/repo/sibling"
        let patch = "*** Begin Patch\n*** Update File: \(sibling)/A.swift\n@@\n-private text\n+another\n*** End Patch"
        func send(_ name: String, after: Double, turn: String = "turn-A", extra: [String: Any] = [:]) throws {
            store.receive(
                id: route, hook: name.contains("ToolUse") ? "codex-tool" : "codex",
                data: try codex(name, turn: turn, extra: extra), now: epoch.addingTimeInterval(after))
        }
        func snapshot(_ after: Double) throws -> AgentActivitySnapshot {
            try store.snapshot(id: route, program: .codex, now: epoch.addingTimeInterval(after))
        }
        try send("UserPromptSubmit", after: 1)
        try send(
            "PreToolUse", after: 2,
            extra: [
                "tool_use_id": "denied", "tool_input": ["command": "git -C \(sibling) status"],
            ])
        try send("Interrupt", after: 3)
        #expect(try snapshot(3).locations.isEmpty)
        try send("UserPromptSubmit", after: 4, turn: "turn-B")
        try send("PermissionRequest", after: 5, turn: "turn-B", extra: ["tool_use_id": "pending"])
        let root: [String: Any] = [
            "tool_name": "apply_patch", "tool_use_id": "patch", "tool_input": ["command": patch],
        ]
        try send("PreToolUse", after: 6, turn: "turn-B", extra: root)
        #expect(try snapshot(6).locations.isEmpty)
        try send("PostToolUse", after: 7, turn: "turn-B", extra: root)
        let first = try snapshot(7)
        #expect(first.root.last?.kind == .permissionCheck)
        #expect(first.locations.map(\.prefixes) == [try #require(LocationPrefixes(sibling))])
        try send("PostToolUse", after: 8, turn: "turn-B", extra: root)
        #expect(try snapshot(8).locations == first.locations)
        let mixed = patch.replacingOccurrences(
            of: "*** End Patch", with: "*** Add File: relative.txt\n+x\n*** End Patch")
        try send(
            "PostToolUse", after: 9, turn: "turn-B",
            extra: root.merging([
                "tool_input": ["command": mixed], "tool_use_id": "mixed",
            ]) { $1 })
        #expect(try snapshot(9).locations == first.locations)
        let child = root.merging(["agent_id": "reviewer", "agent_type": "reviewer", "tool_use_id": "child-patch"]) {
            $1
        }
        try send("PreToolUse", after: 10, turn: "turn-B", extra: child)
        #expect(try snapshot(10).locations == first.locations)
        try send("PostToolUse", after: 11, turn: "turn-B", extra: child)
        #expect(try snapshot(11).locations.count == 2)
        try send("PostToolUse", after: 12, turn: "turn-B", extra: child)
        #expect(try snapshot(12).locations == snapshot(11).locations)
    }
}

extension AgentActivityTests {
    @Test(arguments: ["Stop", "Interrupt"])
    func knownRequestReplayCannotReplaceAClosedTurn(_ boundary: String) throws {
        var state = AgentActivity(id: UUID(), program: .codex, now: epoch)
        for name in ["PreModelRequest", "PostModelRequest", boundary] {
            state.receive(try codex(name), hook: "codex", now: epoch)
        }
        let closed = state
        state.receive(try codex("PreModelRequest"), hook: "codex", now: epoch.addingTimeInterval(1))
        #expect(state == closed)
        state.receive(try codex("PreModelRequest", request: "new"), hook: "codex", now: epoch.addingTimeInterval(2))
        #expect(state.problem == .sequence)
    }

    @Test func evictedLocationCannotBeReplayedAsNewEvidence() throws {
        let id = UUID()
        let session = WorkflowText.hash(Data("session".utf8))
        var locations = HookLocations(id: id, session: session)
        let first = WorkflowText.hash(Data("first".utf8))
        let original = try #require(LocationPrefixes("/original"))
        locations.insert(HookLocation(sample: first, date: epoch, prefixes: original, explicit: true))
        for index in 1...22 {
            locations.insert(
                HookLocation(
                    sample: WorkflowText.hash(Data("tool-\(index)".utf8)),
                    date: epoch.addingTimeInterval(Double(index)), prefixes: original, explicit: false))
        }
        #expect(!locations.confirmedEntries.contains { $0.sample == first })
        let saved = try JSONDecoder().decode(HookLocations.self, from: WorkflowText.encode(locations))
        locations.insert(
            HookLocation(sample: first, date: epoch.addingTimeInterval(50), prefixes: original, explicit: true))
        #expect(locations == saved && locations.valid(since: epoch))
    }
}

extension AgentActivityTests {
    @Test(arguments: ["git -C /repo/sibling status", "cd /repo/sibling && git status"])
    func literalDirectoryOverridesABashLaunchWorkdir(command: String) throws {
        let data = try codex(
            "PostToolUse",
            extra: [
                "cwd": "/repo/main", "tool_input": ["command": command, "workdir": "/repo/main"],
            ])
        let sample = WorkflowText.hash(Data("confirmed-call".utf8))
        let location = HookLocation.tool(data, program: .codex, hook: "codex", date: epoch, sample: sample)
        #expect(location?.prefixes == LocationPrefixes("/repo/sibling"))
    }

    @Test(arguments: [true, false])
    func completedOverlappingBashCallsAllowFreshUnambiguousPermission(reverse: Bool) throws {
        var state = AgentActivity(id: UUID(), program: .codex, now: epoch)
        func send(_ event: String, call: String? = nil, command: String) throws {
            var fields: [String: Any] = ["tool_input": ["command": command]]
            if let call { fields["tool_use_id"] = call }
            state.receive(try codex(event, extra: fields), hook: "codex", now: epoch)
            #expect(state.valid)
        }
        try send("UserPromptSubmit", command: "")
        try send("PreToolUse", call: "a", command: "first")
        try send("PreToolUse", call: "b", command: "second")
        let first = reverse ? "b" : "a"
        let second = reverse ? "a" : "b"
        try send("PostToolUse", call: first, command: reverse ? "second" : "first")
        // Complete both overlapping calls before the next call requests permission.
        try send("PostToolUse", call: second, command: reverse ? "first" : "second")
        try send("PreToolUse", call: "c", command: "third")
        try send("PermissionRequest", command: "third")
        #expect(state.last?.kind == .permissionCheck && state.last?.tool != nil)
        try send("PostToolUse", call: "c", command: "third")
        #expect(state.last?.kind == .toolResult)

        try send("PreToolUse", call: "d", command: "fourth")
        try send("PreToolUse", call: "e", command: "fifth")
        try send("PostToolUse", call: "d", command: "fourth")
        try send("PermissionRequest", command: "fifth")
        #expect(state.last?.kind == .permissionCheck && state.last?.tool == nil)
        try send("PostToolUse", call: "e", command: "fifth")
        #expect(state.last?.kind == .permissionCheck)
    }

    @Test func confirmedOverflowReturnUpdatesHistoryOnceWithoutChangingTheRoot() throws {
        let fixture = try GitFixture()
        let support = WorkspaceStore(location: fixture.support)
        let store = AgentActivityStore(support: support)
        let route = UUID()
        _ = try store.prepare(id: route, program: .codex, now: epoch)
        var state = AgentActivity(id: route, program: .codex, now: epoch)
        state.receive(try codex("UserPromptSubmit", turn: "old"), hook: "codex", now: epoch)
        state.receive(try codex("UserPromptSubmit"), hook: "codex", now: epoch)
        for index in 0..<128 {
            let payload = ["tool_use_id": "normal-\(index)"]
            state.receive(try codex("PreToolUse", extra: payload), hook: "codex", now: epoch)
            state.receive(try codex("PostToolUse", extra: payload), hook: "codex", now: epoch)
        }
        let folder = try #require(
            try support.directory("Activity-v1", create: false)?.child(route.uuidString, create: false))
        #expect(try folder.publish(WorkflowText.encode(state), as: "signal.json", replace: true))
        let patch = "*** Begin Patch\n*** Add File: /repo/sibling/A.swift\n+private\n*** End Patch"
        let tool: [String: Any] = [
            "tool_name": "apply_patch", "tool_use_id": "overflow", "tool_input": ["command": patch],
        ]
        func send(_ event: String, _ time: Double, turn: String = "turn-A", fields: [String: Any]? = nil) throws {
            store.receive(
                id: route, hook: event.contains("ToolUse") ? "codex-tool" : "codex",
                data: try codex(event, turn: turn, extra: fields ?? tool), now: epoch.addingTimeInterval(time))
        }
        func snapshot() throws -> AgentActivitySnapshot {
            try store.snapshot(id: route, program: .codex, now: epoch.addingTimeInterval(20))
        }
        try send("PreToolUse", 1)
        try send("PostToolUse", 2, turn: "old")
        try send("PostToolUse", 3, fields: tool.merging(["tool_response": ["success": false]]) { $1 })
        #expect(try snapshot().locations.isEmpty)
        try send("PostToolUse", 4)
        let confirmed = try snapshot()
        #expect(confirmed.root == state)
        #expect(confirmed.locations.count == 1)
        #expect(confirmed.locations.first?.prefixes == LocationPrefixes("/repo/sibling"))
        try send("PostToolUse", 5)
        try send("Interrupt", 6)
        try send("PostToolUse", 7, fields: tool.merging(["tool_use_id": "after-interrupt"]) { $1 })
        #expect(try snapshot().locations == confirmed.locations)
        #expect(try snapshot().root.last?.kind == .interrupted)
    }
}
