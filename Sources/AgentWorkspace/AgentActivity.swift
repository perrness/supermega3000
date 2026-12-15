import Foundation

// The provider's stdin object never leaves the helper. Only these discriminators and opaque identities do.
struct AgentEvent: Codable, Equatable, Sendable {
    enum Kind: String, Codable {
        case start, working, permissionCheck, requestEnded, requestFailed, requestCancelled, interrupted, stop
        case submitted, permissionPrompt, question, error, end
    }

    struct Request: Codable, Equatable, Sendable {
        let id: String
        let attempt: Int64
    }

    let kind: Kind
    let session: String
    let turn: String?
    let request: Request?
    let milliseconds: Int64?

    enum Invalid: Error { case payload }
    static let limit = 64 * 1024

    private static func identity(_ value: Any?) throws -> String {
        guard let text = value as? String, text.wholeMatch(of: /[A-Za-z0-9._:-]{1,128}/) != nil else {
            throw Invalid.payload
        }
        return WorkflowText.hash(Data(text.utf8))
    }

    private static func number(_ value: Any?) throws -> Int64 {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
            let integer = Int64(n.stringValue), integer > 0
        else { throw Invalid.payload }
        return integer
    }

    private static func boolean(_ value: Any?) -> Bool {
        guard let value = value as? NSNumber else { return false }
        return CFGetTypeID(value) == CFBooleanGetTypeID()
    }

    static func decode(_ data: Data, hook: String) throws -> Self? {
        guard data.count <= limit, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            object["cwd"] is String
        else { throw Invalid.payload }
        for key in ["agent_id", "agent_type", "parent_agent_id", "agentId", "agentType", "parentAgentId"] {
            if object[key] != nil { return nil }
        }
        let kind: Kind
        if hook == "codex" {
            guard object["sessionId"] == nil, object["turnId"] == nil else { throw Invalid.payload }
            let session = try identity(object["session_id"])
            var request: Request?
            switch object["hook_event_name"] as? String {
            case "SessionStart":
                guard let source = object["source"] as? String,
                    ["startup", "resume", "compact", "clear", "fork"].contains(source), object["turn_id"] == nil
                else { throw Invalid.payload }
                return Self(kind: .start, session: session, turn: nil, request: nil, milliseconds: nil)
            case "PreModelRequest", "PostModelRequest":
                guard let sampling = object["kind"] as? String else { throw Invalid.payload }
                if ["foreground_compaction", "background_compaction"].contains(sampling) { return nil }
                guard sampling == "sampling", try identity(object["thread_id"]) == session else {
                    throw Invalid.payload
                }
                request = try Request(id: identity(object["request_id"]), attempt: number(object["attempt_number"]))
                if object["hook_event_name"] as? String == "PreModelRequest" {
                    kind = .working
                } else {
                    switch object["status"] as? String {
                    case "completed": kind = .requestEnded
                    case "failed": kind = .requestFailed
                    case "cancelled": kind = .requestCancelled
                    default: throw Invalid.payload
                    }
                }
            case "PermissionRequest":
                guard object["tool_name"] is String, object["tool_input"] != nil else { throw Invalid.payload }
                kind = .permissionCheck
            case "Stop":
                guard boolean(object["stop_hook_active"]) else { throw Invalid.payload }
                kind = .stop
            case "Interrupt": kind = .interrupted
            default: throw Invalid.payload
            }
            return try Self(
                kind: kind, session: session, turn: identity(object["turn_id"]), request: request, milliseconds: nil)
        }

        // Copilot's camelCase command hooks use the configured command, not a common event-name field.
        guard object["session_id"] == nil, object["turn_id"] == nil, object["turnId"] == nil,
            hook == "notification" || object["hook_event_name"] == nil
        else { throw Invalid.payload }
        switch hook {
        case "sessionStart":
            guard let source = object["source"] as? String, ["startup", "new", "resume"].contains(source)
            else { throw Invalid.payload }
            kind = .start
        case "userPromptSubmitted":
            guard object["prompt"] is String else { throw Invalid.payload }
            kind = .submitted
        case "notification":
            guard object["hook_event_name"] as? String == "Notification", object["message"] is String else {
                throw Invalid.payload
            }
            switch object["notification_type"] as? String {
            case "permission_prompt": kind = .permissionPrompt
            case "elicitation_dialog": kind = .question
            default: return nil
            }
        case "agentStop":
            guard object["stopReason"] as? String == "end_turn", boolean(object["stop_hook_active"])
            else { throw Invalid.payload }
            kind = .stop
        case "errorOccurred":
            guard let error = object["error"] as? [String: Any], error["message"] is String, error["name"] is String,
                boolean(object["recoverable"]), let context = object["errorContext"] as? String,
                ["model_call", "tool_execution", "system", "user_input"].contains(context)
            else { throw Invalid.payload }
            kind = .error
        case "sessionEnd":
            guard let reason = object["reason"] as? String,
                ["complete", "error", "abort", "timeout", "user_exit"].contains(reason)
            else { throw Invalid.payload }
            kind = .end
        default: throw Invalid.payload
        }
        return try Self(
            kind: kind, session: identity(object["sessionId"]), turn: nil, request: nil,
            milliseconds: number(object["timestamp"]))
    }
}

struct AgentActivity: Codable, Equatable, Sendable {
    enum Problem: String, Codable {
        case invalid, missingStart, sequence, conflict, ended, limit
    }

    let id: UUID
    let program: Program
    let created: Date
    private(set) var last: AgentEvent?
    private(set) var observed: Date?
    private(set) var problem: Problem?
    private var retired: [String] = []
    private var requests: [AgentEvent.Request] = []
    private var submitted = false

