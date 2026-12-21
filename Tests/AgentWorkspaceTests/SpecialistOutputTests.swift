import Foundation
import Testing

@testable import AgentWorkspace

struct SpecialistOutputTests {
    private struct Fixture {
        let root: URL
        let reader: SpecialistOutputReader
        let date: Date
        let provider = "synthetic-root"
        let child = "01234567-1234-4234-8234-0123456789ab"
        let turn = "selected-turn"

        init() throws {
            root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent("specialist-test-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            reader = SpecialistOutputReader(homes: LibraryCatalog(home: root.path, environment: [:]))
            date = try #require(ISO8601DateFormatter().date(from: "2026-04-12T12:00:00Z"))
        }

        func worker(_ program: Program) -> SpecialistWorker {
            let childDigest = SpecialistEvent.digest(child)
            let turnDigest = SpecialistEvent.digest(turn)
            let key = program == .codex ? SpecialistEvent.digest(childDigest + turnDigest) : childDigest
            let lookup = program == .codex ? SpecialistCodexLookup(child: childDigest, turn: turnDigest) : nil
            return SpecialistWorker(
                id: .init(invocation: UUID(), session: SpecialistEvent.digest(provider), row: key),
                program: program, row: .init(id: key, number: 1, role: "tester", observed: date, lookup: lookup),
                lookupDate: date, current: true)
        }

        func file(_ program: Program, dayOffset: Int = 0, clock: String = "11-58-33") throws -> URL {
            let path: String
            if program == .codex {
                let calendar = Calendar(identifier: .gregorian)
                let day = try #require(calendar.date(byAdding: .day, value: dayOffset, to: date))
                let parts = calendar.dateComponents([.year, .month, .day], from: day)
                let year = try #require(parts.year)
                let month = try #require(parts.month)
                let number = try #require(parts.day)
                path = String(
                    format: ".codex/sessions/%04d/%02d/%02d/rollout-%04d-%02d-%02dT%@-%@.jsonl",
                    year, month, number, year, month, number, clock, child)
            } else {
                path = ".copilot/session-state/\(provider)/events.jsonl"
            }
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            return file
        }

        func meta(session: String? = nil, child: String? = nil) -> [String: Any] {
            [
                "type": "session_meta",
                "payload": [
                    "id": child ?? self.child, "session_id": session ?? provider,
                    "source": ["subagent": ["thread_spawn": ["parent_thread_id": provider, "depth": 1]]],
                    "instructions": "private instructions",
                ],
            ]
        }

        func event(_ kind: String, _ fields: [String: Any] = [:]) -> [String: Any] {
            ["type": "event_msg", "payload": fields.merging(["type": kind]) { _, kind in kind }]
        }

        func response(_ id: String, _ text: String, turn: String? = nil, phase: Any = "final_answer") -> [String: Any] {
            [
                "type": "response_item",
                "payload": [
                    "id": id, "type": "message", "role": "assistant", "phase": phase,
                    "content": [["type": "output_text", "text": text]],
                    "internal_chat_message_metadata_passthrough": ["turn_id": turn ?? self.turn],
                ],
            ]
        }

        func item(_ id: String, _ text: String, child: String? = nil, turn: String? = nil, phase: Any = "commentary")
            -> [String: Any]
        {
            event(
                "item_completed",
                [
                    "thread_id": child ?? self.child,
                    "turn_id": turn ?? self.turn,
                    "item": [
                        "id": id, "type": "AgentMessage", "phase": phase,
                        "content": [["type": "Text", "text": text], ["type": "Thinking", "text": "private thought"]],
                    ],
                ])
        }

        func write(_ lines: [[String: Any]], to file: URL, tail: String = "") throws {
            var data = Data()
            for line in lines {
                data.append(try JSONSerialization.data(withJSONObject: line))
                data.append(10)
            }
            data.append(contentsOf: tail.utf8)
            try data.write(to: file)
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func codexReadsOneTurnAndDeduplicatesMirroredAssistantText() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let file = try fixture.file(.codex, dayOffset: -1)
        try fixture.write(
            [
                fixture.meta(),
                fixture.event("task_started", ["turn_id": "earlier"]),
                fixture.event("agent_message", ["message": "earlier private reply"]),
                fixture.event("task_complete", ["turn_id": "earlier"]),
                fixture.event("task_started", ["turn_id": fixture.turn]),
                fixture.event("agent_message", ["message": "private legacy thinking", "phase": "thinking"]),
                fixture.item("comment", "Checking the change"),
                fixture.response("comment", "Checking the change", phase: "commentary"),
                fixture.event("agent_message", ["message": "Checking the change"]),
                fixture.item("sibling", "private sibling", child: "another-child"),
                fixture.item("different-turn", "private turn", turn: "another-turn"),
                fixture.response("other-turn", "private mirrored turn", turn: "another-turn"),
                fixture.item("partial", "  *verbatim*\n", phase: NSNull()),
                fixture.item("done", "Final answer", phase: "final_answer"),
                fixture.response("done", "Final answer"),
                fixture.event("task_complete", ["turn_id": fixture.turn, "last_agent_message": "Final answer"]),
                fixture.event("task_started", ["turn_id": "next"]),
                fixture.event("agent_message", ["message": "private subsequent reply"]),
            ], to: file)
        #expect(
            fixture.reader.read(fixture.worker(.codex))
                == SpecialistOutput(messages: ["Checking the change", "  *verbatim*\n", "Final answer"]))
    }

