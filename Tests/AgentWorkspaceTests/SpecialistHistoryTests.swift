import Foundation
import SwiftUI
import Testing

@testable import AgentWorkspace

struct SpecialistHistoryTests {
    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)
    private let program = Program.codex

    private func event(_ hook: String, child: String, at date: Date, more: [String: Any] = [:]) throws
        -> SpecialistEvent
    {
        let fields: [String: Any] = [
            "cwd": "/private-hook-path", "session_id": "root", "turn_id": "turn",
            "agent_id": child, "agent_type": "tester", "hook_event_name": hook,
            "stop_hook_active": false, "agent_transcript_path": "/private-transcript",
        ]
        let data = try JSONSerialization.data(withJSONObject: fields.merging(more) { _, other in other })
        guard case .specialist(let event) = SpecialistEvent.classify(data, command: "codex-specialist", now: date)
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return event
    }

    @MainActor private func cardCoverage(
        _ history: SpecialistTabHistory, _ observation: SpecialistObservation, width: CGFloat, height: CGFloat
    ) throws -> Int {
        let view = SpecialistActivityView(history: history, activity: observation, paneWidth: width)
            .padding(6)
            .frame(width: width, height: height)
            .environment(\.scenePhase, .inactive)
        let pixels = NSBitmapImageRep(cgImage: try #require(ImageRenderer(content: view).cgImage))
        return (0..<pixels.pixelsHigh).count { y in
            (pixels.colorAt(x: pixels.pixelsWide - 18, y: y)?.alphaComponent ?? 0) > 0.9
        }
    }

    @Test func rankingKeepsLiveWorkersAndProtectsTheirSlots() throws {
        let start = try event("SubagentStart", child: "future-lead", at: epoch)
        let later = epoch.addingTimeInterval(1)
        let next = try event("SubagentStart", child: "newest-live", at: later)
        var state = SpecialistActivity(id: UUID(), program: program, session: start.session)
        var observation = SpecialistObservation(since: epoch)
        var history = SpecialistTabHistory()
        let acceptedStart = state.receive(start)
        #expect(acceptedStart)
        let acceptedNext = state.receive(next)
        #expect(acceptedNext)
        observation.update(state, sinceSession: epoch, now: later)
        history.observe(observation, at: later)
        #expect(history.ordered(at: later).first?.row.id == next.key)

        for count in 2...30 {
            let date = epoch.addingTimeInterval(Double(count))
            let stop = try event("SubagentStop", child: "done-\(count)", at: date)
            let acceptedStop = state.receive(stop)
            #expect(acceptedStop)
            observation.update(state, sinceSession: epoch, now: date)
            history.observe(observation, at: date)
        }
        let now = epoch.addingTimeInterval(30)
        #expect(history.limited)
        #expect(history.ordered(at: now).count == 24)
        #expect(history.ordered(at: now).prefix(2).map(\.row.id) == [next.key, start.key].compactMap { $0 })
        let expired = epoch.addingTimeInterval(SpecialistActivity.activityLife + 2)
        #expect(history.ordered(at: expired).first?.status(at: expired) == .stopped)
        #expect(history.workers.first { $0.row.id == next.key }?.status(at: expired) == .lastReported)
    }

    @Test @MainActor func liveSummaryFollowsPermissionAndWaitPriorityThenReportsTheToolReturn() throws {
        let start = try event("SubagentStart", child: "worker", at: epoch)
        var state = SpecialistActivity(id: UUID(), program: program, session: start.session)
        var observation = SpecialistObservation(since: epoch)
        var history = SpecialistTabHistory()
        let acceptedStart = state.receive(start)
        #expect(acceptedStart)

        func report(_ hook: String, tool: String, call: String, offset: Double) throws -> SpecialistWorker {
            let date = epoch.addingTimeInterval(offset)
            let signal = try event(
                hook, child: "worker", at: date,
                more: [
                    "tool_name": tool, "tool_use_id": call,
                    "tool_input": ["command": "make test", "path": "/work/Docs.md"],
                ])
            let accepted = state.receive(signal)
            #expect(accepted)
            observation.update(state, sinceSession: epoch, now: date)
            history.observe(observation, at: date)
            return try #require(history.ordered(at: date).first)
        }

        let result = try report("PostToolUse", tool: "read", call: "read", offset: 1)
        let afterResult = SpecialistActivityView.liveSummary(for: result, at: result.row.observed)
        #expect(afterResult.current == nil)
        #expect(afterResult.last == "Read request · Docs.md")

        let running = try report("PreToolUse", tool: "exec_command", call: "test", offset: 2)
        let whileRunning = SpecialistActivityView.liveSummary(for: running, at: running.row.observed)
        #expect(whileRunning.current == "Running tests")
        #expect(whileRunning.last == afterResult.last)

        let waiting = try report("PreToolUse", tool: "wait_agent", call: "wait", offset: 3)
        let whileWaiting = SpecialistActivityView.liveSummary(for: waiting, at: waiting.row.observed)
        #expect(whileWaiting.current == "Waiting for specialists")
        #expect(whileWaiting.last == afterResult.last)

        let stillWaiting = try report("PreToolUse", tool: "ls", call: "list", offset: 4)
        #expect(
            SpecialistActivityView.liveSummary(for: stillWaiting, at: stillWaiting.row.observed).current
                == whileWaiting.current)

        _ = try report("PermissionRequest", tool: "exec_command", call: "permission", offset: 5)
        let permission = try report("PostToolUse", tool: "ls", call: "list", offset: 6)
        let whileRequesting = SpecialistActivityView.liveSummary(for: permission, at: permission.row.observed)
        #expect(whileRequesting.current == "Checking permissions")
        #expect(whileRequesting.last == "Listed files")
        let expired = permission.row.observed.addingTimeInterval(SpecialistActivity.activityLife)
        #expect(SpecialistActivityView.liveSummary(for: permission, at: expired).current == nil)
        #expect(SpecialistActivityView.liveSummary(for: permission, at: expired).last == nil)
    }

    @Test @MainActor func activityCardUsesTheAvailableTerminalArea() throws {
        _ = NSApplication.shared
        let now = Date.now
        let date = now.addingTimeInterval(-1)
        let start = try event("SubagentStart", child: "worker", at: date)
        var state = SpecialistActivity(id: UUID(), program: program, session: start.session)
        var observation = SpecialistObservation(since: date)
        var history = SpecialistTabHistory()
        let acceptedStart = state.receive(start)
        #expect(acceptedStart)
        observation.update(state, sinceSession: date, now: now)
        history.observe(observation, at: now)

        func coverage(width: CGFloat, height: CGFloat) throws -> Int {
            try cardCoverage(history, observation, width: width, height: height)
        }

        #expect(try coverage(width: 360, height: 230) == 92)
        #expect(try coverage(width: 268, height: 122) == 28)
        #expect(try coverage(width: 310, height: 190) == 28)
        #expect(try coverage(width: 310, height: 230) == 28)
        #expect(try coverage(width: 360, height: 190) == 28)
        #expect(try coverage(width: 320, height: 140) == 28)
        #expect(try coverage(width: 200, height: 230) == 28)

        let permission = try event(
            "PermissionRequest", child: "worker", at: now,
            more: [
                "tool_name": "exec_command", "tool_use_id": "permission",
            ])
        let acceptedPermission = state.receive(permission)
        #expect(acceptedPermission)
        observation.update(state, sinceSession: date, now: now)
        history.observe(observation, at: now)
        #expect(history.ordered(at: now).first?.status(at: now) == .waiting)
        #expect(try coverage(width: 360, height: 230) == 92)
        #expect(try coverage(width: 310, height: 190) == 28)

        let stop = try event("SubagentStop", child: "worker", at: now)
        let acceptedStop = state.receive(stop)
        #expect(acceptedStop)
        observation.update(state, sinceSession: date, now: now)
        history.observe(observation, at: now)
        #expect(try coverage(width: 360, height: 230) == 28)
    }

    @Test @MainActor func activityCardsStackLiveWorkersAndKeepHistoryCompact() throws {
        _ = NSApplication.shared
        let now = Date.now
        let date = now.addingTimeInterval(-1)
        let start = try event("SubagentStart", child: "one", at: date)
        var state = SpecialistActivity(id: UUID(), program: program, session: start.session)
        var observation = SpecialistObservation(since: date)
        var history = SpecialistTabHistory()
        let acceptedStart = state.receive(start)
        #expect(acceptedStart)
        #expect(state.receive(try event("SubagentStart", child: "two", at: date)))
        #expect(state.receive(try event("SubagentStart", child: "three", at: date)))
        #expect(state.receive(try event("SubagentStop", child: "finished", at: now)))
        observation.update(state, sinceSession: date, now: now)
        history.observe(observation, at: now)
        #expect(history.ordered(at: now).map { $0.status(at: now) } == [.active, .active, .active, .stopped])

        #expect(try cardCoverage(history, observation, width: 650, height: 420) == 3 * 92)
        #expect(try cardCoverage(history, observation, width: 268, height: 122) == 3 * 28)

        #expect(state.receive(try event("SubagentStop", child: "two", at: now)))
        #expect(
            state.receive(
                try event(
                    "PermissionRequest", child: "three", at: now,
                    more: [
                        "tool_name": "exec_command", "tool_use_id": "permission",
                    ])))
        observation.update(state, sinceSession: date, now: now)
        history.observe(observation, at: now)
        #expect(history.ordered(at: now).map { $0.status(at: now) } == [.waiting, .active, .stopped, .stopped])
        #expect(try cardCoverage(history, observation, width: 650, height: 420) == 2 * 92)
    }

    @Test func lookupDateSurvivesFilteringAndReplayStaysQuiet() throws {
        let start = try event("SubagentStart", child: "worker", at: epoch)
        var state = SpecialistActivity(id: UUID(), program: program, session: start.session)
        var observation = SpecialistObservation(since: epoch)
        var history = SpecialistTabHistory()
        let acceptedStart = state.receive(start)
        #expect(acceptedStart)
        observation.update(state, sinceSession: epoch, now: epoch)
        history.observe(observation, at: epoch)
        #expect(history.workers.first?.status(at: epoch) == .active)

        history.observe(nil, at: epoch)
        history.observe(observation, at: epoch)
        #expect(history.workers.first?.status(at: epoch) == .lastReported)

        let gap = epoch.addingTimeInterval(3)
        observation.lose(at: gap)
        observation.update(state, sinceSession: epoch, now: gap)
        history.observe(observation, at: gap)
        #expect(history.workers.first?.status(at: gap) == .lastReported)

        let stop = gap.addingTimeInterval(1)
        #expect(state.receive(try event("SubagentStop", child: "worker", at: stop)))
        observation.update(state, sinceSession: epoch, now: stop)
        history.observe(observation, at: stop)
        #expect(history.workers.first?.row.started == nil)
        #expect(history.workers.first?.lookupDate == epoch)
        #expect(history.workers.first?.status(at: stop) == .stopped)
    }

    @Test func lookupIsHashedBoundToTheRowAndCompatibleWithLegacySnapshots() throws {
        let signal = try event(
            "PostToolUse", child: "raw-worker", at: epoch,
            more: [
                "tool_name": "Read", "tool_use_id": "raw-call", "last_assistant_message": "private reply",
            ])
        var state = SpecialistActivity(id: UUID(), program: program, session: signal.session)
        let acceptedSignal = state.receive(signal)
        #expect(acceptedSignal)
        let lookup = try #require(state.rows.first?.lookup)
        #expect(lookup.child == SpecialistEvent.digest("raw-worker"))
        #expect(lookup.turn == SpecialistEvent.digest("turn"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        let text = String(decoding: data, as: UTF8.self)
        for privateValue in ["raw-worker", "raw-call", "private reply", "private-transcript", "private-hook-path"] {
            #expect(!text.contains(privateValue))
        }
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var rows = try #require(json["rows"] as? [[String: Any]])
        rows[0]["lookup"] = ["child": lookup.child, "turn": SpecialistEvent.digest("wrong")]
        json["rows"] = rows
        let forged = try JSONDecoder().decode(
            SpecialistActivity.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(!forged.valid(since: epoch))
        rows[0]["lookup"] = ["child": lookup.child]
        json["rows"] = rows
        let incomplete = try JSONSerialization.data(withJSONObject: json)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(SpecialistActivity.self, from: incomplete) }
        rows[0]["lookup"] = nil
        json["rows"] = rows
        let legacy = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        let decoded = try JSONDecoder().decode(SpecialistActivity.self, from: legacy)
        #expect(decoded.valid(since: epoch))
        #expect(try encoder.encode(decoded) == legacy)
    }
}
