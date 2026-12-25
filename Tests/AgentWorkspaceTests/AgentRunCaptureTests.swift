import Foundation
import Testing

@testable import AgentWorkspace

struct AgentRunCaptureTests {
    private static let id = AgentRunRequest.ID(run: UUID(), stage: "review", attempt: UUID())
    // Assembled here so secret scanners don't flag the source.
    private static let token = "gh" + "p_" + String(repeating: "a1B2", count: 9)

    private static func lines(_ writes: [Data]) -> [AgentRunLines.Line] {
        var splitter = AgentRunLines()
        var lines: [AgentRunLines.Line] = []
        for write in writes { write.withUnsafeBytes { splitter.append($0) { lines.append($0) } } }
        splitter.finish { lines.append($0) }
        return lines
    }

    private static func tail(_ writes: [Data]) -> AgentRunErrorTail {
        var tail = AgentRunErrorTail()
        for write in writes { write.withUnsafeBytes { tail.append($0) } }
        return tail
    }

    private static func mode(_ path: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return try #require(attributes[.posixPermissions] as? Int)
    }

    @Test func secretsSplitAcrossWritesAreRedacted() throws {
        let output = Data("{\"text\":\"before \(Self.token) after\"}\n".utf8)
        var recorder = AgentRunRecorder(id: Self.id, redactor: AgentRunRedactor())
        for cut in 0...output.count {
            let lines = Self.lines([output.prefix(cut), output.dropFirst(cut)])
            guard case .complete(let line) = try #require(lines.first), lines.count == 1 else {
                Issue.record("Expected one line")
                return
            }
            let text = try #require(try JSONDecoder().decode([String: String].self, from: line)["text"])
            let event = recorder.record(.notice(message: text), from: .providerStream)
            #expect(event.kind == .notice(message: "before [redacted] after"))

            let errors = Self.tail([output.prefix(cut), output.dropFirst(cut)])
            #expect(errors.text(redactor: AgentRunRedactor()).text == "{\"text\":\"before [redacted] after\"}\n")
        }
        #expect(!String(decoding: recorder.log, as: UTF8.self).contains("a1B2"))
    }

    @Test func secretsAreRedactedBeforeTextIsTruncated() throws {
        let limit = AgentRunRedactor.textLimit
        for offset in [1, 6, 20, 39] {
            let text = String(repeating: "x", count: limit - offset - 1) + " " + Self.token + " tail"
            let excerpt = AgentRunRedactor().excerpt(text)
            #expect(excerpt.utf8.count <= limit)
            #expect(!excerpt.contains("gh" + "p_"))
        }
        let accented = AgentRunRedactor().excerpt(String(repeating: "\u{E9}", count: limit))
        #expect(accented.utf8.count <= limit)
        #expect(accented.dropLast().allSatisfy { $0 == "\u{E9}" })
    }

    @Test func stderrKeepsItsEndWithoutAPartialFirstLine() {
        let limit = AgentRunErrorTail.limit
        let end = "\nlast line\n"
        // The cut falls inside the token, so its remainder no longer looks like one.
        let filler = String(repeating: "y", count: limit - 10 - end.utf8.count)
        let secret = Self.tail([Data("start \(Self.token)".utf8), Data((filler + end).utf8)])
        let kept = secret.text(redactor: AgentRunRedactor())
        #expect(kept.text == "last line\n")
        #expect(kept.droppedBytes == 6 + Self.token.utf8.count + filler.utf8.count + 1)

        let long = Self.tail(Array(repeating: Data((String(repeating: "z", count: 1023) + "\n").utf8), count: 2000))
        let bounded = long.text(redactor: AgentRunRedactor())
        #expect(bounded.text.utf8.count == limit - 1024)
        #expect(bounded.text.utf8.count + bounded.droppedBytes == 2000 * 1024)

        let unbroken = Self.tail([Data(repeating: 97, count: limit + 1)])
        #expect(unbroken.text(redactor: AgentRunRedactor()).text.isEmpty)
        let whole = Self.tail([Data(repeating: 97, count: limit)])
        #expect(whole.text(redactor: AgentRunRedactor()).droppedBytes == 0)
    }

    @Test func oversizedLineIsSkippedAndLaterLinesContinue() {
        let limit = AgentRunLines.limit
        let exact = Data(repeating: 97, count: limit)
        let chunks = Array(repeating: Data(repeating: 98, count: 8192), count: limit / 8192 + 1)
        let lines = Self.lines(
            [Data("first\n".utf8), exact, Data("\n".utf8)] + chunks + [Data("end\nnext\n\nlast".utf8)])
        #expect(
            lines == [
                .complete(Data("first".utf8)), .complete(exact), .oversized(bytes: limit + 8192 + 3),
                .complete(Data("next".utf8)), .complete(Data()), .complete(Data("last".utf8)),
            ])
        #expect(Self.lines([Data(repeating: 97, count: limit + 1)]) == [.oversized(bytes: limit + 1)])
    }

    @Test func eventLogStaysBoundedAndCountsDroppedEvents() throws {
        var recorder = AgentRunRecorder(id: Self.id, redactor: AgentRunRedactor())
        let text = String(repeating: "m", count: 10_000)
        for _ in 0..<400 {
            _ = recorder.record(
                .activity(activity: .init(item: "1", kind: .message, phase: .completed, text: text)),
                from: .providerStream)
        }
        let last = recorder.record(.turnEnded(problem: nil), from: .providerStream)
        #expect(last.sequence == 401)
        #expect(recorder.log.count <= AgentRunRecorder.limit)
        let lines = recorder.log.split(separator: 10)
        #expect(recorder.dropped > 0)
        #expect(lines.count + recorder.dropped == 401)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = try lines.map { try decoder.decode(AgentRunEvent.self, from: $0) }
        #expect(events.first?.id == Self.id)
        #expect(events.first?.sequence == 1)
        guard case .activity(let activity) = events.first?.kind else {
            Issue.record("Expected an activity")
            return
        }
        #expect(activity.text?.utf8.count == AgentRunRedactor.textLimit)
    }

    @Test func recognizedSecretsAreRemovedAndOrdinaryTextIsKept() {
        let key = "-----BEGIN RSA PRIVATE KEY-----\nMIIabc\n-----END RSA PRIVATE KEY-----"
        let jwt = "eyJ" + "hbGciOiJI.eyJzdWIi.c2lnbmF0dXJl"
        let redactor = AgentRunRedactor(environment: [
            "HTTPS_PROXY": "http://user:p%40ss-word@proxy.example:8080", "HOME": "/Users/someone",
        ])
        let cases = [
            ("key sk-" + "proj-abcdefghijklmnop1234.", "key [redacted]."),
            ("AKIA" + "ABCDEFGHIJKLMNOP", "[redacted]"),
            ("curl -H 'Authorization: Bearer abc123' url", "curl -H 'Authorization: Bearer [redacted]' url"),
            ("Proxy-Authorization: Basic dXNlcg==", "Proxy-Authorization: Basic [redacted]"),
            ("{\"authorization\":\"opaque\"}", "{\"authorization\":\"[redacted]\"}"),
            ("bearer abcdefghijklmnop0123", "bearer [redacted]"),
            ("token=\(jwt);", "token=[redacted];"),
            ("a \(key) b \(key) c", "a [redacted] b [redacted] c"),
            ("a -----BEGIN PRIVATE KEY-----\nMIIabc", "a [redacted]"),
            ("MIIabc\n-----END PRIVATE KEY----- b", "[redacted] b"),
            ("https://name:secret@example.com/x", "https://[redacted]@example.com/x"),
            ("password p@ss-word or p%40ss-word", "password [redacted] or [redacted]"),
            (Data("user:p@ss-word".utf8).base64EncodedString(), "[redacted]"),
        ]
        for (text, expected) in cases { #expect(redactor.redact(text) == expected) }

        let ordinary = "The task-abcdefghijklmnopqrstuvwxyz uses bearer tokens. See /Users/someone and a@b.example."
        #expect(redactor.redact(ordinary) == ordinary)
        // A single long field must not stall or defeat the matcher.
        let long = String(repeating: "a", count: AgentRunLines.limit)
        let redacted = redactor.redact("sk-" + long + " https://" + long)
        #expect(redacted.utf8.elementsEqual(("[redacted] https://" + long).utf8), "\(redacted.prefix(40))")
        let repeated = String(repeating: "-eyJ", count: AgentRunLines.limit / 4)
        #expect(redactor.redact(repeated).utf8.elementsEqual(repeated.utf8))
    }

    @Test func attemptFilesArePrivateAndNeverReused() throws {
        let root = URL(fileURLWithPath: "/private/tmp/aw-run-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WorkspaceStore(location: root.appendingPathComponent("Agent Workspace"))
        let output = AgentRunOutput(store: store, attempt: Self.id.attempt)
        let files = try output.create()
        let path = try output.path
        #expect(files.directory.path == path)
        #expect(path.hasSuffix("/Agent Workspace/AgentRuns/\(Self.id.attempt.uuidString)"))

        for file in AgentRunOutput.File.allCases { try files.save(Data("x".utf8), as: file) }
        for file in AgentRunOutput.File.allCases { #expect(try Self.mode(files.path(file)) == 0o600) }
        for folder in [path, (path as NSString).deletingLastPathComponent] {
            #expect(try Self.mode(folder) == 0o700)
        }
        #expect(throws: WorkflowError("payload already exists.")) { try files.save(Data(), as: .payload) }
        #expect(throws: WorkflowError("This agent run attempt already exists.")) { try output.create() }
        #expect(try Data(contentsOf: URL(fileURLWithPath: files.path(.request))) == Data("x".utf8))
    }

    @Test func savedRequestUsesTheRoleSettingsAndLeavesOutThePrompt() throws {
        let git = try GitFixture()
        let repository = try LocalRepository(path: git.repository.path)
        let checkout = LibraryCheckout(
            try #require(ReviewContext(task: WorkspaceTask(repository: repository), repository: repository).checkout))
        try FileManager.default.createDirectory(at: git.support, withIntermediateDirectories: false)
        let store = WorkspaceStore(location: git.support.appendingPathComponent("Agent Workspace"))
        func request(_ settings: String) throws -> AgentRunRequest {
            let role = "name = 'a'\ndescription = 'b'\ndeveloper_instructions = 'c'\n"
            return try AgentRunRequest(
                id: Self.id, checkout: checkout, role: AgentRole(toml: role + settings), prompt: "private prompt",
                access: .readOnly, timeout: 60, store: store)
        }
        #expect(throws: WorkflowError.self) { try request("model = 'm'") }
        #expect(throws: WorkflowError.self) { try request("model_reasoning_effort = 'high'") }

        let valid = try request("model = 'm'\nmodel_reasoning_effort = 'high'")
        #expect(valid.model == "m")
        #expect(valid.effort == "high")
        #expect(valid.provider == .codex)
        let files = try valid.output.create()
        try files.save(valid, as: .request)
        let saved = try Data(contentsOf: URL(fileURLWithPath: files.path(.request)))
        let fields = try #require(try JSONSerialization.jsonObject(with: saved) as? [String: Any])
        #expect(
            Set(fields.keys) == [
                "id", "checkout", "role", "supporting", "provider", "model", "effort", "access", "timeout",
            ])
        #expect(fields["access"] as? String == "read-only")
        #expect(!String(decoding: saved, as: UTF8.self).contains("private prompt"))
    }
}