    @Test func codexSkipsInheritedParentRecordsBeforeTheForkedChildTurn() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let file = try fixture.file(.codex)
        let worker = fixture.worker(.codex)
        var metadata = fixture.meta()
        var payload = try #require(metadata["payload"] as? [String: Any])
        payload["forked_from_id"] = fixture.provider
        payload["parent_thread_id"] = fixture.provider
        payload["subagent_history_start_ordinal"] = 4
        metadata["payload"] = payload
        let parent: [String: Any] = [
            "type": "session_meta",
            "payload": [
                "id": fixture.provider, "session_id": fixture.provider, "source": "exec",
            ],
        ]
        let inherited = [
            parent, fixture.event("task_started", ["turn_id": fixture.turn]),
            fixture.response("inherited", "Private parent reply"),
        ]
        let local = [
            fixture.event("task_started", ["turn_id": fixture.turn]),
            fixture.item("child", "Child output"), fixture.response("child", "Child output", phase: "commentary"),
            fixture.event("task_complete", ["turn_id": fixture.turn]),
        ]
        try fixture.write([metadata] + inherited + local, to: file)
        #expect(fixture.reader.read(worker)?.messages == ["Child output"])
        try fixture.write([metadata, fixture.meta(session: "foreign")] + inherited.dropFirst() + local, to: file)
        #expect(fixture.reader.read(worker) == nil)
    }

