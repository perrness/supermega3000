import Foundation

// The provider's stdin object never leaves the helper. Only these discriminators and opaque identities do.
struct AgentEvent: Codable, Equatable, Sendable {
    enum Kind: String, Codable {
        case start, working, permissionCheck, requestEnded, requestFailed, requestCancelled, interrupted, stop
        case submitted, processing, toolUse, toolResult, toolFailed, permissionPrompt, question, inputReturned, error,
            end

        var copilotProgress: Bool {
            self == .processing || self == .toolResult || self == .toolFailed || self == .inputReturned
        }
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
    let tool: String?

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
            var tool: String?
            switch object["hook_event_name"] as? String {
            case "SessionStart":
                guard let source = object["source"] as? String,
                    ["startup", "resume", "compact", "clear", "fork"].contains(source), object["turn_id"] == nil
                else { throw Invalid.payload }
                return Self(kind: .start, session: session, turn: nil, request: nil, milliseconds: nil, tool: nil)
            case "UserPromptSubmit":
                guard object["prompt"] is String else { throw Invalid.payload }
                kind = .submitted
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
            case "PreToolUse", "PostToolUse":
                guard let name = object["tool_name"] as? String, !name.isEmpty, object["tool_input"] != nil else {
                    throw Invalid.payload
                }
                tool = try identity(object["tool_use_id"])
                if object["hook_event_name"] as? String == "PostToolUse" {
                    guard object["tool_response"] != nil else { throw Invalid.payload }
                    kind = .toolResult
                } else {
                    kind = name == "request_user_input" ? .question : .toolUse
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
                kind: kind, session: session, turn: identity(object["turn_id"]), request: request, milliseconds: nil,
                tool: tool)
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
        case "userPromptTransformed":
            guard object["prompt"] is String, object["transformedPrompt"] is String else { throw Invalid.payload }
            kind = .processing
        case "postToolUse", "postToolUseFailure":
            guard let name = object["toolName"] as? String, !name.isEmpty, object["toolArgs"] != nil else {
                throw Invalid.payload
            }
            if hook == "postToolUse" {
                guard let result = object["toolResult"] as? [String: Any], result["resultType"] as? String == "success"
                else { throw Invalid.payload }
                kind = name == "ask_user" ? .inputReturned : .toolResult
            } else {
                guard object["error"] is String else { throw Invalid.payload }
                kind = .toolFailed
            }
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
            milliseconds: number(object["timestamp"]), tool: nil)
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
    private var tools: [String]?
    private var submitted = false

    init(id: UUID, program: Program, now: Date) {
        self.id = id
        self.program = program
        created = now
    }

    private static let toolLimit = 128

    var valid: Bool {
        guard program != .shell, retired.count <= 129, requests.count <= 257,
            (tools?.count ?? 0) <= Self.toolLimit,
            (last == nil) == (observed == nil)
        else { return false }
        guard let last else { return retired.isEmpty && requests.isEmpty && tools == nil && !submitted }
        let ids = retired + requests.map(\.id) + (tools ?? []) + [last.session, last.turn].compactMap { $0 }
        guard ids.allSatisfy({ $0.wholeMatch(of: /[0-9a-f]{64}/) != nil }),
            requests.allSatisfy({ $0.attempt > 0 }), !retired.contains(where: { $0 == last.turn })
        else { return false }
        if program == .copilot {
            guard let milliseconds = last.milliseconds, milliseconds > 0,
                observed == Date(timeIntervalSince1970: Double(milliseconds) / 1000),
                last.turn == nil, last.request == nil, last.tool == nil, tools == nil,
                retired.isEmpty, requests.isEmpty
            else { return false }
            if last.kind.copilotProgress { return submitted }
            return [.start, .submitted, .permissionPrompt, .question, .stop, .error, .end].contains(last.kind)
        }
        guard last.milliseconds == nil, (last.kind == .start) == (last.turn == nil),
            last.turn == nil ? (!submitted && requests.isEmpty && tools == nil) : (submitted || !requests.isEmpty)
        else { return false }
        switch last.kind {
        case .working, .requestEnded, .requestFailed, .requestCancelled:
            return last.tool == nil && last.request != nil && last.request == requests.last
        case .toolUse, .toolResult, .question:
            guard let tool = last.tool else { return false }
            return last.request == nil && tools?.contains(tool) == true
        case .submitted: return submitted && requests.isEmpty && last.request == nil && last.tool == nil
        case .start, .permissionCheck, .interrupted, .stop: return last.request == nil && last.tool == nil
        default: return false
        }
    }

    private var closed: Bool { problem == .conflict || problem == .ended || problem == .limit }

    var specialistSession: String? {
        closed ? nil : last?.session
    }

