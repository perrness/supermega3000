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

    func correlating(tool id: String) -> Self {
        Self(kind: kind, session: session, turn: turn, request: request, milliseconds: milliseconds, tool: id)
    }

    static func shellSignature(_ data: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let name = object["tool_name"] as? String, name == "Bash",
            let input = object["tool_input"] as? [String: Any],
            let command = input["command"] as? String, !command.isEmpty
        else { return nil }
        // No tokenization, descriptions or arguments are persisted.
        return WorkflowText.hash(Data((name + "\0" + command).utf8))
    }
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
                    kind =
                        ["request_user_input", "request_user_input_async"].contains(SpecialistAction.toolAlias(name))
                        ? .question : .toolUse
                }
            case "PermissionRequest":
                guard object["tool_name"] is String, object["tool_input"] != nil else { throw Invalid.payload }
                if let value = object["tool_use_id"] { tool = try identity(value) }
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
    private var completedTools: [Int]?
    private var submitted = false
    private struct PermissionCandidate: Codable, Equatable, Sendable {
        let tool: String
        let signature: String
    }
    private var permissionCandidate: PermissionCandidate?
    private var permissionAmbiguous: Bool?
    private var overlappingBash: [Int]?
    private struct CodexAttention: Codable, Equatable, Sendable {
        var questions: [Int] = []
        var permissions: [Int] = []
        var uncertain = false

        var empty: Bool { questions.isEmpty && permissions.isEmpty && !uncertain }

        func event(in turn: AgentEvent, tools: [String]) -> AgentEvent? {
            let kind: AgentEvent.Kind
            let call: String?
            if let index = questions.first {
                kind = .question
                call = tools[index]
            } else if let index = permissions.first {
                kind = .permissionCheck
                call = tools[index]
            } else if uncertain {
                kind = .permissionCheck
                call = nil
            } else {
                return nil
            }
            return AgentEvent(
                kind: kind, session: turn.session, turn: turn.turn, request: nil,
                milliseconds: nil, tool: call)
        }
    }
    private var codexAttention: CodexAttention?

    init(id: UUID, program: Program, now: Date) {
        self.id = id
        self.program = program
        created = now
    }

    private static let toolLimit = 128
    private static let attentionReserve = 8
    private static let retiredLimit = 168

    var valid: Bool {
        guard program != .shell, retired.count <= Self.retiredLimit + 1, requests.count <= 257,
            (tools?.count ?? 0) <= Self.toolLimit + Self.attentionReserve,
            (last == nil) == (observed == nil)
        else { return false }
        let completed = completedTools ?? []
        guard Set(completed).count == completed.count,
            completed.allSatisfy({ $0 >= 0 && $0 < (tools?.count ?? 0) })
        else { return false }
        guard let last else {
            return retired.isEmpty && requests.isEmpty && tools == nil && completedTools == nil && !submitted
                && permissionCandidate == nil && permissionAmbiguous == nil && overlappingBash == nil
                && codexAttention == nil
        }
        let ids = retired + requests.map(\.id) + (tools ?? []) + [last.session, last.turn, last.tool].compactMap { $0 }
        guard ids.allSatisfy({ $0.wholeMatch(of: /[0-9a-f]{64}/) != nil }),
            requests.allSatisfy({ $0.attempt > 0 }), !retired.contains(where: { $0 == last.turn }),
            permissionAmbiguous != false
        else { return false }
        if program == .copilot {
            guard let milliseconds = last.milliseconds, milliseconds > 0,
                observed == Date(timeIntervalSince1970: Double(milliseconds) / 1000),
                last.turn == nil, last.request == nil, last.tool == nil, tools == nil, completedTools == nil,
                retired.isEmpty, requests.isEmpty, permissionCandidate == nil, permissionAmbiguous == nil,
                overlappingBash == nil, codexAttention == nil
            else { return false }
            if last.kind.copilotProgress { return submitted }
            return [.start, .submitted, .permissionPrompt, .question, .stop, .error, .end].contains(last.kind)
        }
        guard last.milliseconds == nil, (last.kind == .start) == (last.turn == nil),
            last.turn == nil ? (!submitted && requests.isEmpty && tools == nil) : (submitted || !requests.isEmpty)
        else { return false }
        if let attention = codexAttention {
            let pending = Set(attention.questions + attention.permissions)
            guard !attention.empty, Set(attention.questions).count == attention.questions.count,
                Set(attention.permissions).count == attention.permissions.count,
                pending.allSatisfy({ $0 >= 0 && $0 < (tools?.count ?? 0) && !completed.contains($0) }),
                attention.event(in: last, tools: tools ?? []) == last
            else { return false }
        }
        if let overlaps = overlappingBash {
            guard permissionAmbiguous == true, !overlaps.isEmpty, Set(overlaps).count == overlaps.count,
                overlaps.allSatisfy({ $0 >= 0 && $0 < (tools?.count ?? 0) && !completed.contains($0) })
            else { return false }
        }
        if let candidate = permissionCandidate {
            guard permissionAmbiguous == nil, SpecialistEvent.validDigest(candidate.signature),
                SpecialistEvent.validDigest(candidate.tool),
                tools?.contains(candidate.tool) == true || (tools?.count ?? 0) >= Self.toolLimit
            else { return false }
        }
        switch last.kind {
        case .working, .requestEnded, .requestFailed, .requestCancelled:
            return last.tool == nil && last.request != nil && last.request == requests.last
        case .toolUse, .toolResult, .question:
            guard let tool = last.tool else { return false }
            return last.request == nil && tools?.contains(tool) == true
        case .submitted: return submitted && requests.isEmpty && last.request == nil && last.tool == nil
        case .permissionCheck: return last.request == nil
        case .start, .interrupted, .stop: return last.request == nil && last.tool == nil
        default: return false
        }
    }

    private var closed: Bool { problem == .conflict || problem == .ended || problem == .limit }

    func acceptsLocation(turn: String?) -> Bool {
        problem == nil && turn.map { !retired.contains($0) } != false
    }

    var mayHaveUntrackedToolReturn: Bool {
        program == .codex && problem == nil && last?.kind != .stop && last?.kind != .interrupted
            && (tools?.count ?? 0) >= Self.toolLimit
    }

    func locationEvent(_ data: Data, hook: String, previous: Self) -> AgentEvent? {
        guard problem == nil, let last,
            let event = try? AgentEvent.decode(data, hook: hook),
            event.session == last.session, event.turn == last.turn
        else { return nil }
        if program == .copilot {
            return event == last && event != previous.last && [.toolResult, .inputReturned].contains(event.kind)
                ? event : nil
        }
        guard event.kind == .toolResult, let id = event.tool, event.turn != nil,
            last.kind != .stop, last.kind != .interrupted
        else { return nil }
        if let index = tools?.firstIndex(of: id) {
            guard completedTools?.contains(index) == true, previous.completedTools?.contains(index) != true
            else { return nil }
        } else {
            // Overflow returns can still supply a confirmed location. The optional
            // location record independently deduplicates their hashed call IDs.
            guard mayHaveUntrackedToolReturn else { return nil }
        }
        return event
    }

    var specialistSession: String? {
        closed ? nil : last?.session
    }

    mutating func receive(_ data: Data, hook: String, now: Date) {
        guard !closed, program != .shell, (program == .codex) == (hook == "codex") else { return }
        do {
            guard var event = try AgentEvent.decode(data, hook: hook) else { return }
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
                        if event.kind.copilotProgress {
                            guard event.kind == .processing, last?.kind == .submitted, problem == nil else { return }
                            recordCopilot(event, at: source)
                            return
                        }
                        if last?.kind.copilotProgress != true {
                            problem = .sequence
                            return
                        }
                    }
                }
                recordCopilot(event, at: source)
            } else {
                let prior = last
                let needsSignature = event.kind == .toolUse || (event.kind == .permissionCheck && event.tool == nil)
                let signature = needsSignature ? AgentEvent.shellSignature(data) : nil
                if event.kind == .permissionCheck, event.tool == nil, event.turn == prior?.turn,
                    let candidate = permissionCandidate, candidate.signature == signature
                {
                    event = event.correlating(tool: candidate.tool)
                }
                let openTurn =
                    event.turn != nil && event.turn == prior?.turn
                    && prior?.kind != .stop && prior?.kind != .interrupted
                let newBash =
                    openTurn && event.kind == .toolUse && signature != nil
                    && event.tool.map { tools?.contains($0) != true } == true
                recordCodex(event, at: now)
                if prior?.turn != last?.turn || (openTurn && [.stop, .interrupted].contains(event.kind)) {
                    permissionCandidate = nil
                    permissionAmbiguous = nil
                    overlappingBash = nil
                } else if newBash, let tool = event.tool, let signature {
                    registerBashCall(tool, signature: signature)
                } else if openTurn, event.kind == .toolResult, let tool = event.tool {
                    if permissionCandidate?.tool == tool { permissionCandidate = nil }
                    if let index = tools?.firstIndex(of: tool), completedTools?.contains(index) == true {
                        overlappingBash?.removeAll { $0 == index }
                        if overlappingBash?.isEmpty == true {
                            overlappingBash = nil
                            permissionAmbiguous = nil
                        }
                    }
                }
            }
        } catch {
            if problem != .sequence { problem = .invalid }
        }
    }

    private mutating func registerBashCall(_ tool: String, signature: String) {
        let index = tools?.firstIndex(of: tool)
        if permissionAmbiguous == true {
            if let index { overlappingBash?.append(index) } else { overlappingBash = nil }
        } else if let candidate = permissionCandidate, candidate.tool != tool {
            if let index, let prior = tools?.firstIndex(of: candidate.tool) {
                overlappingBash = [prior, index]
            }
            permissionCandidate = nil
            permissionAmbiguous = true
        } else if permissionCandidate == nil, index != nil || mayHaveUntrackedToolReturn {
            permissionCandidate = PermissionCandidate(tool: tool, signature: signature)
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
        guard let turn = event.turn else {
            if last == nil {
                problem = nil
                updateCodexSignal(event, at: date)
            }
            return
        }
        if retired.contains(turn) { return }
        let different = last?.turn != turn
        let terminal = last?.kind == .stop || last?.kind == .interrupted
        if !different, event.kind == .working, let request = event.request,
            let prior = requests.first(where: { $0.id == request.id }),
            prior != requests.last || request.attempt <= prior.attempt
        {
            return
        }
        if different {
            guard event.kind == .submitted || event.kind == .working else {
                // An end before its start cannot become a new working turn later.
                // An unmatched tool callback does not establish a boundary.
                guard event.tool == nil || event.kind == .permissionCheck else { return }
                retired.append(turn)
                problem = retired.count > Self.retiredLimit ? .limit : .sequence
                return
            }
            if let prior = last?.turn { retired.append(prior) }
            requests = []
            tools = nil
            completedTools = nil
            codexAttention = nil
            submitted = event.kind == .submitted
            problem = nil
        } else if terminal {
            if [.working, .stop, .interrupted].contains(event.kind) { problem = .sequence }
            return
        }
        var attention = different ? CodexAttention() : currentCodexAttention()
        switch event.kind {
        case .submitted:
            guard different else { return }
        case .working:
            guard let request = event.request else { return }
            if request.id == requests.last?.id { requests.removeLast() }
            requests.append(request)
            attention.uncertain = false
        case .permissionCheck:
            if let call = event.tool, let index = toolIndex(call, reservingAttention: true) {
                guard completedTools?.contains(index) != true, !attention.permissions.contains(index) else { return }
                attention.permissions.append(index)
            } else {
                guard !attention.uncertain else { return }
                attention.uncertain = true
            }
        case .question, .toolUse, .toolResult:
            guard let call = event.tool else { return }
            let priorIndex = tools?.firstIndex(of: call)
            guard let index = toolIndex(call, reservingAttention: event.kind == .question) else {
                if event.kind == .question {
                    attention.uncertain = true
                    updateCodexAttention(attention, for: event, at: date)
                }
                return
            }
            if event.kind == .toolResult {
                guard completedTools?.contains(index) != true else { return }
                if completedTools == nil { completedTools = [] }
                completedTools?.append(index)
                let resolved = attention.questions.contains(index) || attention.permissions.contains(index)
                attention.questions.removeAll { $0 == index }
                attention.permissions.removeAll { $0 == index }
                if !resolved, priorIndex != nil, last?.tool != call { return }
            } else {
                guard priorIndex == nil || (event.kind == .question && attention.permissions.contains(index)),
                    completedTools?.contains(index) != true
                else { return }
                if event.kind == .question {
                    guard !attention.questions.contains(index) else { return }
                    attention.questions.append(index)
                }
            }
        case .requestEnded, .requestFailed, .requestCancelled:
            guard let request = event.request else { return }
            if request != requests.last {
                if !requests.contains(where: { $0.id == request.id && $0.attempt >= request.attempt }) {
                    problem = .sequence
                }
                return
            }
            if !attention.empty || (event.kind == .requestEnded && last?.tool != nil) { return }
            if last?.request != nil && last?.kind != .working {
                problem = .sequence
                return
            }
        case .stop, .interrupted:
            attention = CodexAttention()
        default:
            return
        }
        if retired.count > Self.retiredLimit || requests.count > 256 { problem = .limit }
        updateCodexAttention(attention, for: event, at: date)
    }

    private func currentCodexAttention() -> CodexAttention {
        if let codexAttention { return codexAttention }
        // Older snapshots kept only the visible question or access check.
        var attention = CodexAttention()
        if let last, last.kind == .question || last.kind == .permissionCheck {
            if let tool = last.tool, let index = tools?.firstIndex(of: tool) {
                if last.kind == .question {
                    attention.questions.append(index)
                } else {
                    attention.permissions.append(index)
                }
            } else {
                attention.uncertain = true
            }
        }
        return attention
    }

    private mutating func toolIndex(_ call: String, reservingAttention: Bool) -> Int? {
        if let index = tools?.firstIndex(of: call) { return index }
        let count = tools?.count ?? 0
        let limit = Self.toolLimit + (reservingAttention ? Self.attentionReserve : 0)
        guard count < limit else { return nil }
        if tools == nil { tools = [] }
        tools?.append(call)
        return count
    }

    private mutating func updateCodexAttention(_ attention: CodexAttention, for event: AgentEvent, at date: Date) {
        codexAttention = attention.empty ? nil : attention
        let signal = attention.event(in: event, tools: tools ?? []) ?? event
        if signal != last { updateCodexSignal(signal, at: date) }
    }

    private mutating func updateCodexSignal(_ event: AgentEvent, at date: Date) {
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
    var locations: [HookLocation] = []

    var specialists: SpecialistActivity? {
        guard case .available(let activity) = specialistSnapshot else { return nil }
        return activity
    }
}