    @Test func codexReadsFinalAfterLargeForkHistoryAndLargeLocalToolOutput() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let file = try fixture.file(.codex)
        var metadata = fixture.meta()
        var payload = try #require(metadata["payload"] as? [String: Any])
        payload["forked_from_id"] = fixture.provider
        payload["parent_thread_id"] = fixture.provider
        payload["subagent_history_start_ordinal"] = 10
        metadata["payload"] = payload
        let parent: [String: Any] = [
            "type": "session_meta",
            "payload": [
                "id": fixture.provider, "session_id": fixture.provider, "source": "exec",
            ],
        ]
        let tool: [String: Any] = [
            "type": "response_item",
            "payload": [
                "type": "function_call_output", "output": String(repeating: "x", count: 1200 * 1024),
            ],
        ]
        let local = [
            fixture.event("task_started", ["turn_id": fixture.turn]),
            tool, fixture.item("after-tools", "Final after large records", phase: "final_answer"),
            fixture.event("task_complete", ["turn_id": fixture.turn]),
        ]
        try fixture.write([metadata, parent] + Array(repeating: tool, count: 8) + local, to: file)
        #expect(
            fixture.reader.read(fixture.worker(.codex)) == SpecialistOutput(messages: ["Final after large records"]))
    }

    @Test func codexMarksOutputTruncatedWhenAnOversizedRecordCouldHideATurnBoundary() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let file = try fixture.file(.codex)
        let tool: [String: Any] = [
            "type": "response_item",
            "payload": [
                "type": "function_call_output", "output": String(repeating: "x", count: 8 * 1024 * 1024),
            ],
        ]
        try fixture.write(
            [
                fixture.meta(), fixture.event("task_started", ["turn_id": fixture.turn]),
                tool, fixture.item("final", "After an unvalidated record", phase: "final_answer"),
            ], to: file)
        #expect(fixture.reader.read(fixture.worker(.codex)) == SpecialistOutput(truncated: true))
    }

    @Test func codexKeepsPartialRecordPrivateUntilItsFinalNewline() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let file = try fixture.file(.codex)
        let worker = fixture.worker(.codex)
        let final = try JSONSerialization.data(withJSONObject: fixture.response("answer", "Fallback final"))
        try fixture.write(
            [
                fixture.meta(), fixture.event("turn_started", ["turn_id": fixture.turn]),
                fixture.event("agent_message", ["message": "Legacy progress"]),
            ], to: file, tail: String(decoding: final, as: UTF8.self))
        #expect(fixture.reader.read(worker)?.messages == ["Legacy progress"])
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([10]))
        #expect(fixture.reader.read(worker)?.messages == ["Legacy progress", "Fallback final"])
        try handle.write(contentsOf: Data("broken line\n".utf8))
        try handle.write(contentsOf: final + Data([10]))
        #expect(
            fixture.reader.read(worker)
                == SpecialistOutput(messages: ["Legacy progress", "Fallback final"], truncated: true))
    }

    @Test func codexRejectsForeignMetadataAmbiguousFilesAndLinks() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let worker = fixture.worker(.codex)
        let file = try fixture.file(.codex)
        let original = fixture.root.appendingPathComponent("original")
        let fm = FileManager.default
        try fixture.write([fixture.meta(session: "foreign")], to: file)
        #expect(fixture.reader.read(worker) == nil)
        try fixture.write([fixture.meta(child: "mismatch")], to: file)
        #expect(fixture.reader.read(worker) == nil)
        try fixture.write([fixture.meta()], to: file)
        let duplicate = try fixture.file(.codex, clock: "11-59-59")
        try fixture.write([fixture.meta()], to: duplicate)
        #expect(fixture.reader.read(worker) == nil)
        try fm.removeItem(at: duplicate)
        try fm.moveItem(at: file, to: original)
        try fm.linkItem(at: original, to: file)
        #expect(fixture.reader.read(worker) == nil)
        try fm.removeItem(at: file)
        try fm.createSymbolicLink(at: file, withDestinationURL: original)
        #expect(fixture.reader.read(worker) == nil)
        try fm.removeItem(at: file)
        let day = file.deletingLastPathComponent()
        let moved = fixture.root.appendingPathComponent("relocated")
        try fm.moveItem(at: day, to: moved)
        try fm.createSymbolicLink(at: day, withDestinationURL: moved)
        #expect(fixture.reader.read(worker) == nil)
    }

    @Test func copilotReturnsOnlyExactWorkerSpeechFromMixedStream() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let file = try fixture.file(.copilot)
        let header: [String: Any] = ["type": "session.start", "data": ["sessionId": fixture.provider]]
        try fixture.write(
            [
                header,
                ["type": "assistant.message", "data": ["content": "private parent reply", "agentId": fixture.child]],
                ["type": "assistant.message", "agentId": "another", "data": ["content": "private sibling"]],
                [
                    "type": "assistant.message", "agentId": fixture.child,
                    "data": ["content": "private thought", "phase": "thinking"],
                ],
                ["type": "assistant.reasoning", "agentId": fixture.child, "data": ["content": "private reasoning"]],
                ["type": "user.message", "agentId": fixture.child, "data": ["content": "private prompt"]],
                ["type": "tool.execution_complete", "agentId": fixture.child, "data": ["content": "private result"]],
                [
                    "type": "assistant.message", "agentId": fixture.child,
                    "data": ["phase": "response", "content": "Visible update", "reasoningText": "private reasoning"],
                ],
                [
                    "type": "assistant.message", "agentId": fixture.child,
                    "data": ["content": "Visible final"],
                ],
            ], to: file)
        let worker = fixture.worker(.copilot)
        #expect(fixture.reader.read(worker)?.messages == ["Visible update", "Visible final"])
        try fixture.write([["type": "session.start", "data": ["sessionId": "foreign"]]], to: file)
        #expect(fixture.reader.read(worker) == nil)
    }

    @Test func copilotReportsTheSelectedWorkerAfterHeavySiblingActivityAndCapsOneLongReply() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let file = try fixture.file(.copilot)
        let header: [String: Any] = ["type": "session.start", "data": ["sessionId": fixture.provider]]
        let siblingText = String(repeating: "s", count: 230)
        let siblings = (0..<10).map { index -> [String: Any] in
            ["type": "assistant.message", "agentId": "synthetic-sibling-\(index)", "data": ["content": siblingText]]
        }
        let final = String(repeating: "✓", count: 25_000)
        let reply: [String: Any] = ["type": "assistant.message", "agentId": fixture.child, "data": ["content": final]]
        let interleaved = (0..<34_000).map { siblings[$0 % siblings.count] }
        try fixture.write([header] + interleaved + [reply], to: file)
        let output = try #require(fixture.reader.read(fixture.worker(.copilot)))
        #expect(output.truncated)
        #expect(output.messages == [String(repeating: "✓", count: 21_845)])
    }

    @Test func refreshRechecksFileAndSelectionBeforeReusingParsedOutput() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let file = try fixture.file(.copilot)
        let worker = fixture.worker(.copilot)
        let header: [String: Any] = ["type": "session.start", "data": ["sessionId": fixture.provider]]
        let reply: [String: Any] = [
            "type": "assistant.message", "agentId": fixture.child, "data": ["content": "First"],
        ]
        try fixture.write([header, reply], to: file)
        let initial = try #require(fixture.reader.refresh(worker, previous: nil))
        #expect(fixture.reader.refresh(worker, previous: initial)?.output.messages == ["First"])

        let siblingID = SpecialistEvent.digest("sibling")
        let sibling = SpecialistWorker(
            id: .init(invocation: worker.id.invocation, session: worker.id.session, row: siblingID),
            program: .copilot, row: .init(id: siblingID, number: 2, role: "tester", observed: fixture.date),
            lookupDate: fixture.date, current: true)
        #expect(fixture.reader.refresh(sibling, previous: initial)?.output.messages == [])

        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        var final = reply
        final["data"] = ["content": "Final"]
        try handle.write(contentsOf: try JSONSerialization.data(withJSONObject: final) + Data([10]))
        let appended = try #require(fixture.reader.refresh(worker, previous: initial))
        #expect(appended.output.messages == ["First", "Final"])

        let copy = fixture.root.appendingPathComponent("linked")
        try FileManager.default.linkItem(at: file, to: copy)
        #expect(fixture.reader.refresh(worker, previous: appended) == nil)
    }

    @Test func copilotRejectsASecondSessionHeaderEvenBeforeALargeLogTail() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let file = try fixture.file(.copilot)
        let header: [String: Any] = ["type": "session.start", "data": ["sessionId": fixture.provider]]
        let otherSession: [String: Any] = ["type": "session.start", "data": ["sessionId": "foreign-session"]]
        let padding: [String: Any] = [
            "type": "user.message", "data": ["content": String(repeating: "x", count: 256 * 1024)],
        ]
        let reusedID: [String: Any] = [
            "type": "assistant.message", "agentId": fixture.child, "data": ["content": "Foreign worker reply"],
        ]
        try fixture.write([header, otherSession] + Array(repeating: padding, count: 35) + [reusedID], to: file)
        #expect(fixture.reader.read(fixture.worker(.copilot)) == nil)
    }

    @Test func copilotKeepsNewestMessagesAfterValidatingLargeSource() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let file = try fixture.file(.copilot)
        let header: [String: Any] = ["type": "session.start", "data": ["sessionId": fixture.provider]]
        let parent: [String: Any] = [
            "type": "user.message", "data": ["content": String(repeating: "x", count: 256 * 1024)],
        ]
        let child = (0...105).map { index -> [String: Any] in
            ["type": "assistant.message", "agentId": fixture.child, "data": ["content": "message \(index)"]]
        }
        try fixture.write([header] + Array(repeating: parent, count: 35) + child, to: file)
        let output = try #require(fixture.reader.read(fixture.worker(.copilot)))
        #expect(output.truncated)
        #expect(output.messages.count == 100)
        #expect(output.messages.first == "message 6")
        #expect(output.messages.last == "message 105")
    }
}
