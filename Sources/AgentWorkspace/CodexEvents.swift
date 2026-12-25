import Foundation

// One line of `codex exec --json`. Command output, tool arguments and reasoning text are never read.
enum CodexEvent: Equatable {
    case threadStarted(id: String)
    case turnStarted
    case turnCompleted
    case turnFailed(message: String)
    // Codex also reports retries this way, so an error alone doesn't end the turn.
    case error(message: String)
    case activity(AgentRunEvent.Activity)
    case notice(message: String)
    case gap(reason: String)
    case rerouted(message: String)
    case unrecognized(type: String)

    // Returns nil for a line that isn't a valid event.
    init?(_ line: Data) {
        guard let record = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
            let type = record["type"] as? String
        else { return nil }
        switch type {
        case "thread.started":
            guard let id = record["thread_id"] as? String else { return nil }
            self = .threadStarted(id: id)
        case "turn.started": self = .turnStarted
        case "turn.completed": self = .turnCompleted
        case "turn.failed":
            let error = record["error"] as? [String: Any]
            guard let message = error?["message"] as? String else { return nil }
            self = .turnFailed(message: message)
        case "error":
            guard let message = record["message"] as? String else { return nil }
            self = .error(message: message)
        case "item.started", "item.updated", "item.completed":
            guard let item = record["item"] as? [String: Any], let id = item["id"] as? String,
                let kind = item["type"] as? String,
                let phase = AgentRunEvent.Activity.Phase(rawValue: String(type.dropFirst("item.".count)))
            else { return nil }
            self.init(item, id: id, type: kind, phase: phase)
        default: self = .unrecognized(type: type)
        }
    }

    private init(_ item: [String: Any], id: String, type: String, phase: AgentRunEvent.Activity.Phase) {
        func text(_ key: String) -> String? { item[key] as? String }
        func list(_ key: String, _ line: ([String: Any]) -> String?) -> String? {
            (item[key] as? [[String: Any]])?.compactMap(line).joined(separator: "\n")
        }
        let kind: AgentRunEvent.Activity.Kind
        let detail: String?
        switch type {
        case "error":
            let message = text("message") ?? ""
            if message.hasPrefix("model rerouted:") {
                self = .rerouted(message: message)
            } else if message.hasPrefix("in-process app-server event stream lagged") {
                self = .gap(reason: message)
            } else {
                self = .notice(message: message)
            }
            return
        case "agent_message": (kind, detail) = (.message, text("text"))
        case "reasoning": (kind, detail) = (.reasoning, nil)
        case "command_execution": (kind, detail) = (.command, text("command"))
        case "file_change":
            kind = .fileChange
            detail = list("changes") { change in
                (change["path"] as? String).map { "\(change["kind"] as? String ?? "change") \($0)" }
            }
        case "mcp_tool_call":
            (kind, detail) = (.tool, [text("server"), text("tool")].compactMap { $0 }.joined(separator: "/"))
        case "tool_call", "collab_tool_call": (kind, detail) = (.tool, text("tool"))
        case "function_call_output": (kind, detail) = (.tool, text("name"))
        case "web_search": (kind, detail) = (.webSearch, text("query"))
        case "todo_list":
            kind = .plan
            detail = list("items") { step in
                (step["text"] as? String).map { (step["completed"] as? Bool == true ? "[x] " : "[ ] ") + $0 }
            }
        default:
            self = .unrecognized(type: "item.\(phase.rawValue)/\(type)")
            return
        }
        let status = [text("status"), (item["exit_code"] as? Int).map { "exit \($0)" }].compactMap { $0 }
        self = .activity(
            .init(
                item: id, kind: kind, phase: phase, text: detail,
                status: status.isEmpty ? nil : status.joined(separator: ", ")))
    }
}

// Codex silently accepts some settings it doesn't use. Its session record shows what each turn really ran with.
struct CodexSettings {
    enum Finding: Equatable {
        case pending
        case confirmed
        case mismatch(String)
        case unreadable
    }

    let directory: String
    let model: String
    let effort: String
    let access: AgentRunRequest.Access
    let writableRoots: [String]

    // Returns the first setting that differs.
    func mismatch(in context: TranscriptRecord) -> String? {
        let policy: NSDictionary =
            switch access {
            case .readOnly: ["type": "read-only"]
            case .workspaceWrite:
                [
                    "type": "workspace-write", "writable_roots": writableRoots, "network_access": false,
                    "exclude_tmpdir_env_var": true, "exclude_slash_tmp": true,
                ]
            }
        for (key, expected) in [
            ("cwd", directory), ("model", model), ("effort", effort), ("approval_policy", "never"),
        ] where (context[key] as? String)?.utf8.elementsEqual(expected.utf8) != true { return key }
        return policy.isEqual(context["sandbox_policy"]) ? nil : "sandbox_policy"
    }
}

struct CodexSessionReader {
    let codexHome: String
    let session: String
    let started: Date
    let settings: CodexSettings
    private var file: (folder: String, name: String)?
    private var revision: TranscriptRevision?

    init(codexHome: String, session: String, started: Date, settings: CodexSettings) {
        self.codexHome = codexHome
        self.session = session
        self.started = started
        self.settings = settings
    }

    // Checks every turn recorded so far. An unchanged file stays pending because it was already read.
    mutating func check(final: Bool) -> CodexSettings.Finding {
        let deadline = ContinuousClock.now + (final ? .seconds(5) : .milliseconds(500))
        if file == nil { file = locate(until: deadline) }
        guard let file else { return .pending }
        var identified = false
        var turns = 0
        var mismatch: String?
        let end = SpecialistOutputReader.scan(
            folder: file.folder, file: file.name, previous: final ? nil : revision, deadline: deadline
        ) { record in
            let payload = record["payload"] as? TranscriptRecord
            if !identified {
                guard record["type"] as? String == "session_meta", payload?["id"] as? String == session else {
                    return false
                }
                identified = true
            } else if record["type"] as? String == "turn_context" {
                turns += 1
                mismatch = settings.mismatch(in: payload ?? [:])
            }
            return mismatch == nil
        }
        if let mismatch { return .mismatch(mismatch) }
        guard case .finished(let current, let truncated) = end else { return .pending }
        revision = current
        guard identified, !truncated else { return .unreadable }
        return turns > 0 ? .confirmed : .pending
    }

    // Codex files sessions by local day, which can change around launch.
    private func locate(until deadline: ContinuousClock.Instant) -> (folder: String, name: String)? {
        let calendar = Calendar(identifier: .gregorian)
        var budget = 4096
        var found: [(folder: String, name: String)] = []
        for offset in [0, -1, 1] {
            guard let date = calendar.date(byAdding: .day, value: offset, to: started) else { return nil }
            let day = calendar.dateComponents([.year, .month, .day], from: date)
            let folder = String(
                format: "%@/sessions/%04d/%02d/%02d", codexHome, day.year ?? 0, day.month ?? 0, day.day ?? 0)
            guard let names = SpecialistOutputReader.names(in: folder, budget: &budget, deadline: deadline) else {
                return nil
            }
            found += names.filter { $0.hasPrefix("rollout-") && $0.hasSuffix("-\(session).jsonl") }
                .map { (folder, $0) }
        }
        return found.count == 1 ? found[0] : nil
    }
}
