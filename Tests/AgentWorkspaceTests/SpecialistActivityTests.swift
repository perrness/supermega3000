import Foundation
import SwiftUI
import Testing

@testable import AgentWorkspace

@Suite
struct SpecialistActivityTests {
    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    private func codex(
        _ name: String, agent: String = "private-child-a", turn: String = "private-turn-a",
        session: String = "private-root", extra: [String: Any] = [:]
    ) throws -> Data {
        var payload: [String: Any] = [
            "session_id": session, "cwd": "/private/checkout", "hook_event_name": name,
            "transcript_path": "/private/transcript",
        ]
        if name == "SessionStart" {
            payload["source"] = "startup"
        } else {
            payload["turn_id"] = turn
            payload["agent_id"] = agent
            payload["agent_type"] = "implementer"
            if name == "SubagentStop" { payload["stop_hook_active"] = false }
        }
        payload.merge(extra) { _, replacement in replacement }
        return try JSONSerialization.data(withJSONObject: payload)
    }

    private func shellFixture() throws -> (URL, WorkspaceStore, AgentActivityStore) {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        let support = WorkspaceStore(location: path.appendingPathComponent("Support"))
        return (path, support, AgentActivityStore(support: support, helper: URL(fileURLWithPath: "/Applications/App")))
    }

    @Test func codexLifecycleToolEvidenceAndSameRoleParallelism() throws {
        let (path, support, store) = try shellFixture()
        defer { try? FileManager.default.removeItem(at: path) }
        let id = UUID()
        let config = try store.prepare(id: id, program: .codex, now: epoch)
        #expect(
            config.contains(
                #"SubagentStart=[{hooks=[{type="command",command="exec '/Applications/App' --agent-workspace-hook codex-specialist""#
            ))
        #expect(config.contains("SubagentStop"))
        func send(
            _ event: String, command: String = "codex-specialist", at seconds: TimeInterval,
            agent: String = "private-child-a", turn: String = "private-turn-a",
            extra: [String: Any] = [:]
        ) throws {
            store.receive(
                id: id, hook: command, data: try codex(event, agent: agent, turn: turn, extra: extra),
                now: epoch.addingTimeInterval(seconds))
        }
        func state() throws -> SpecialistActivity? { try store.snapshot(id: id, program: .codex).specialists }

        try send("SubagentStart", at: 1)
        #expect(try state() == nil)
        try send("SessionStart", command: "codex", at: 2)
        let root = try store.read(id: id, program: .codex)
        try send("SubagentStart", at: 3)
        try send("SubagentStart", at: 4, agent: "private-child-b")
        try send(
            "PostToolUse", command: "codex-tool", at: 5,
            extra: [
                "tool_name": "apply_patch", "tool_use_id": "private-call",
                "tool_input": ["command": "sensitive arguments"],
                "tool_response": "sensitive result",
            ])
        try send("SubagentStop", at: 6, extra: ["last_assistant_message": "private result"])
        try send("SubagentStart", at: 7)
        try send("PostToolUse", command: "codex-tool", at: 8, extra: ["tool_name": "late", "tool_use_id": "late-call"])

        let now = epoch.addingTimeInterval(10)
        let reading = try #require(try state()).reading(since: epoch, now: now)
        #expect(reading.rows.map(\.role) == ["implementer", "implementer"])
        #expect(reading.rows.map { $0.status(at: now) } == [.active, .stopped])
        #expect(reading.rows.map { $0.elapsed(at: now) } == [6, 3])
        #expect(reading.rows.last?.tool == "apply_patch")
        #expect(reading.rows.first?.status(at: epoch.addingTimeInterval(64)) == .lastReported)
        #expect(reading.rows.first?.elapsed(at: epoch.addingTimeInterval(64)) == 0)
        #expect(try store.read(id: id, program: .codex) == root)
        try send("SubagentStart", at: 9, turn: "private-follow-up")
        #expect(try state()?.rows.count == 3)