    init(id: UUID, program: Program, now: Date) {
        self.id = id
        self.program = program
        created = now
    }

    static let lifetime: TimeInterval = 90

    var valid: Bool {
        guard program != .shell, retired.count <= 129, requests.count <= 257,
            (last == nil) == (observed == nil)
        else { return false }
        guard let last else { return retired.isEmpty && requests.isEmpty }
        let ids = retired + requests.map(\.id) + [last.session, last.turn].compactMap { $0 }
        guard ids.allSatisfy({ $0.wholeMatch(of: /[0-9a-f]{64}/) != nil }),
            requests.allSatisfy({ $0.attempt > 0 }), !retired.contains(where: { $0 == last.turn })
        else { return false }
        if program == .copilot {
            guard let milliseconds = last.milliseconds, milliseconds > 0,
                observed == Date(timeIntervalSince1970: Double(milliseconds) / 1000)
            else { return false }
            return last.turn == nil && last.request == nil && retired.isEmpty && requests.isEmpty
                && [.start, .submitted, .permissionPrompt, .question, .stop, .error, .end].contains(last.kind)
        }
        guard !submitted, last.milliseconds == nil, (last.kind == .start) == (last.turn == nil),
            last.turn == nil || !requests.isEmpty
        else { return false }
        switch last.kind {
        case .working, .requestEnded, .requestFailed, .requestCancelled:
            return last.request != nil && last.request == requests.last
        case .start, .permissionCheck, .interrupted, .stop: return last.request == nil
        default: return false
        }
    }

    private var closed: Bool { problem == .conflict || problem == .ended || problem == .limit }

    mutating func receive(_ data: Data, hook: String, now: Date) {
        guard !closed, program != .shell, (program == .codex) == (hook == "codex") else { return }
        do {
            guard let event = try AgentEvent.decode(data, hook: hook) else { return }
            if let last, last.session != event.session {
                problem = .conflict
                return
            }
            guard last != nil || event.kind == .start else {
                problem = .missingStart
                return
            }
            if let ms = event.milliseconds {
                let source = Date(timeIntervalSince1970: Double(ms) / 1000)
                guard source >= created.addingTimeInterval(-0.001), source <= now else {
                    throw AgentEvent.Invalid.payload
                }
                // Even a delayed sessionEnd breaks continuity. There is no hook replay cursor on resume.
                if event.kind != .end, let previous = last?.milliseconds, ms <= previous {
                    if ms == previous && event != last { problem = .sequence }
                    return
                }
                recordCopilot(event, at: source)
            } else {
                recordCodex(event, at: now)
            }
        } catch {
            problem = .invalid
        }
    }

    private mutating func recordCopilot(_ event: AgentEvent, at date: Date) {
        last = event
        observed = date
        switch event.kind {
        case .end: problem = .ended
        case .submitted:
            problem = submitted ? .sequence : nil
            submitted = true
        case .stop:
            if !submitted || problem != nil { problem = .sequence }
            submitted = false
        case .permissionPrompt, .question: break
        default:
            submitted = false
            problem = nil
        }
    }

    private mutating func recordCodex(_ event: AgentEvent, at date: Date) {
        if event == last { return }
        if let turn = event.turn {
            if retired.contains(turn) { return }
            let different = last?.turn != turn
            let terminal = last?.kind == .stop || last?.kind == .interrupted
            if event.kind == .working, let request = event.request {
                if different {
                    if let prior = last?.turn {
                        retired.append(prior)
                        if !terminal { problem = .sequence }
                    }
                    requests = []
                    if terminal { problem = nil }
                }
                if let prior = requests.first(where: { $0.id == request.id }) {
                    guard prior == requests.last, request.attempt > prior.attempt else { return }
                }
                if !different && terminal {
                    problem = .sequence
                    return
                }
                if request.id == requests.last?.id { requests.removeLast() }
                requests.append(request)
            } else if different {
                // An end before its start cannot become a new working turn later.
                retired.append(turn)
                problem = .sequence
                if retired.count > 128 { problem = .limit }
                return
            } else if terminal {
                if event.kind == .stop || event.kind == .interrupted { problem = .sequence }
                return
            } else if let request = event.request, request != requests.last {
                if !requests.contains(where: { $0.id == request.id && $0.attempt >= request.attempt }) {
                    problem = .sequence
                }
                return
            } else if event.request != nil {
                if event.kind == .requestEnded && last?.kind == .permissionCheck { return }
                if last?.request != nil && last?.kind != .working {
                    problem = .sequence
                    return
                }
            }
            if retired.count > 128 || requests.count > 256 { problem = .limit }
        } else if last != nil {
            return
        } else {
            problem = nil
        }
        last = event
        observed = date
    }

    func reading(since: Date, now: Date) -> AgentReading {
        if let problem { return AgentReading(.problem(problem), observed) }
        guard let last, let observed else { return AgentReading(.listening) }
        guard (0...Self.lifetime).contains(now.timeIntervalSince(observed)) else {
            return AgentReading(.stale, observed)
        }
        guard observed >= since else { return AgentReading(.previous, observed) }
        return AgentReading(.signal(last.kind), observed)
    }
}

struct AgentReading: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case off, unsupported, unavailable, listening, previous, stale
        case problem(AgentActivity.Problem)
        case signal(AgentEvent.Kind)
    }

    let state: State
    let observed: Date?

    init(_ state: State, _ observed: Date? = nil) {
        self.state = state
        self.observed = observed
    }
}
