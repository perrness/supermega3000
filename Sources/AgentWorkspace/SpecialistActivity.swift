import Foundation

struct SpecialistEvent {
    enum Kind { case start, progress, stop }
    enum Route { case root(SpecialistLaunch?), ignore, specialist(SpecialistEvent) }

    let program: Program
    let session: String
    let key: String?
    let kind: Kind
    let date: Date
    let role: String?
    let tool: String?
    let sample: String?
    var action: SpecialistAction?
    var launch: SpecialistLaunch?
    var lookup: SpecialistCodexLookup?
    var turn: String? { lookup?.turn }

    private static let markers = [
        "agent_id", "agent_type", "parent_agent_id", "agentId", "agentType", "parentAgentId", "agentName",
    ]

    static func classify(_ data: Data, command: String, now: Date) -> Route {
        let dedicated = ["codex-specialist", "subagentStart", "subagentStop"].contains(command)
        guard !data.isEmpty, data.count <= AgentEvent.limit,
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            // An incomplete root boundary must invalidate the preceding signal.
            // Supplemental hooks may carry large payloads and can be dropped.
            return [
                "codex", "sessionStart", "userPromptSubmitted", "notification", "agentStop", "errorOccurred",
                "sessionEnd",
            ].contains(command) ? .root(nil) : .ignore
        }
        let eventName = object["hook_event_name"] as? String
        let lifecycle = eventName == "SubagentStart" || eventName == "SubagentStop"
        guard dedicated || lifecycle || markers.contains(where: { object[$0] != nil }) else {
            return .root(command == "codex-tool" ? launch(object, name: eventName, date: now) : nil)
        }
        guard object["cwd"] is String else { return .ignore }
        let event: Self?
        switch command {
        case "codex", "codex-tool", "codex-specialist":
            event = codex(object, eventName: eventName, now: now)
        case "subagentStart", "subagentStop", "postToolUse", "postToolUseFailure":
            event = copilot(object, command: command, now: now)
        default:
            event = nil
        }
        return event.map(Route.specialist) ?? .ignore
    }

    // An observed spawn call is a launch request, not proof a particular
    // agent is running. Match its return by call ID, never by the role.
    private static func launch(_ object: [String: Any], name: String?, date: Date) -> SpecialistLaunch? {
        guard name == "PreToolUse" || name == "PostToolUse",
            let tool = object["tool_name"] as? String, SpecialistAction.toolAlias(tool) == "spawn_agent",
            object["cwd"] is String,
            object["sessionId"] == nil, object["turnId"] == nil,
            let session = identity(object["session_id"]), let turn = identity(object["turn_id"]),
            let call = identity(object["tool_use_id"]), let input = object["tool_input"] as? [String: Any]
        else { return nil }
        return SpecialistLaunch(
            call: call, session: session, turn: turn, date: date,
            role: label(input["agent_type"]) ?? SpecialistActivity.fallbackRole, returned: name == "PostToolUse")
    }

    private static func codex(_ object: [String: Any], eventName: String?, now: Date) -> Self? {
        guard object["sessionId"] == nil, object["agentId"] == nil,
            let session = identity(object["session_id"]), let agent = identity(object["agent_id"]),
            let turn = identity(object["turn_id"]), agent != session
        else { return nil }
        let kind: Kind
        var tool: String?
        var sample: String?
        var action: SpecialistAction?
        switch eventName {
        case "SubagentStart", "SubagentStop":
            guard object["agent_type"] is String,
                eventName == "SubagentStart" || isBoolean(object["stop_hook_active"])
            else { return nil }
            kind = eventName == "SubagentStart" ? .start : .stop
        case "PreToolUse", "PostToolUse":
            guard let rawTool = object["tool_name"] as? String, let call = identity(object["tool_use_id"]) else {
                return nil
            }
            kind = .progress
            tool = label(SpecialistAction.toolAlias(rawTool)) ?? "Tool"
            sample = digest((eventName ?? "") + call)
            action = .tool(
                rawTool, input: object["tool_input"],
                phase: eventName == "PreToolUse" ? .started : .returned, date: now, call: call)
        case "PermissionRequest":
            guard let name = object["tool_name"] as? String else { return nil }
            kind = .progress
            action = .permission(name, date: now, call: identity(object["tool_use_id"]))
        case "PreModelRequest", "PostModelRequest":
            guard object["kind"] as? String == "sampling", identity(object["thread_id"]) == agent,
                let request = identity(object["request_id"]), let attempt = integer(object["attempt_number"])
            else { return nil }
            kind = .progress
            let call = digest(request + String(attempt))
            sample = digest((eventName ?? "") + call)
            let phase: SpecialistAction.Phase
            if eventName == "PreModelRequest" {
                phase = .started
            } else {
                switch object["status"] as? String {
                case "completed": phase = .returned
                case "failed": phase = .failed
                case "cancelled": phase = .cancelled
                default: return nil
                }
            }
            action = SpecialistAction(date: now, kind: .model, phase: phase, call: call)
        default: return nil
        }
        return Self(
            program: .codex, session: session, key: digest(agent + turn), kind: kind, date: now,
            role: label(object["agent_type"]), tool: tool, sample: sample, action: action,
            launch: launch(object, name: eventName, date: now),
            lookup: SpecialistCodexLookup(child: agent, turn: turn))
    }

    private static func copilot(_ object: [String: Any], command: String, now: Date) -> Self? {
        guard object["session_id"] == nil, object["agent_id"] == nil, object["agent_type"] == nil,
            object["parent_agent_id"] == nil, object["hook_event_name"] == nil,
            let reportedSession = identity(object["sessionId"]), let milliseconds = integer(object["timestamp"])
        else { return nil }
        let date = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        guard date <= now else { return nil }
        let key = identity(object["agentId"])
        let parent = identity(object["parentAgentId"])
        guard object["parentAgentId"] == nil || parent != nil else { return nil }
        let session: String
        if reportedSession == key {
            // Copilot child tool reports can use the child's own session ID.
            // The store still pins them to the distinct, validated parent.
            guard command == "postToolUse" || command == "postToolUseFailure",
                label(object["agentType"]) != nil, let parent, parent != reportedSession
            else { return nil }
            session = parent
        } else {
            guard parent == nil || parent == reportedSession else { return nil }
            session = reportedSession
        }
        let kind: Kind
        var tool: String?
        var action: SpecialistAction?
        switch command {
        case "subagentStart":
            guard object["agentName"] is String, object["agentId"] == nil || key != nil else { return nil }
            kind = .start
        case "subagentStop":
            guard key != nil, object["stopReason"] as? String == "end_turn" else { return nil }
            kind = .stop
        default:
            guard key != nil, let rawTool = object["toolName"] as? String else { return nil }
            kind = .progress
            tool = label(rawTool) ?? "Tool"
            let resultType = (object["toolResult"] as? [String: Any])?["resultType"] as? String
            let phase: SpecialistAction.Phase =
                command == "postToolUseFailure"
                ? .failed : resultType == "success" ? .succeeded : .returned
            action = .tool(rawTool, input: object["toolArgs"], phase: phase, date: date)
        }
        return Self(
            program: .copilot, session: session, key: key, kind: kind, date: date,
            role: label(object["agentName"] ?? object["agentType"]), tool: tool, sample: nil, action: action)
    }

    static func label(_ value: Any?) -> String? {
        func letter(_ c: UInt8) -> Bool { (65...90).contains(c) || (97...122).contains(c) }
        guard let text = value as? String, text.utf8.count <= 40, let first = text.utf8.first, letter(first),
            text.utf8.allSatisfy({ letter($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }),
            UUID(uuidString: text) == nil
        else { return nil }
        return text
    }

    static func identity(_ value: Any?) -> String? {
        guard let text = value as? String, text.utf8.count <= 128,
            text.wholeMatch(of: /[A-Za-z0-9._:-]{1,128}/) != nil
        else { return nil }
        return digest(text)
    }

    static func validDigest(_ text: String) -> Bool {
        // A busy run has hundreds of samples. This is checked under the same lock as the parent.
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func digest(_ text: String) -> String { WorkflowText.hash(Data(text.utf8)) }

    private static func isBoolean(_ value: Any?) -> Bool {
        guard let value = value as? NSNumber else { return false }
        return CFGetTypeID(value) == CFBooleanGetTypeID()
    }

    private static func integer(_ value: Any?) -> Int64? {
        guard let value = value as? NSNumber, !isBoolean(value),
            let number = Int64(value.stringValue), number > 0
        else { return nil }
        return number
    }
}

struct SpecialistLaunch: Codable, Equatable, Identifiable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case call = "id"
        case session, turn, date, role, returned
    }

    let call: String
    var id: String { SpecialistEvent.digest(session + turn + call) }
    let session: String
    let turn: String
    let date: Date
    let role: String
    let returned: Bool
}