    mutating func receive(_ data: Data, hook: String, now: Date) {
        guard !closed, program != .shell, (program == .codex) == (hook == "codex") else { return }
        do {
            guard let event = try AgentEvent.decode(data, hook: hook) else { return }
            if let last, last.session != event.session {
                problem = .conflict
                return
            }
            // SessionStart can be skipped before hook review. Only a root start can bind this launch.
            guard last != nil || event.kind == .start || event.kind == .submitted || event.kind == .working else {
                problem = .missingStart
                return
            }
            if let ms = event.milliseconds {
                let source = Date(timeIntervalSince1970: Double(ms) / 1000)
                guard source >= created.addingTimeInterval(-0.001), source <= now else {
                    throw AgentEvent.Invalid.payload
                }
                // Even a delayed sessionEnd breaks continuity. There is no hook replay cursor on resume.
                if event.kind != .end, let previous = last?.milliseconds {
                    guard ms >= previous, event != last else { return }
                    if event.kind.copilotProgress && !submitted { return }
                    if last?.kind == .question && (event.kind == .toolResult || event.kind == .toolFailed) { return }
                    if ms == previous {
                        // Parallel tool results can tie. Prefer a boundary or attention report over progress.
                        if event.kind.copilotProgress { return }
                        if last?.kind.copilotProgress != true {
                            problem = .sequence
                            return
                        }
                    }
                }
                recordCopilot(event, at: source)
            } else {
                recordCodex(event, at: now)
            }
        } catch {
            if problem != .sequence { problem = .invalid }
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
        case .processing, .toolResult, .toolFailed, .inputReturned:
            if problem == .invalid { problem = nil }
        case .permissionPrompt, .question, .error:
            // A fresh session notification is useful even if we can no longer pair a stop.
            if problem != nil { submitted = false }
            problem = nil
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
            if different && (event.kind == .submitted || event.kind == .working) {
                if let prior = last?.turn { retired.append(prior) }
                requests = []
                tools = nil
                submitted = event.kind == .submitted
                problem = nil
            }
            if event.kind == .submitted {
                guard different else { return }
            } else if event.kind == .working, let request = event.request {
                if let prior = requests.first(where: { $0.id == request.id }) {
                    guard prior == requests.last, request.attempt > prior.attempt else { return }
                }
                if !different && terminal {
                    problem = .sequence
                    return
                }
                if request.id == requests.last?.id { requests.removeLast() }
                requests.append(request)
            } else if let tool = event.tool {
                guard !different, !terminal else { return }
                if tools?.contains(tool) == true {
                    guard event.kind == .toolResult, last?.tool == tool else { return }
                } else {
                    guard (tools?.count ?? 0) < Self.toolLimit else { return }
                    if tools == nil { tools = [] }
                    tools?.append(tool)
                }
                // Another parallel tool finishing doesn't answer an outstanding question.
                if last?.kind == .question, last?.tool != tool { return }
                if last?.kind == .permissionCheck, event.kind != .question { return }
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
            } else if last?.kind == .question && (event.kind == .permissionCheck || event.request != nil) {
                // Keep the tool ID so the answer can resume the turn after a parallel access check or late reply.
                return
            } else if event.request != nil {
                if event.kind == .requestEnded && (last?.kind == .permissionCheck || last?.tool != nil) { return }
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
        if problem == .invalid { problem = nil }
        last = event
        observed = date
    }

    func reading(since: Date, now: Date) -> AgentReading {
        if let problem { return AgentReading(.problem(problem), observed) }
        guard let last, let observed else { return AgentReading(.listening) }
        guard observed <= now else { return AgentReading(.future, observed) }
        // Hooks report transitions, not heartbeats. A long model call, tool or question can be silent
        // until the next transition. Only trust reports from this uninterrupted observation.
        guard observed >= since else { return AgentReading(.previous, observed, history: last.kind) }
        return AgentReading(.signal(last.kind), observed)
    }
}

struct AgentReading: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case off, unsupported, unavailable, listening, previous, future
        case problem(AgentActivity.Problem)
        case signal(AgentEvent.Kind)
    }

    enum Indicator { case working, attention, done, quiet }

    let state: State
    let observed: Date?
    let history: AgentEvent.Kind?

    var indicator: Indicator {
        guard case .signal(let kind) = state else { return .quiet }
        return switch kind {
        case .working, .processing, .requestEnded, .toolUse, .toolResult, .inputReturned:
            .working
        case .permissionCheck, .permissionPrompt, .question, .requestFailed, .requestCancelled,
            .interrupted, .toolFailed, .error:
            .attention
        case .stop: .done
        case .start, .submitted, .end: .quiet
        }
    }

    init(_ state: State, _ observed: Date? = nil, history: AgentEvent.Kind? = nil) {
        self.state = state
        self.observed = observed
        self.history = history
    }
}

struct AgentActivitySnapshot: Sendable {
    let root: AgentActivity
    let specialistSnapshot: SpecialistSnapshot

    var specialists: SpecialistActivity? {
        guard case .available(let activity) = specialistSnapshot else { return nil }
        return activity
    }
}
