import Foundation
import Testing

@testable import AgentWorkspace

struct SpecialistHistoryTests {
    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)
    private let program = Program.codex

    private func event(_ hook: String, child: String, at date: Date, more: [String: Any] = [:]) throws -> SpecialistEvent {
        let fields: [String: Any] = [
            "cwd": "/private-hook-path", "session_id": "root", "turn_id": "turn",
            "agent_id": child, "agent_type": "tester", "hook_event_name": hook,
            "stop_hook_active": false, "agent_transcript_path": "/private-transcript",
        ]
        let data = try JSONSerialization.data(withJSONObject: fields.merging(more) { _, other in other })
        guard case .specialist(let event) = SpecialistEvent.classify(data, command: "codex-specialist", now: date) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return event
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
        let signal = try event("PostToolUse", child: "raw-worker", at: epoch, more: [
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
        let forged = try JSONDecoder().decode(SpecialistActivity.self, from: JSONSerialization.data(withJSONObject: json))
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