struct SpecialistCodexLookup: Codable, Equatable, Sendable {
    let child: String
    let turn: String

    func matches(_ row: String) -> Bool {
        SpecialistEvent.validDigest(child) && SpecialistEvent.validDigest(turn)
            && SpecialistEvent.digest(child + turn) == row
    }
}

struct SpecialistActivity: Codable, Equatable, Sendable {
    static func roleTitle(_ role: String, number: Int? = nil) -> String {
        let words = role.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        let title = words.prefix(1).uppercased() + words.dropFirst()
        return number.map { "\(title) · \($0)" } ?? title
    }

    struct Row: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let number: Int
        var role: String
        var started: Date?
        var observed: Date
        var stopped = false
        var lookup: SpecialistCodexLookup?
        var tool: String?
        var toolDate: Date?
        var samples: [String] = []
        var history: [SpecialistAction]?
        var pendingActions: [SpecialistAction]?
        var pendingPermissions: [SpecialistAction]?
        var actions: [SpecialistAction] { history ?? [] }
        var inFlight: [SpecialistAction] {
            guard !stopped else { return [] }
            return pendingActions ?? actions.filter { $0.call != nil && $0.phase == .started && $0.kind != .permission }
        }

        private var wait: SpecialistAction? {
            inFlight.first { $0.kind == .wait || $0.kind == .question }
        }