        let folder = try #require(
            try support.directory("Activity-v1", create: false)?.child(id.uuidString, create: false))
        let bytes = try #require(try folder.read("specialists.json", limit: SpecialistActivity.fileLimit))
        let saved = String(decoding: bytes, as: UTF8.self)
        for privateValue in ["private", "sensitive", "transcript", "checkout", "command", "late-call"] {
            #expect(!saved.contains(privateValue))
        }
        store.retire(id: id, program: .codex)
        #expect(try folder.names(limit: 8).isEmpty)
    }

    @Test func copilotNoticeOutOfOrderTiesAndLateProgress() throws {
        let (path, _, store) = try shellFixture()
        defer { try? FileManager.default.removeItem(at: path) }
        let id = UUID()
        let prepared = try URL(fileURLWithPath: store.prepare(id: id, program: .copilot, now: epoch))
        let data = try Data(contentsOf: prepared.appendingPathComponent("hooks.json"))
        let hooks = try #require(
            (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["hooks"] as? [String: Any])
        for command in ["subagentStart", "subagentStop", "postToolUse", "postToolUseFailure"] {
            let event = try #require((hooks[command] as? [[String: Any]])?.first)
            #expect(event["args"] as? [String] == ["--agent-workspace-hook", command])
        }
        #expect(hooks["preToolUse"] == nil)

        func send(_ command: String, at seconds: Int, _ fields: [String: Any]) throws {
            let date = epoch.addingTimeInterval(Double(seconds))
            var object: [String: Any] = [
                "cwd": "/private", "sessionId": "private-root", "timestamp": Int64(date.timeIntervalSince1970 * 1000),
            ]
            object.merge(fields) { _, replacement in replacement }
            store.receive(id: id, hook: command, data: try JSONSerialization.data(withJSONObject: object), now: date)
        }
        func reading(at seconds: Double) throws -> SpecialistActivity.Reading {
            try #require(try store.snapshot(id: id, program: .copilot).specialists)
                .reading(since: epoch, now: epoch.addingTimeInterval(seconds))
        }

        try send("sessionStart", at: 0, ["source": "startup"])
        try send("subagentStart", at: 1, ["agentName": "tester"])
        #expect(try reading(at: 2).rows.isEmpty)
        #expect(try reading(at: 2).notice?.role == "tester")
        #expect(try reading(at: 13).notice == nil)
        try send(
            "postToolUseFailure", at: 3,
            [
                "agentId": "private-worker", "agentType": "tester", "toolName": "/private/path", "error": "sensitive",
            ])
        #expect(try reading(at: 4).rows.first?.status(at: epoch.addingTimeInterval(4)) == .recent)
        #expect(try reading(at: 4).rows.first?.tool == "Tool")
        #expect(try reading(at: 9).rows.first?.status(at: epoch.addingTimeInterval(9)) == .lastReported)
        try send(
            "subagentStop", at: 3,
            [
                "agentId": "private-worker", "agentName": "tester", "stopReason": "end_turn",
            ])
        try send("postToolUse", at: 5, ["agentId": "private-worker", "agentType": "tester", "toolName": "late"])
        try send("subagentStart", at: 2, ["agentId": "private-worker", "agentName": "tester"])
        let finished = try #require(try reading(at: 6).rows.first)
        #expect(finished.stopped && finished.started == nil && finished.tool == "Tool")
        #expect(finished.elapsed(at: epoch.addingTimeInterval(6)) == nil)
        store.retire(id: id, program: .copilot)
        #expect(!FileManager.default.fileExists(atPath: prepared.path))
    }

    @Test func copilotChildLocalToolReportsRequireThePinnedParent() throws {
        let (path, support, store) = try shellFixture()
        defer { try? FileManager.default.removeItem(at: path) }
        let id = UUID()
        _ = try store.prepare(id: id, program: .copilot, now: epoch)
        func send(
            _ command: String, at second: Double, session: String = "private-root",
            _ fields: [String: Any] = [:]
        ) throws {
            let date = epoch.addingTimeInterval(second)
            var payload: [String: Any] = [
                "sessionId": session, "cwd": "/private/checkout",
                "timestamp": Int64(date.timeIntervalSince1970 * 1_000),
            ]
            payload.merge(fields) { _, replacement in replacement }
            store.receive(id: id, hook: command, data: try JSONSerialization.data(withJSONObject: payload), now: date)
        }
        func snapshot() throws -> AgentActivitySnapshot { try store.snapshot(id: id, program: .copilot) }

        try send("sessionStart", at: 0, ["source": "startup"])
        let root = try snapshot().root
        let lifecycle = [
            "agentId": "private-worker", "parentAgentId": "private-root",
            "agentName": "explore", "agentType": "explore",
        ]
        try send("subagentStart", at: 1, lifecycle)
        let childResult: [String: Any] = [
            "agentId": "private-worker", "parentAgentId": "private-root", "agentType": "explore", "toolName": "view",
            "toolArgs": ["path": "/private/checkout/Demo.swift"],
            "toolResult": ["resultType": "success", "textResultForLlm": "sensitive response"],
        ]
        try send("postToolUse", at: 2, session: "private-worker", childResult)
        #expect(try snapshot().specialists?.rows.first?.actions.first?.title == "Read Demo.swift")
        let failure = childResult.merging(["error": "sensitive failure"]) { _, replacement in replacement }
        try send("postToolUseFailure", at: 3, session: "private-worker", failure)
        let before = try #require(try snapshot().specialists)
        #expect(before.rows.count == 1)
        #expect(before.rows.first?.actions.map(\.title) == ["view failed", "Read Demo.swift"])

        for overrides: [String: Any] in [
            ["parentAgentId": "foreign-root"], ["parentAgentId": "private-worker"],
            ["parentAgentId": "../private-root"], ["parentAgentId": 42], ["parentAgentId": NSNull()],
            ["agentType": "../unsafe"], ["agentId": "../unsafe"], ["parent_agent_id": "foreign-root"],
            ["sessionId": "foreign-root"],
        ] {
            try send(
                "postToolUse", at: 4, session: "private-worker",
                childResult.merging(overrides) { _, replacement in replacement })
        }
        var noParent = childResult
        noParent["parentAgentId"] = nil
        try send("postToolUseFailure", at: 4, session: "private-worker", noParent)
        var noRole = childResult
        noRole["agentType"] = nil
        try send("postToolUse", at: 4, session: "private-worker", noRole)
        try send("postToolUse", at: 4, childResult.merging(["parentAgentId": "foreign-root"]) { _, v in v })
        try send(
            "subagentStop", at: 4,
            lifecycle.merging(["parentAgentId": "foreign-root", "stopReason": "end_turn"]) {
                _, replacement in replacement
            })
        #expect(try snapshot().specialists == before)
        #expect(try snapshot().root == root)

        // Continue to accept root-session tool reports without a parent marker.
        try send("postToolUse", at: 5, noParent)
        try send("subagentStop", at: 6, lifecycle.merging(["stopReason": "end_turn"]) { _, replacement in replacement })
        let stop = try #require(try snapshot().specialists)
        #expect(stop.rows.count == 1 && stop.rows.first?.stopped == true)
        #expect(stop.rows.first?.actions.map(\.title) == ["Read Demo.swift", "view failed", "Read Demo.swift"])
        #expect(try snapshot().root == root)
        let folder = try #require(
            try support.directory("Activity-v1", create: false)?.child(id.uuidString, create: false))
        let bytes = try #require(try folder.read("specialists.json", limit: SpecialistActivity.fileLimit))
        let saved = String(decoding: bytes, as: UTF8.self)
        for raw in ["private", "sensitive", "toolArgs", "toolResult", "parentAgentId"] { #expect(!saved.contains(raw)) }
    }

    @Test func malformedForeignLockedAndCorruptSpecialistsDoNotChangeRoot() throws {
        let (path, support, store) = try shellFixture()
        defer { try? FileManager.default.removeItem(at: path) }
        let id = UUID(), now = epoch.addingTimeInterval(1)
        _ = try store.prepare(id: id, program: .codex, now: epoch)
        store.receive(id: id, hook: "codex", data: try codex("SessionStart"), now: epoch)
        let root = try store.read(id: id, program: .codex)
        let folder = try #require(
            try support.directory("Activity-v1", create: false)?.child(id.uuidString, create: false))
        let child = try codex("SubagentStart")
        for data in [
            try codex("SubagentStart", session: "different-session"), try codex("SubagentStart", agent: "../unsafe"),
            Data("malformed".utf8), Data(repeating: 32, count: AgentEvent.limit + 1),
        ] {
            store.receive(id: id, hook: "codex-specialist", data: data, now: now)
        }
        try folder.locked {
            store.receive(id: id, hook: "codex-specialist", data: child, now: now)
            store.receive(id: id, hook: "codex-tool", data: try codex("PostToolUse"), now: now)
        }
        #expect(try store.snapshot(id: id, program: .codex).specialists == nil)
        store.receive(id: id, hook: "codex-specialist", data: child, now: now)
        #expect(try store.snapshot(id: id, program: .codex).specialists?.rows.count == 1)
        let corrupt = Data("other owner's content".utf8)
        _ = try folder.publish(corrupt, as: "specialists.json", replace: true)
        store.receive(id: id, hook: "codex-specialist", data: child, now: now)
        #expect(try store.snapshot(id: id, program: .codex).specialists == nil)
        #expect(try store.read(id: id, program: .codex) == root)
        store.retire(id: id, program: .codex)
        #expect(try folder.read("specialists.json", limit: 1024) == corrupt)
        #expect(try folder.names(limit: 8) == ["specialists.json"])
    }

    @Test func malformedRootCommandsInvalidateWhileSupplementalCommandsLeaveRootAlone() throws {
        let (path, _, store) = try shellFixture()
        defer { try? FileManager.default.removeItem(at: path) }
        let now = epoch.addingTimeInterval(1)
        let codexID = UUID()
        let broken: [Data] = [Data(), Data("{".utf8), Data(repeating: 0x20, count: AgentEvent.limit + 1)]
        let working = try JSONSerialization.data(
            withJSONObject: [
                "hook_event_name": "PreModelRequest", "cwd": "/", "session_id": "root", "thread_id": "root",
                "kind": "sampling", "turn_id": "turn", "request_id": "request", "attempt_number": 1,
            ] as [String: Any])
        for (index, data) in broken.enumerated() {
            let id = index == 0 ? codexID : UUID()
            _ = try store.prepare(id: id, program: .codex, now: epoch)
            store.receive(id: id, hook: "codex", data: working, now: now)
            let root = try store.read(id: id, program: .codex)
            #expect(root.last?.kind == .working)
            for command in ["codex-specialist", "codex-tool"] {
                store.receive(id: id, hook: command, data: data, now: now)
                #expect(try store.read(id: id, program: .codex) == root)
            }
            let tagged = Data(#"{"hook_event_name":"PostModelRequest","agent_id":"child"}"#.utf8)
            store.receive(id: id, hook: "codex", data: tagged, now: now)
            #expect(try store.read(id: id, program: .codex) == root)
            store.receive(id: id, hook: "codex", data: data, now: now)
            #expect(try store.read(id: id, program: .codex).problem == .invalid)
        }

        for command in ["notification", "errorOccurred"] {
            let id = UUID()
            _ = try store.prepare(id: id, program: .copilot, now: epoch)
            let prompt = try JSONSerialization.data(
                withJSONObject: [
                    "sessionId": "root", "cwd": "/", "timestamp": Int64(now.timeIntervalSince1970 * 1_000),
                    "prompt": "ignored",
                ] as [String: Any])
            store.receive(id: id, hook: "userPromptSubmitted", data: prompt, now: now)
            let root = try store.read(id: id, program: .copilot)
            #expect(root.last?.kind == .submitted)
            for command in [
                "postToolUse", "postToolUseFailure", "userPromptTransformed", "subagentStart", "subagentStop",
            ] {
                store.receive(id: id, hook: command, data: Data(), now: now)
                #expect(try store.read(id: id, program: .copilot) == root)
            }
            store.receive(id: id, hook: command, data: Data(), now: now)
            #expect(try store.read(id: id, program: .copilot).problem == .invalid)
        }
    }

    @Test func retireWaitsForAnInFlightWriterBeforeRemovingMatchingFiles() throws {
        let (path, support, store) = try shellFixture()
        defer { try? FileManager.default.removeItem(at: path) }
        let id = UUID()
        _ = try store.prepare(id: id, program: .codex, now: epoch)
        store.receive(id: id, hook: "codex", data: try codex("SessionStart"), now: epoch)
        store.receive(id: id, hook: "codex-specialist", data: try codex("SubagentStart"), now: epoch)
        let folder = try #require(
            try support.directory("Activity-v1", create: false)?.child(id.uuidString, create: false))
        let started = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
        try folder.locked {
            Thread.detachNewThread {
                started.signal()
                store.retire(id: id, program: .codex)
                finished.signal()
            }
            try #require(started.wait(timeout: .now() + .seconds(5)) == .success)
            #expect(finished.wait(timeout: .now() + .milliseconds(35)) == .timedOut)
        }
        try #require(finished.wait(timeout: .now() + .seconds(5)) == .success)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func concurrentChildHooksKeepAllReportsAndThePinnedRoot() async throws {
        let (path, _, store) = try shellFixture()
        defer { try? FileManager.default.removeItem(at: path) }
        let id = UUID(), now = epoch.addingTimeInterval(1)
        _ = try store.prepare(id: id, program: .codex, now: epoch)
        store.receive(id: id, hook: "codex", data: try codex("SessionStart"), now: epoch)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<6 {
                let payload = try codex("SubagentStart", agent: "worker-\(index)")
                group.addTask {
                    store.receive(id: id, hook: "codex-specialist", data: payload, now: now)
                }
            }
            try await group.waitForAll()
        }
        let result = try store.snapshot(id: id, program: .codex)
        #expect(result.root.last?.kind == .start)
        #expect(result.specialists?.rows.count == 6)
        #expect(Set(result.specialists?.rows.map(\.number) ?? []).count == 6)
    }

    @Test func boundedRetentionKeepsNewProgressAndEvictsStoppedRowsFirst() throws {
        func event(_ name: String, agent: String, at seconds: Int, extra: [String: Any] = [:]) throws -> SpecialistEvent
        {
            let data = try codex(name, agent: agent, extra: extra)
            let route = SpecialistEvent.classify(data, command: "codex", now: epoch.addingTimeInterval(Double(seconds)))
            guard case .specialist(let event) = route else { throw AgentEvent.Invalid.payload }
            return event
        }
        let oldest = try event("SubagentStart", agent: "oldest", at: 1)
        var state = SpecialistActivity(id: UUID(), program: .codex, session: oldest.session)
        state.receive(oldest)
        for index in 0..<23 {
            state.receive(try event("SubagentStart", agent: "worker-\(index)", at: index + 2))
        }
        let working = state.rows
        state.receive(try event("SubagentStart", agent: "excess", at: 25))
        #expect(state.rows == working, "A new launch must never displace a currently working specialist")
        #expect(state.reading(since: epoch, now: epoch.addingTimeInterval(26)).limited)
        let stop = try event("SubagentStop", agent: "worker-22", at: 25)
        state.receive(stop)
        let first = try event("SubagentStart", agent: "new-worker", at: 26)
        state.receive(first)
        state.receive(try event("SubagentStart", agent: "worker-22", at: 27))
        #expect(state.rows.count == 24)
        #expect(state.rows.contains { $0.id == oldest.key })
        #expect(state.rows.contains { $0.id == first.key })
        #expect(!state.rows.contains { $0.id == stop.key })
        for index in 1...40 {
            state.receive(
                try event(
                    "PreModelRequest", agent: "new-worker", at: 27 + index,
                    extra: [
                        "kind": "sampling", "thread_id": "new-worker", "request_id": "request-\(index)",
                        "attempt_number": 1,
                    ]))
        }
        let tool = try event(
            "PostToolUse", agent: "new-worker", at: 70,
            extra: [
                "tool_name": "mcp__workspace__read_large_document_name",
                "tool_use_id": "call",
            ])
        state.receive(tool)
        let row = try #require(state.rows.first { $0.id == first.key })
        #expect(row.samples.count == 32)
        #expect(row.observed == epoch.addingTimeInterval(70))
        #expect(row.tool == "mcp__workspace__read_large_document_name")
        #expect(state.valid(since: epoch))
        #expect(try WorkflowText.encode(state).count < SpecialistActivity.fileLimit)
    }

    @Test func toolDescriptionsKeepOnlySafeActionsAndBasenames() throws {
        func activity(_ tool: String, _ input: [String: Any]) throws -> SpecialistAction {
            let data = try codex(
                "PreToolUse",
                extra: [
                    "tool_name": tool, "tool_use_id": "demo-call", "tool_input": input,
                ])
            guard case .specialist(let event) = SpecialistEvent.classify(data, command: "codex-tool", now: epoch)
            else { throw AgentEvent.Invalid.payload }
            return try #require(event.action)
        }
        let patch = try activity(
            "apply_patch",
            [
                "command":
                    "*** Begin Patch\n*** Update File: /tmp/private/TerminalGrid.swift\n@@\n+secret body\n*** End Patch"
            ])
        #expect(patch.title == "Editing TerminalGrid.swift")
        let test = try activity("Bash", ["command": "swift test --filter PrivateFixtureTests"])
        #expect(test.title == "Running tests")
        #expect(try activity("Bash", ["command": "sed -n '10,18p' Sources/Agent.swift"]).title == "Reading Agent.swift")
        #expect(try activity("Bash", ["command": "rg 'private pattern' Sources"]).title == "Searching code")
        #expect(try activity("Bash", ["command": "git diff --cached"]).title == "Reviewing changes")
        #expect(try activity("Bash", ["command": "make app"]).title == "Building the app")
        #expect(try activity("view", ["path": "src/Widget.tsx"]).title == "Reading Widget.tsx")
        let spawn = try activity("collaborationspawn_agent", [:])
        #expect(spawn.kind == .dispatch && spawn.tool == "spawn_agent")
        let wait = try activity("collaborationwait_agent", [:])
        #expect(wait.kind == .wait && wait.title == "Waiting for specialists" && wait.tool == "wait_agent")
        let question = try activity("functionsrequest_user_input_async", [:])
        #expect(question.kind == .question && question.tool == "request_user_input_async")
        #expect(
            SpecialistAction.tool(
                "functionsrequest_user_input_async", input: nil, phase: .returned,
                date: epoch
            ).title == "Requested input")
        #expect(try activity("othercollaborationwait_agent", [:]).kind == .tool)
        for name in [
            ".env", "secrets.json", "auth.json", "token.txt", "ID_RSA", "client.pem",
            "credentials.yaml", "key.p12", "A\nB.swift", "foo/../Bar.swift", "$(whoami).swift",
            "https://site/Foo.swift", "private.exe", "id_rsa.pub", "trace-1ed802f4-a3d2-4192-9b08-0d93e434ce8a.swift",
            "c94fc3eda094187c.swift", "060831129411.json", "req_xyz123.swift", "server-key.json",
            String(repeating: "a", count: 80) + ".swift",
        ] {
            #expect(try activity("view", ["path": name]).file == nil, "\(name)")
        }
        for command in [
            "cat Leaf.swift && cat secret.txt", "echo private.swift", "cat x > Notes.swift",
            "cat /tmp/dir/a.swift | head", "cat `date`.swift",
        ] {
            #expect(try activity("Bash", ["command": command]).file == nil)
        }
        let bytes = try WorkflowText.encode([patch, test])
        let stored = String(decoding: bytes, as: UTF8.self)
        for secret in ["secret body", "demo-call", "swift test", "PrivateFixtureTests", "private", "/tmp"] {
            #expect(!stored.contains(secret))
        }
    }

    @Test func freshnessAndManualDisclosureSurviveAGap() throws {
        let id = UUID()
        let data = try codex("SubagentStart")
        let start = epoch.addingTimeInterval(1)
        guard case .specialist(let event) = SpecialistEvent.classify(data, command: "codex-specialist", now: start)
        else {
            Issue.record("Expected the specialist start fixture to decode")
            return
        }

        var state = SpecialistActivity(id: id, program: .codex, session: event.session)
        state.receive(event)
        var panel = SpecialistObservation(since: epoch)
        panel.update(state, sinceSession: epoch, now: start)
        #expect(panel.visible)
        let gap = epoch.addingTimeInterval(2)
        panel.lose(at: gap)
        panel.update(state, sinceSession: epoch, now: gap)
        #expect(!panel.visible)

        let stop = try codex("SubagentStop")
        let end = epoch.addingTimeInterval(3)
        guard case .specialist(let completion) = SpecialistEvent.classify(stop, command: "codex-specialist", now: end)
        else {
            Issue.record("Expected the specialist stop fixture to decode")
            return
        }
        state.receive(completion)
        panel.update(state, sinceSession: epoch, now: end)
        #expect(panel.visible)
        #expect(panel.reading(at: end)?.rows.first?.elapsed(at: end) == nil)

        var reattached = SpecialistObservation(since: epoch.addingTimeInterval(4))
        reattached.update(state, sinceSession: epoch, now: epoch.addingTimeInterval(4))
        #expect(!reattached.visible)
        var future = SpecialistObservation(since: epoch)
        future.update(state, sinceSession: epoch, now: start)
        future.update(state, sinceSession: epoch, now: end)
        #expect(!future.visible)
    }

    @Test func queuedLaunchRequestsClearIndependentlyWithoutCreatingPhantomWorkers() throws {
        let (path, _, store) = try shellFixture()
        defer { try? FileManager.default.removeItem(at: path) }
        let id = UUID()
        _ = try store.prepare(id: id, program: .codex, now: epoch)
        store.receive(id: id, hook: "codex", data: try codex("SessionStart"), now: epoch)
        func deliver(
            _ name: String, _ call: String, _ seconds: Double, turn: String = "private-parent-turn",
            tool: String = "spawn_agent"
        ) throws {
            let data = try JSONSerialization.data(
                withJSONObject: [
                    "session_id": "private-root", "turn_id": turn, "cwd": "/private/path",
                    "hook_event_name": name, "prompt": "private request", "tool_name": tool,
                    "tool_use_id": call, "tool_input": ["agent_type": "reviewer", "message": "private message"],
                    "tool_response": "private response",
                ] as [String: Any])
            store.receive(
                id: id, hook: name == "UserPromptSubmit" ? "codex" : "codex-tool",
                data: data, now: epoch.addingTimeInterval(seconds))
        }
        func reading(_ seconds: Double) throws -> SpecialistActivity.Reading {
            let snapshot = try store.snapshot(id: id, program: .codex)
            return try #require(snapshot.specialists).reading(since: epoch, now: epoch.addingTimeInterval(seconds))
        }
        try deliver("UserPromptSubmit", "private-submission", 1)
        try deliver("PreToolUse", "private-call-1", 2)
        try deliver("PreToolUse", "private-call-2", 3, tool: "collaborationspawn_agent")
        try deliver("PreToolUse", "private-call-2", 4, tool: "collaborationspawn_agent")
        try deliver("PreToolUse", "private-foreign-call", 4.5, tool: "othercollaborationspawn_agent")
        let queued = try reading(5)
        #expect(queued.pending.map(\.role) == ["reviewer", "reviewer"] && queued.rows.isEmpty)
        #expect(queued.hasEvidence)
        #expect(try reading(34).pending.isEmpty)
        try deliver("PostToolUse", "private-call-1", 6)
        #expect(try reading(6).pending.map(\.id) == [queued.pending[1].id])
        let rootBeforeChild = try store.read(id: id, program: .codex)
        let start = try codex("SubagentStart", extra: ["agent_type": "reviewer"])
        store.receive(id: id, hook: "codex-specialist", data: start, now: epoch.addingTimeInterval(7))
        #expect(try store.read(id: id, program: .codex) == rootBeforeChild)
        try deliver("PostToolUse", "private-call-2", 8, tool: "collaborationspawn_agent")
        try deliver("PreToolUse", "private-call-2", 9, tool: "collaborationspawn_agent")
        let active = try reading(9)
        #expect(active.rows.count == 1 && active.pending.isEmpty)
        try deliver("PostToolUse", "private-before-pre", 10)
        try deliver("PreToolUse", "private-before-pre", 11)
        #expect(try reading(11).pending.isEmpty)
        try deliver("UserPromptSubmit", "private-submission", 12, turn: "private-next-turn")
        try deliver("PreToolUse", "private-call-2", 13, turn: "private-next-turn")
        try deliver("PostToolUse", "private-call-2", 14)
        let newRequest = try #require(try reading(14).pending.first)
        #expect(newRequest.id != queued.pending[1].id)
        #expect(newRequest.call == queued.pending[1].call)
        try deliver("PostToolUse", "private-call-2", 15, turn: "private-next-turn")
        #expect(try reading(15).pending.isEmpty)
        let contents = try WorkflowText.encode(store.snapshot(id: id, program: .codex).specialists)
        #expect(!String(decoding: contents, as: UTF8.self).contains("private"))
    }

    @Test func historyPairsCallsBoundsRecentActionsAndStopsWaiting() throws {
        let (path, _, store) = try shellFixture()
        defer { try? FileManager.default.removeItem(at: path) }
        let id = UUID()
        _ = try store.prepare(id: id, program: .codex, now: epoch)
        store.receive(id: id, hook: "codex", data: try codex("SessionStart"), now: epoch)
        store.receive(
            id: id, hook: "codex-specialist", data: try codex("SubagentStart"), now: epoch.addingTimeInterval(1))
        func send(_ event: String, _ number: Int, _ second: Double, tool: String = "Bash") throws {
            let data = try codex(
                event,
                extra: [
                    "tool_name": tool, "tool_use_id": "private-call-\(number)",
                    "tool_input": ["command": "cat /private/Sample\(number).swift"],
                    "tool_response": "private contents",
                ])
            store.receive(id: id, hook: "codex-tool", data: data, now: epoch.addingTimeInterval(second))
        }
        func snapshot() throws -> SpecialistActivity {
            let snapshot = try store.snapshot(id: id, program: .codex)
            return try #require(snapshot.specialists)
        }
        for index in 1...8 {
            try send("PreToolUse", index, Double(index * 2))
            try send("PostToolUse", index, Double(index * 2 + 1))
        }
        let seen = try snapshot()
        let titles = try #require(seen.rows.first).actions.map(\.title)
        #expect(titles == (4...8).reversed().map { "Read request · Sample\($0).swift" })
        try send("PreToolUse", 8, 18)
        #expect(try snapshot() == seen)
        try send("PreToolUse", 9, 19, tool: "request_user_input")
        let waiting = try #require(try snapshot().rows.first)
        #expect(waiting.status(at: epoch.addingTimeInterval(20)) == .waiting)
        #expect(waiting.elapsed(at: epoch.addingTimeInterval(20)) == 19)
        try send("PostToolUse", 9, 21, tool: "request_user_input")
        let reading = try snapshot().reading(since: epoch.addingTimeInterval(18), now: epoch.addingTimeInterval(22))
        #expect(reading.rows.first?.actions.map(\.title) == ["Input returned"])
        #expect(reading.rows.first?.started == nil)
        let stopped = epoch.addingTimeInterval(22)
        store.receive(id: id, hook: "codex-specialist", data: try codex("SubagentStop"), now: stopped)
        let final = try #require(try snapshot().rows.first)
        #expect(final.status(at: stopped) == .stopped)
        #expect(final.elapsed(at: stopped.addingTimeInterval(500)) == 21)
        #expect(!String(decoding: try WorkflowText.encode(final), as: UTF8.self).contains("private"))
    }

    @Test func overlappingToolsKeepTheOpenWaitAndNewestInProgressTool() throws {
        let (path, _, store) = try shellFixture()
        defer { try? FileManager.default.removeItem(at: path) }
        let id = UUID()
        _ = try store.prepare(id: id, program: .codex, now: epoch)
        store.receive(id: id, hook: "codex", data: try codex("SessionStart"), now: epoch)
        store.receive(id: id, hook: "codex-specialist", data: try codex("SubagentStart"), now: epoch)
        func send(_ phase: String, _ tool: String, call: String, second: Double) throws {
            let data = try codex(
                phase,
                extra: [
                    "tool_name": tool, "tool_use_id": call,
                    "tool_input": ["path": "/private/Widget.swift"], "tool_response": "private result",
                ])
            store.receive(id: id, hook: "codex-tool", data: data, now: epoch.addingTimeInterval(second))
        }
        func row() throws -> SpecialistActivity.Row {
            try #require(try store.snapshot(id: id, program: .codex).specialists?.rows.first)
        }

        try send("PreToolUse", "read_file", call: "read", second: 1)
        try send("PreToolUse", "request_user_input", call: "ask", second: 2)
        try send("PreToolUse", "edit_file", call: "edit", second: 3)
        try send("PostToolUse", "read_file", call: "read", second: 4)
        let now = epoch.addingTimeInterval(6)
        #expect(try row().status(at: now) == .waiting)
        #expect(try row().currentAction(at: now)?.kind == .question)
        try send("PostToolUse", "request_user_input", call: "ask", second: 5)
        #expect(try row().currentAction(at: now)?.title == "Editing Widget.swift")
        try send("PostToolUse", "edit_file", call: "edit", second: 6)
        #expect(try row().currentAction(at: now)?.title == "Edit request · Widget.swift")
        #expect(try row().inFlight.isEmpty)
        try send("PostToolUse", "read_file", call: "reordered", second: 7)
        try send("PreToolUse", "read_file", call: "reordered", second: 8)
        #expect(try row().inFlight.isEmpty)
    }

    @Test func permissionWaitSurvivesEarlierToolReturnAndInFlightCallsUseEventTime() throws {
        let (path, _, store) = try shellFixture()
        defer { try? FileManager.default.removeItem(at: path) }
        let id = UUID()
        _ = try store.prepare(id: id, program: .codex, now: epoch)
        store.receive(id: id, hook: "codex", data: try codex("SessionStart"), now: epoch)
        store.receive(id: id, hook: "codex-specialist", data: try codex("SubagentStart"), now: epoch)
        func send(_ event: String, tool: String, call: String? = nil, second: Double) throws {
            var extra: [String: Any] = [
                "tool_name": tool, "tool_input": ["path": "Source.swift"], "tool_response": "ignored",
            ]
            extra["tool_use_id"] = call
            store.receive(
                id: id, hook: event == "PermissionRequest" ? "codex" : "codex-tool",
                data: try codex(event, extra: extra), now: epoch.addingTimeInterval(second))
        }
        func row() throws -> SpecialistActivity.Row {
            try #require(try store.snapshot(id: id, program: .codex).specialists?.rows.first)
        }

        try send("PreToolUse", tool: "edit_file", call: "edit", second: 3)
        try send("PreToolUse", tool: "read_file", call: "read", second: 2)
        let now = epoch.addingTimeInterval(8)
        #expect(try row().currentAction(at: now)?.kind == .edit)
        try send("PostToolUse", tool: "read_file", call: "read", second: 5)
        try send("PermissionRequest", tool: "edit_file", call: "edit", second: 4)
        #expect(try row().status(at: now) == .waiting)
        #expect(try row().currentAction(at: now)?.kind == .permission)
        try send("PermissionRequest", tool: "view", second: 6)
        try send("PostToolUse", tool: "view", call: "view", second: 7)
        #expect(try row().status(at: now) == .waiting)
        #expect(try row().permission(at: now)?.tool == "edit_file")
        try send("PostToolUse", tool: "edit_file", call: "edit", second: 8)
        #expect(try row().status(at: now) == .active)
        #expect(try row().permission(at: now) == nil)
        try send("PermissionRequest", tool: "edit_file", call: "edit", second: 9)
        #expect(try row().status(at: epoch.addingTimeInterval(9)) == .active)

        try send("PermissionRequest", tool: "edit_file", call: "second-edit", second: 11)
        try send("PreToolUse", tool: "edit_file", call: "second-edit", second: 10)
        #expect(try row().status(at: epoch.addingTimeInterval(11)) == .waiting)
        try send("PostToolUse", tool: "edit_file", call: "second-edit", second: 12)
        try send("PermissionRequest", tool: "edit_file", call: "third-edit", second: 13)
        try send("PreToolUse", tool: "edit_file", call: "third-edit", second: 14)
        #expect(try row().status(at: epoch.addingTimeInterval(14)) == .active)
        try send("PostToolUse", tool: "edit_file", call: "third-edit", second: 14.5)

        let longTool = "mcp__codex_apps__github__get_pull_request_review_threads"
        try send("PermissionRequest", tool: longTool, second: 15)
        try send("PreToolUse", tool: longTool, call: "long-tool", second: 16)
        #expect(try row().status(at: epoch.addingTimeInterval(16)) == .waiting)
        try send("PreToolUse", tool: "read_file", call: "read-after-wait", second: 17)
        try send("PostToolUse", tool: longTool, call: "long-tool", second: 18)
        #expect(try row().status(at: epoch.addingTimeInterval(18)) == .active)
        #expect(!String(decoding: try WorkflowText.encode(try row()), as: UTF8.self).contains(longTool))

        try send("PermissionRequest", tool: longTool, second: 20)
        try send("PostToolUse", tool: "read_file", call: "read-after-wait", second: 79)
        #expect(try row().status(at: epoch.addingTimeInterval(79)) == .waiting)
        #expect(try row().status(at: epoch.addingTimeInterval(80)) == .active)
        #expect(try row().currentAction(at: epoch.addingTimeInterval(80))?.kind == .read)
        try send("PermissionRequest", tool: "edit_file", call: "second-edit", second: 81)
        #expect(try row().status(at: epoch.addingTimeInterval(81)) == .active)

        try send("PermissionRequest", tool: "edit_file", call: "fourth-edit", second: 83)
        #expect(try row().status(at: epoch.addingTimeInterval(83)) == .waiting)
        try send("PostToolUse", tool: "edit_file", call: "fourth-edit", second: 82)
        #expect(try row().status(at: epoch.addingTimeInterval(83)) == .active)

        try send("PreToolUse", tool: longTool, call: "parallel-a", second: 84)
        try send("PreToolUse", tool: longTool, call: "parallel-b", second: 85)
        try send("PermissionRequest", tool: longTool, second: 86)
        try send("PostToolUse", tool: longTool, call: "parallel-a", second: 87)
        #expect(try row().status(at: epoch.addingTimeInterval(87)) == .waiting)
        try send("PostToolUse", tool: longTool, call: "parallel-b", second: 88)
        #expect(try row().status(at: epoch.addingTimeInterval(88)) == .active)
    }

    @Test func codexCanAttachANearbyStartAfterProgressWithoutRevivingOldRows() throws {
        let (path, _, store) = try shellFixture()
        defer { try? FileManager.default.removeItem(at: path) }
        let id = UUID()
        _ = try store.prepare(id: id, program: .codex, now: epoch)
        store.receive(id: id, hook: "codex", data: try codex("SessionStart"), now: epoch)
        func send(_ event: String, at second: Double, agent: String = "worker") throws {
            let sampling = event == "PreModelRequest"
            let extra: [String: Any] =
                sampling
                ? ["kind": "sampling", "thread_id": agent, "request_id": "model", "attempt_number": 1] : [:]
            store.receive(
                id: id, hook: sampling ? "codex" : "codex-specialist",
                data: try codex(event, agent: agent, extra: extra),
                now: epoch.addingTimeInterval(second))
        }

        try send("PreModelRequest", at: 1)
        try send("SubagentStart", at: 2)
        try send("SubagentStart", at: 3)
        try send("PreModelRequest", at: 1, agent: "old")
        try send("SubagentStart", at: 80, agent: "old")
        try send("SubagentStop", at: 2, agent: "stopped")
        try send("SubagentStart", at: 3, agent: "stopped")
        let rows = try #require(try store.snapshot(id: id, program: .codex).specialists).rows
        #expect(rows.map(\.started) == [epoch.addingTimeInterval(2), nil, nil])
        #expect(rows.first?.actions.first?.kind == .model)
        #expect(rows.first?.elapsed(at: epoch.addingTimeInterval(4)) == 2)
        #expect(rows.dropFirst().first?.status(at: epoch.addingTimeInterval(80)) == .lastReported)
        #expect(rows.last?.stopped == true)

        try send("PreModelRequest", at: 1, agent: "raced-start-first")
        try send("SubagentStart", at: 1.050, agent: "raced-start-first")
        try send("SubagentStop", at: 1.049, agent: "raced-start-first")
        try send("PreModelRequest", at: 1, agent: "raced-stop-first")
        try send("SubagentStop", at: 1.049, agent: "raced-stop-first")
        try send("SubagentStart", at: 1.050, agent: "raced-stop-first")
        try send("SubagentStart", at: 5, agent: "ordinary-start")
        try send("SubagentStop", at: 4.9, agent: "ordinary-start")

        let reordered = try #require(try store.snapshot(id: id, program: .codex).specialists).rows.suffix(3)
        #expect(reordered.count == 3 && reordered.allSatisfy { $0.stopped && $0.started == nil })
        #expect(reordered.map(\.observed) == [1.049, 1.049, 4.9].map(epoch.addingTimeInterval))
        #expect(reordered.prefix(2).allSatisfy { $0.actions.first?.kind == .model })
        #expect(reordered.allSatisfy { $0.elapsed(at: epoch.addingTimeInterval(10)) == nil })

        let copilot = SpecialistEvent(
            program: .copilot, session: String(repeating: "a", count: 64),
            key: String(repeating: "b", count: 64), kind: .progress, date: epoch, role: nil, tool: nil, sample: nil)
        var copilotState = SpecialistActivity(id: UUID(), program: .copilot, session: copilot.session)
        copilotState.receive(copilot)
        copilotState.receive(
            SpecialistEvent(
                program: .copilot, session: copilot.session, key: copilot.key,
                kind: .start, date: epoch.addingTimeInterval(1), role: nil, tool: nil, sample: nil))
        #expect(copilotState.rows.first?.started == nil)
        let started = epoch.addingTimeInterval(2)
        let key = String(repeating: "c", count: 64)
        copilotState.receive(
            SpecialistEvent(
                program: .copilot, session: copilot.session, key: key,
                kind: .start, date: started, role: nil, tool: nil, sample: nil))
        copilotState.receive(
            SpecialistEvent(
                program: .copilot, session: copilot.session, key: key,
                kind: .stop, date: epoch.addingTimeInterval(1), role: nil, tool: nil, sample: nil))
        #expect(copilotState.rows.last?.stopped == false && copilotState.rows.last?.started == started)
    }

    @Test func previousSnapshotsAndLinkedHistoriesStayIsolated() throws {
        let (path, support, store) = try shellFixture()
        defer { try? FileManager.default.removeItem(at: path) }
        let id = UUID()
        _ = try store.prepare(id: id, program: .codex, now: epoch)
        store.receive(id: id, hook: "codex", data: try codex("SessionStart"), now: epoch)
        let start = try codex("SubagentStart")
        store.receive(id: id, hook: "codex-specialist", data: start, now: epoch)
        let folder = try #require(
            try support.directory("Activity-v1", create: false)?.child(id.uuidString, create: false))
        let announced = try #require(try folder.read("specialists.json", limit: SpecialistActivity.fileLimit))
        let prior = try JSONDecoder().decode(SpecialistActivity.self, from: announced)
        #expect(prior.rows.first?.history == nil && prior.rows.first?.pendingActions == nil)
        #expect(try WorkflowText.encode(prior) == announced)
        try folder.remove("specialists.json", matching: announced)
        let outside = path.appendingPathComponent("outside")
        try announced.write(to: outside)
        let link = URL(fileURLWithPath: folder.path).appendingPathComponent("specialists.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        store.receive(
            id: id, hook: "codex-specialist", data: try codex("SubagentStop"),
            now: epoch.addingTimeInterval(1))
        #expect(try store.read(id: id, program: .codex).last?.kind == .start)
        #expect(try store.snapshot(id: id, program: .codex).specialists == nil)
        store.retire(id: id, program: .codex)
        #expect(try Data(contentsOf: outside) == announced)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == outside.path)
    }

    @Test func anonymousCopilotStartsAndToolArgumentsStaySeparate() throws {
        let session = String(repeating: "a", count: 64)
        var state = SpecialistActivity(id: UUID(), program: .copilot, session: session)
        for (offset, role) in ["tester", "designer", "tester"].enumerated() {
            let event = SpecialistEvent(
                program: .copilot, session: session, key: nil, kind: .start,
                date: epoch.addingTimeInterval(Double(offset)), role: role, tool: nil, sample: nil)
            state.receive(event)
            state.receive(event)
        }
        let reading = state.reading(since: epoch, now: epoch.addingTimeInterval(4))
        #expect(reading.starts.map(\.role) == ["tester", "designer", "tester"])
        #expect(reading.rows.isEmpty)
        #expect(!state.reading(since: epoch, now: epoch.addingTimeInterval(15)).hasEvidence)

        let data = try JSONSerialization.data(
            withJSONObject: [
                "cwd": "/private", "sessionId": "session", "agentId": "worker", "agentType": "reviewer",
                "timestamp": Int64(epoch.timeIntervalSince1970 * 1000), "toolName": "view",
                "toolArgs": #"{"path":"/private/Sample.swift","extra":"sensitive"}"#,
                "toolResult": ["resultType": "success", "textResultForLlm": "private contents"],
            ] as [String: Any])
        guard case .specialist(let event) = SpecialistEvent.classify(data, command: "postToolUse", now: epoch)
        else { throw AgentEvent.Invalid.payload }
        #expect(event.action?.title == "Read Sample.swift")
        let saved = String(decoding: try WorkflowText.encode(event.action), as: UTF8.self)
        #expect(!saved.contains("sensitive") && !saved.contains("private"))
    }

    @Test @MainActor func deskFramesAnimateOnlyWhenWorkingAndDistinguishSpecialists() throws {
        func pixels(_ number: Int, _ pose: SpecialistAvatar.Pose, _ tick: Int) throws -> Data {
            let sprite = SpecialistAvatar(number: number, pose: pose).frame(tick).frame(width: 80, height: 64)
            let renderer = ImageRenderer(content: sprite)
            let pixels = try #require(renderer.cgImage?.dataProvider?.data)
            return pixels as Data
        }
        for pose in [SpecialistAvatar.Pose.typing, .thinking] {
            let initial = try pixels(1, pose, 0)
            #expect(try pixels(1, pose, 5) != initial)
        }
        for pose in [SpecialistAvatar.Pose.waiting, .quiet, .recent, .done] {
            let initial = try pixels(2, pose, 0)
            #expect(try pixels(2, pose, 17) == initial)
        }
        let variants = try (1...6).map { try pixels($0, .typing, 0) }
        #expect(Set(variants).count == 6)
    }
}