        func permission(at now: Date) -> SpecialistAction? {
            pendingPermissions?.first {
                $0.date <= now && now.timeIntervalSince($0.date) < SpecialistActivity.activityLife
            }
        }

        func currentAction(at now: Date) -> SpecialistAction? {
            let recent = actions.first { $0.kind != .permission }
            guard status(at: now).live else { return recent }
            return permission(at: now) ?? wait ?? inFlight.first ?? recent
        }

        enum Status: String, CaseIterable {
            case active = "Working"
            case waiting = "Waiting"
            case stopped = "Done"
            case recent = "Recent"
            case lastReported = "Quiet"

            var live: Bool { self == .active || self == .waiting }
        }

        func status(at now: Date) -> Status {
            if stopped { return .stopped }
            guard now.timeIntervalSince(observed) < SpecialistActivity.activityLife else { return .lastReported }
            if permission(at: now) != nil || wait != nil { return .waiting }
            if started != nil || !inFlight.isEmpty { return .active }
            return recentlyReturned(at: now) ? .recent : .lastReported
        }

        func recentlyReturned(at now: Date) -> Bool {
            !stopped && started == nil && now.timeIntervalSince(observed) < SpecialistActivity.recentLife
                && actions.first.map { $0.phase != .started } == true
        }

        func elapsed(at now: Date) -> TimeInterval? {
            started.map { max(0, (status(at: now).live ? now : observed).timeIntervalSince($0)) }
        }
    }

    struct Notice: Codable, Equatable, Sendable {
        let role: String
        let date: Date
    }

    struct Reading: Equatable, Sendable {
        var rows: [Row]
        var starts: [Notice]
        var notice: Notice? { starts.first }
        var pending: [SpecialistLaunch]
        var limited: Bool
        var lookupDates: [String: Date] = [:]

        var hasEvidence: Bool { !rows.isEmpty || !starts.isEmpty || !pending.isEmpty }
    }

    static let fileLimit = 144 * 1024
    private static let rowLimit = 24
    private static let retiredLimit = 256
    private static let sampleLimit = 32
    static let historyLimit = 5
    private static let pendingActionLimit = 8
    private static let launchLimit = 16
    private static let launchRetention = 64
    static let launchLife: TimeInterval = 30
    static let noticeLife: TimeInterval = 12
    static let recentLife: TimeInterval = 6
    static let activityLife: TimeInterval = 60
    private static let codexStartGrace: TimeInterval = 5
    static let fallbackRole = "Specialist"

    let id: UUID
    let program: Program
    let session: String

    init(id: UUID, program: Program, session: String) {
        self.id = id
        self.program = program
        self.session = session
    }

    private(set) var rows: [Row] = []
    private(set) var notice: Notice?
    private var priorStarts: [Notice]?
    private var launches: [SpecialistLaunch]?
    private var retired: [String] = []
    private var limitedAt: Date?

    var latest: Date? {
        [notice?.date, limitedAt, rows.map(\.observed).max(), launches?.map(\.date).max()].compactMap { $0 }.max()
    }

    func valid(since created: Date) -> Bool {
        let keys = rows.map(\.id) + retired
        let earliest = created.addingTimeInterval(program == .copilot ? -0.001 : 0)
        let starts = [notice].compactMap { $0 } + (priorStarts ?? [])
        let requests = launches ?? []
        guard starts.count <= Self.launchLimit,
            starts.allSatisfy({
                program == .copilot && $0.date >= earliest && SpecialistEvent.label($0.role) != nil
            }), requests.count <= Self.launchRetention,
            Set(requests.map { [$0.turn, $0.call] }).count == requests.count,
            requests.allSatisfy({
                program == .codex && $0.session == session && $0.date >= earliest
                    && SpecialistEvent.validDigest($0.call) && SpecialistEvent.validDigest($0.turn)
                    && SpecialistEvent.label($0.role) != nil
            })
        else { return false }
        guard program != .shell, SpecialistEvent.validDigest(session),
            rows.count <= Self.rowLimit, retired.count <= Self.retiredLimit
        else { return false }
        return keys.count == Set(keys).count
            && keys.allSatisfy(SpecialistEvent.validDigest)
            && Set(rows.map(\.number)).count == rows.count
            && (limitedAt.map { $0 >= earliest } ?? true)
            && validRows(earliest: earliest)
    }

    private func validRows(earliest: Date) -> Bool {
        var checkedFiles = Set<String>()
        func valid(_ action: SpecialistAction, observed: Date) -> Bool {
            guard action.date >= earliest, action.date <= observed, action.valid else { return false }
            guard let file = action.file else { return true }
            return !checkedFiles.insert(file).inserted || SpecialistAction.validBasename(file)
        }

        return rows.allSatisfy { row in
            (1...(Self.rowLimit + Self.retiredLimit)).contains(row.number)
                && (row.lookup.map { program == .codex && $0.matches(row.id) } ?? true)
                && SpecialistEvent.label(row.role) != nil && row.observed >= earliest
                && (row.started.map { $0 >= earliest && $0 <= row.observed } ?? true)
                && (row.tool == nil) == (row.toolDate == nil)
                && (row.tool.map { SpecialistEvent.label($0) != nil } ?? true)
                && (row.toolDate.map { $0 >= earliest && $0 <= row.observed } ?? true)
                && row.samples.count <= Self.sampleLimit && row.samples.allSatisfy(SpecialistEvent.validDigest)
                && row.actions.count <= Self.historyLimit
                && row.actions.allSatisfy { valid($0, observed: row.observed) }
                && (row.pendingPermissions.map { permissions in
                    !row.stopped && permissions.count <= Self.pendingActionLimit
                        && permissions.allSatisfy {
                            $0.kind == .permission && $0.phase == .started && valid($0, observed: row.observed)
                        }
                } ?? true)
                && (row.pendingActions.map { pending in
                    pending.count <= Self.pendingActionLimit
                        && Set(pending.compactMap(\.call)).count == pending.count
                        && pending.allSatisfy { $0.phase == .started && valid($0, observed: row.observed) }
                } ?? true)
        }
    }

    mutating func receive(_ launch: SpecialistLaunch) {
        guard launch.session == session, program == .codex else { return }
        var recent = launches ?? []
        if let index = recent.firstIndex(where: { $0.call == launch.call && $0.turn == launch.turn }) {
            guard launch.returned, !recent[index].returned else { return }
            recent.remove(at: index)
        }
        recent.append(launch)
        if recent.count > Self.launchRetention {
            let disposable = recent.firstIndex {
                $0.returned || launch.date.timeIntervalSince($0.date) >= Self.launchLife
            }
            if let disposable { recent.remove(at: disposable) } else { recent.removeFirst() }
        }
        launches = recent
    }

    @discardableResult
    mutating func receive(_ event: SpecialistEvent) -> Bool {
        guard event.program == program, event.session == session else { return false }
        guard let key = event.key else {
            let start = Notice(role: event.role ?? Self.fallbackRole, date: event.date)
            var starts = [notice].compactMap { $0 } + (priorStarts ?? [])
            guard !starts.contains(start) else { return false }
            starts.append(start)
            starts.sort { $0.date > $1.date }
            notice = starts.first
            priorStarts = Array(starts.dropFirst().prefix(Self.launchLimit - 1))
            return true
        }
        if let index = rows.firstIndex(where: { $0.id == key }) {
            let accepted = Self.update(&rows[index], with: event)
            if let launch = event.launch, accepted || launch.returned { receive(launch) }
            return accepted
        }
        guard !retired.contains(key) else { return false }
        if rows.count == Self.rowLimit {
            // A full history can retire a finished or silent run, never one that is still working.
            limitedAt = max(limitedAt ?? event.date, event.date)
            guard retired.count < Self.retiredLimit,
                let oldest = rows.indices.filter({
                    rows[$0].stopped || event.date.timeIntervalSince(rows[$0].observed) >= Self.activityLife
                }).min(by: {
                    let lhs = rows[$0], rhs = rows[$1]
                    return lhs.stopped != rhs.stopped ? lhs.stopped : lhs.observed < rhs.observed
                }), event.date >= rows[oldest].observed
            else {
                if event.kind == .stop && retired.count < Self.retiredLimit { retired.append(key) }
                return false
            }
            retired.append(rows.remove(at: oldest).id)
        }
        var row = Row(
            id: key, number: rows.count + retired.count + 1, role: event.role ?? Self.fallbackRole,
            observed: event.date)
        guard Self.update(&row, with: event) else { return false }
        rows.append(row)
        if let launch = event.launch { receive(launch) }
        return true
    }

    private static func update(_ row: inout Row, with event: SpecialistEvent) -> Bool {
        guard !row.stopped else { return false }
        switch event.kind {
        case .start:
            guard row.started == nil else { return false }
            if event.date > row.observed {
                // Codex lifecycle and progress hooks can race. A nearby receipt
                // still establishes a start for this same child and turn.
                guard event.program == .codex, event.date.timeIntervalSince(row.observed) <= Self.codexStartGrace
                else { return false }
                row.observed = event.date
            }
            row.started = event.date
        case .stop:
            if let started = row.started, event.date < started {
                // Codex uses hook receipt time. A stop for this child and turn
                // still closes the row when the start helper ran later.
                guard event.program == .codex else { return false }
                row.started = nil
            }
            row.stopped = true
            row.observed = event.date
            row.history?.removeAll { $0.date > event.date }
            row.pendingActions = nil
            row.pendingPermissions = nil
            if let date = row.toolDate, date > event.date {
                row.tool = nil
                row.toolDate = nil
            }
        case .progress:
            if let action = event.action, action.kind == .permission {
                guard acceptsPermission(action, in: row) else { return false }
            } else if let action = event.action, let call = action.call {
                let previous = row.inFlight.first { $0.call == call }
                if action.phase == .started {
                    let returned = SpecialistEvent.digest(
                        (action.kind == .model ? "PostModelRequest" : "PostToolUse") + call)
                    guard previous == nil, !row.samples.contains(returned),
                        !row.actions.contains(where: { $0.call == call && $0.kind != .permission })
                    else { return false }
                }
            } else if event.date < row.observed {
                return false
            }
            if let sample = event.sample {
                guard !row.samples.contains(sample) else { return false }
                if row.samples.count == Self.sampleLimit { row.samples.removeFirst() }
                row.samples.append(sample)
            }
            row.observed = max(row.observed, event.date)
            let earliestPermission = row.observed.addingTimeInterval(-Self.activityLife)
            row.pendingPermissions?.removeAll { $0.date <= earliestPermission }
            if let action = event.action {
                var actions = row.actions
                if action.kind == .permission {
                    var permissions = row.pendingPermissions ?? []
                    permissions.removeAll { samePermission($0, action) }
                    let index = permissions.firstIndex { $0.date <= action.date } ?? permissions.endIndex
                    permissions.insert(action, at: index)
                    row.pendingPermissions = Array(permissions.prefix(Self.pendingActionLimit))
                } else if let call = action.call {
                    let inFlight = row.inFlight
                    row.pendingPermissions?.removeAll {
                        matchesPermission($0, action: action, pending: inFlight)
                    }
                    var pending = inFlight.filter { $0.call != call }
                    if action.phase == .started {
                        let index =
                            pending.firstIndex {
                                $0.date < action.date || ($0.date == action.date && ($0.call ?? "") > call)
                            } ?? pending.endIndex
                        pending.insert(action, at: index)
                    }
                    if pending.count > Self.pendingActionLimit {
                        let drop = pending.lastIndex { $0.kind != .wait && $0.kind != .question }
                        pending.remove(at: drop ?? pending.index(before: pending.endIndex))
                    }
                    row.pendingActions = pending
                    actions.removeAll { $0.call == call && $0.kind != .permission }
                }
                if action.kind == .model && actions.first?.kind == .model { actions.removeFirst() }
                if !actions.contains(action) {
                    let index = actions.firstIndex { $0.date <= action.date } ?? actions.endIndex
                    actions.insert(action, at: index)
                }
                row.history = Array(actions.prefix(Self.historyLimit))
            }
            if let tool = event.tool, row.toolDate.map({ $0 <= event.date }) ?? true {
                row.tool = tool
                row.toolDate = event.date
            }
        }
        if let lookup = event.lookup, lookup.matches(row.id) { row.lookup = lookup }
        if let role = event.role, row.role == Self.fallbackRole || event.kind != .progress {
            row.role = role
        }
        return true
    }

    private static func matchesPermission(
        _ permission: SpecialistAction, action: SpecialistAction, pending: [SpecialistAction]
    ) -> Bool {
        if let call = permission.call {
            // An exact return closes the call. A Pre supersedes the wait only if strictly newer.
            return action.call == call && (action.phase != .started || action.date > permission.date)
        }
        guard action.phase != .started, action.date >= permission.date,
            let tool = permission.toolIdentity, tool == action.toolIdentity
        else {
            return false
        }
        // Without a call ID, a second same-name call makes the association ambiguous.
        return !pending.contains { $0.toolIdentity == tool && $0.call != action.call }
    }

    private static func samePermission(_ lhs: SpecialistAction, _ rhs: SpecialistAction) -> Bool {
        if let call = lhs.call { return rhs.call == call }
        return rhs.call == nil && lhs.toolIdentity == rhs.toolIdentity
    }

    private static func acceptsPermission(_ permission: SpecialistAction, in row: Row) -> Bool {
        guard row.observed.timeIntervalSince(permission.date) < Self.activityLife,
            row.pendingPermissions?.contains(where: {
                samePermission($0, permission) && $0.date >= permission.date
            }) != true
        else { return false }

        if let call = permission.call {
            let returned = SpecialistEvent.digest("PostToolUse" + call)
            guard !row.samples.contains(returned),
                !row.actions.contains(where: { $0.call == call && $0.phase != .started })
            else { return false }
            // Equivalent to receiving the request before its exact, newer Pre.
            return !row.inFlight.contains { $0.call == call && $0.date > permission.date }
        }

        // A late request with a useful tool identity can survive unrelated activity.
        // A matching later result suppresses it only when the association is unambiguous.
        guard permission.toolIdentity != nil else { return permission.date >= row.observed }
        let inFlight = row.inFlight
        return !row.actions.contains {
            $0.kind != .permission && matchesPermission(permission, action: $0, pending: inFlight)
        }
    }

    // Keep lifecycle and correlations even if recent descriptions exhaust the byte budget.
    mutating func trimSupplementalEvidence() -> Bool {
        var trimmed = false
        for _ in 0..<8 {
            guard
                let oldest = rows.indices.compactMap({ index in
                    rows[index].history?.last.map { (index: index, date: $0.date) }
                }).min(by: { $0.date < $1.date })
            else { break }
            rows[oldest.index].history?.removeLast()
            trimmed = true
        }
        if !trimmed {
            for index in rows.indices where !rows[index].samples.isEmpty {
                rows[index].samples.removeFirst(min(4, rows[index].samples.count))
                trimmed = true
            }
        }
        return trimmed
    }

    func reading(since: Date, now: Date) -> Reading {
        let fresh = rows.filter { $0.observed >= since && $0.observed <= now }
        let visible =
            fresh
            .map { row in
                var row = row
                row.history?.removeAll { $0.date < since }
                row.pendingActions?.removeAll { $0.date < since }
                row.pendingPermissions?.removeAll { $0.date < since }
                if let started = row.started, started < since { row.started = nil }
                if let toolDate = row.toolDate, toolDate < since {
                    row.tool = nil
                    row.toolDate = nil
                }
                return row
            }
            .sorted {
                if $0.stopped != $1.stopped { return !$0.stopped }
                return $0.number < $1.number
            }
        let starts = ([notice].compactMap { $0 } + (priorStarts ?? [])).filter {
            $0.date >= since && $0.date <= now && now.timeIntervalSince($0.date) < Self.noticeLife
        }
        let pending = (launches ?? []).filter {
            !$0.returned && $0.date >= since && $0.date <= now && now.timeIntervalSince($0.date) < Self.launchLife
        }
        return Reading(
            rows: visible, starts: starts, pending: Array(pending.suffix(Self.launchLimit)),
            limited: limitedAt.map { $0 >= since && $0 <= now } ?? false,
            lookupDates: Dictionary(uniqueKeysWithValues: fresh.map { ($0.id, $0.started ?? $0.observed) }))
    }
}

enum SpecialistSnapshot: Sendable {
    case available(SpecialistActivity?)
    case unavailable
}

// Observation continuity is independent of the root report's moving timestamp.
struct SpecialistObservation: Equatable {
    private(set) var snapshot: SpecialistActivity?
    private(set) var since: Date
    private(set) var visible = false

    init(since: Date) { self.since = since }

    mutating func update(_ value: SpecialistActivity?, sinceSession: Date, now: Date) {
        since = max(since, sinceSession)
        if let latest = value?.latest, latest > now {
            since = max(since, Date(timeIntervalSinceReferenceDate: latest.timeIntervalSinceReferenceDate.nextUp))
            snapshot = nil
        } else {
            if value == nil, snapshot != nil { since = max(since, now) }
            snapshot = value
        }
        visible = reading(at: now)?.hasEvidence == true
    }

    mutating func lose(at now: Date) {
        since = max(since, now)
        snapshot = nil
        visible = false
    }

    func reading(at now: Date) -> SpecialistActivity.Reading? {
        snapshot?.reading(since: since, now: now)
    }
}
