import Darwin
import Foundation

enum ObservationMode: String, Sendable {
    case off, hooks, terminal, unsupported, unavailable
}

struct AgentActivityStore: Sendable {
    static let route = "AGENT_WORKSPACE_SESSION"
    static let configuration = "AGENT_WORKSPACE_HOOKS"
    private static let record = "signal.json"
    private static let recordLimit = 48 * 1024
    private static let specialists = "specialists.json"
    private static let locations = "locations.json"
    private static let gap = "interrupted"
    private static let copilotProgress = ["userPromptTransformed", "postToolUse", "postToolUseFailure"]
    private static let codexTool = "codex-tool"
    // Allow a burst of 24 snapshot writes to drain. Hook waits and the 250 ms
    // input budget leave time for startup and publication before the provider's one-second timeout.
    private static let specialistLockWait: DispatchTimeInterval = .milliseconds(500)
    private static let rootLockWait: DispatchTimeInterval = .milliseconds(550)
    private static let retirementLockWait: DispatchTimeInterval = .milliseconds(600)
    private let support: WorkspaceStore
    let helper: URL?

    init(support: WorkspaceStore, helper: URL? = Bundle.main.executableURL) {
        self.support = support
        self.helper = helper
    }

    static func supports(_ program: Program, executable: String, environment: [String: String]) -> Bool {
        guard program != .shell else { return false }
        func probe(_ option: String) -> String? {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = [option]
            process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
            process.environment = environment
            guard let output = try? CommandOutput(process, timeout: 2, limit: 128 * 1024), output.status == 0 else {
                return nil
            }
            return String(data: output.stdout, encoding: .utf8)
        }

        // The flags predate some hook schemas. Stay within the release families investigated for this integration.
        guard let version = probe("--version")?.split(whereSeparator: \.isNewline).first,
            let help = probe("--help")
        else { return false }
        let flags = help.split(whereSeparator: \.isWhitespace)
        if program == .copilot {
            guard let match = version.wholeMatch(of: /GitHub Copilot CLI (1\.[0-9]+\.[0-9]+)\.?/) else { return false }
            return match.1.compare("1.0.126", options: .numeric) != .orderedAscending && flags.contains("--plugin-dir")
        }
        guard let match = version.wholeMatch(of: /codex-cli (0\.[0-9]+\.[0-9]+)/) else { return false }
        return match.1.compare("0.177.4", options: .numeric) != .orderedAscending
            && flags.contains("--no-daemon") && flags.contains("--config")
    }

    private enum CopilotPlugin: CaseIterable {
        case lifecycle, progress, original
    }

    private static func copilotPlugin(
        _ executable: String, id: UUID, version: CopilotPlugin = .lifecycle
    ) throws -> [String: Data] {
        var hooks: [String: [[String: Any]]] = [:]
        var events = [
            "sessionStart", "userPromptSubmitted", "notification", "agentStop", "errorOccurred", "sessionEnd",
        ]
        // Only observe results. A failing Copilot preToolUse command can deny a tool call.
        if version != .original { events += copilotProgress }
        if version == .lifecycle { events += ["subagentStart", "subagentStop"] }
        for event in events {
            var command: [String: Any] = [
                "type": "command", "exec": executable, "args": ["--agent-workspace-hook", event], "timeoutSec": 1,
                "env": [route: id.uuidString],
            ]
            if event == "notification" { command["matcher"] = "permission_prompt|elicitation_dialog" }
            hooks[event] = [command]
        }
        let manifest = #"{"name":"agent-workspace-activity","version":"1.0.0","hooks":"hooks.json"}"#
        return [
            "plugin.json": Data(manifest.utf8),
            "hooks.json": try JSONSerialization.data(
                withJSONObject: ["version": 1, "hooks": hooks], options: [.sortedKeys, .withoutEscapingSlashes]),
        ]
    }

    private static func codexFlags(_ executable: String) throws -> String {
        // This command crosses both TOML and a provider-selected shell. Never quote a checkout or event value.
        guard executable.wholeMatch(of: /[a-zA-Z0-9_ .+()\/-]+/) != nil else { throw LaunchError.observation }
        let events = [
            "SessionStart", "UserPromptSubmit", "PreModelRequest", "PostModelRequest", "PreToolUse", "PostToolUse",
            "PermissionRequest", "Stop", "Interrupt", "SubagentStart", "SubagentStop",
        ]
        let entries = events.map { event in
            let hook =
                switch event {
                case "PreToolUse", "PostToolUse": codexTool
                case "SubagentStart", "SubagentStop": "codex-specialist"
                default: "codex"
                }
            let command = "exec '\(executable)' --agent-workspace-hook \(hook)"
            return "\(event)=[{hooks=[{type=\"command\",command=\"\(command)\",timeout=1,async=true}]}]"
        }
        return "hooks={" + entries.joined(separator: ",") + "}"
    }

    private func directory(_ id: UUID, create: Bool) throws -> WorkflowDirectory {
        guard let root = try support.directory("Activity-v1", create: create),
            let folder = try root.child(id.uuidString, create: create), !create || folder.created
        else { throw LaunchError.observation }
        return folder
    }

    func prepare(id: UUID, program: Program, now: Date = Date()) throws -> String {
        guard program != .shell, let executable = helper?.path, executable.hasPrefix("/")
        else { throw LaunchError.observation }
        let flags = try program == .codex ? Self.codexFlags(executable) : nil
        let plugin = try program == .copilot ? Self.copilotPlugin(executable, id: id) : [:]
        let folder = try directory(id, create: true)
        let state = AgentActivity(id: id, program: program, now: now)
        for (name, data) in plugin {
            guard try folder.publish(data, as: name) else { throw LaunchError.observation }
        }
        guard try folder.publish(WorkflowText.encode(state), as: Self.record) else { throw LaunchError.observation }
        return flags ?? folder.path
    }

    private func read(_ folder: WorkflowDirectory, id: UUID) throws -> AgentActivity {
        guard let data = try folder.read(Self.record, limit: Self.recordLimit),
            let state = try? JSONDecoder().decode(AgentActivity.self, from: data),
            state.id == id, state.valid, try WorkflowText.encode(state) == data
        else { throw LaunchError.observation }
        return state
    }

    func read(_ session: WorkspaceSession) throws -> AgentActivity {
        guard session.observation == .hooks else { throw LaunchError.observation }
        return try read(id: session.id, program: session.program)
    }

    func read(id: UUID, program: Program) throws -> AgentActivity {
        try snapshot(id: id, program: program).root
    }

    func snapshot(id: UUID, program: Program, now: Date = Date()) throws -> AgentActivitySnapshot {
        let folder = try directory(id, create: false)
        let state = try read(folder, id: id)
        guard state.program == program, try folder.read(Self.gap, limit: 1) == nil
        else { throw LaunchError.observation }
        let result: SpecialistSnapshot
        do {
            result = .available(try readSpecialists(folder, root: state))
        } catch {
            result = .unavailable
        }
        let locations =
            state.acceptsLocation(turn: nil) ? (try? readLocations(folder, root: state))?.confirmedEntries : nil
        let verified = locations.flatMap { entries in entries.allSatisfy { $0.date <= now } ? entries : nil }
        return AgentActivitySnapshot(root: state, specialistSnapshot: result, locations: verified ?? [])
    }

    private func readSpecialists(
        _ folder: WorkflowDirectory, root: AgentActivity, retiring: Bool = false
    ) throws -> SpecialistActivity? {
        guard let session = retiring ? root.last?.session : root.specialistSession,
            let data = try folder.read(Self.specialists, limit: SpecialistActivity.fileLimit)
        else { return nil }
        guard let state = try? JSONDecoder().decode(SpecialistActivity.self, from: data),
            state.id == root.id, state.program == root.program, state.session == session,
            state.valid(since: root.created), try WorkflowText.encode(state) == data
        else { throw LaunchError.observation }
        return state
    }

    private func readLocations(
        _ folder: WorkflowDirectory, root: AgentActivity
    ) throws -> HookLocations? {
        guard let session = root.last?.session,
            let bytes = try folder.read(Self.locations, limit: HookLocations.fileLimit)
        else { return nil }
        let earliest = root.created.addingTimeInterval(root.program == .copilot ? -0.001 : 0)
        guard let state = try? JSONDecoder().decode(HookLocations.self, from: bytes),
            state.id == root.id, state.session == session, state.valid(since: earliest),
            try WorkflowText.encode(state) == bytes
        else { throw LaunchError.observation }
        return state
    }

    private func updateLocations(_ folder: WorkflowDirectory, root: AgentActivity, entry: HookLocation) throws {
        guard let session = root.specialistSession else { return }
        let previous = try readLocations(folder, root: root)
        var state = previous ?? HookLocations(id: root.id, session: session)
        state.insert(entry)
        guard previous != state else { return }
        let encoded = try WorkflowText.encode(state)
        guard encoded.count <= HookLocations.fileLimit else { return }
        _ = try folder.publish(encoded, as: Self.locations, replace: previous != nil)
    }

    private func receiveSpecialist(id: UUID, event: SpecialistEvent, hook: String, data: Data) {
        guard let folder = try? directory(id, create: false) else { return }
        // Specialist samples are advisory. Losing one never invalidates the root signal.
        try? folder.locked(until: .now() + Self.specialistLockWait) {
            guard try folder.read(Self.gap, limit: 1) == nil else { return }
            let root = try read(folder, id: id)
            let earliest = root.created.addingTimeInterval(event.program == .copilot ? -0.001 : 0)
            guard root.program == event.program, root.specialistSession == event.session, event.date >= earliest
            else { return }
            var accepted = false
            let published = try updateSpecialists(folder, root: root) { accepted = $0.receive(event) }
            guard published, accepted, event.kind == .progress, let key = event.key,
                root.acceptsLocation(turn: event.turn),
                let location = HookLocation.tool(
                    data, program: event.program, hook: hook, date: event.date,
                    sample: WorkflowText.hash(
                        Data(
                            (key + (event.action?.call ?? event.sample ?? String(event.date.timeIntervalSince1970)))
                                .utf8)))
            else { return }
            try? updateLocations(folder, root: root, entry: location)
        }
    }

    @discardableResult
    private func updateSpecialists(
        _ folder: WorkflowDirectory, root: AgentActivity, change: (inout SpecialistActivity) -> Void
    ) throws -> Bool {
        guard let session = root.specialistSession else { return false }
        let previous = try readSpecialists(folder, root: root)
        var state = previous ?? SpecialistActivity(id: root.id, program: root.program, session: session)
        change(&state)
        // The previous canonical value was validated above. Reducers accept only
        // normalized events and preserve its invariants.
        guard state != previous else { return false }
        var encoded = try WorkflowText.encode(state)
        while encoded.count > SpecialistActivity.fileLimit, state.trimSupplementalEvidence() {
            encoded = try WorkflowText.encode(state)
        }
        guard encoded.count <= SpecialistActivity.fileLimit else { return false }
        return try folder.publish(encoded, as: Self.specialists, replace: previous != nil)
    }

    func receive(id: UUID, hook command: String, data: Data, now: Date) {
        let launch: SpecialistLaunch?
        switch SpecialistEvent.classify(data, command: command, now: now) {
        case .specialist(let event):
            receiveSpecialist(id: id, event: event, hook: command, data: data)
            return
        case .ignore: return
        case .root(let request): launch = request
        }
        let hook = command == Self.codexTool ? "codex" : command
        guard let folder = try? directory(id, create: false) else { return }
        do {
            // Background requests and stops can arrive together. Never depend on a running UI to serialize them.
            try folder.locked(until: .now() + Self.rootLockWait) {
                guard try folder.read(Self.gap, limit: 1) == nil else { return }
                var state = try read(folder, id: id)
                let previous = state
                state.receive(data, hook: hook, now: now)
                let changed = state != previous
                let published: Bool
                if changed {
                    let bytes = try WorkflowText.encode(state)
                    guard bytes.count <= Self.recordLimit else { throw LaunchError.observation }
                    published = try folder.publish(bytes, as: Self.record, replace: true)
                } else {
                    published = true
                }
                if published, changed || state.mayHaveUntrackedToolReturn,
                    let event = state.locationEvent(data, hook: hook, previous: previous)
                {
                    let date = event.milliseconds.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? now
                    let earliest = state.created.addingTimeInterval(state.program == .copilot ? -0.001 : 0)
                    let token = event.tool ?? String(event.milliseconds ?? 0)
                    let sample = WorkflowText.hash(Data(((event.turn ?? event.session) + token).utf8))
                    if date >= earliest,
                        let location = HookLocation.tool(
                            data, program: state.program, hook: hook, date: date, sample: sample)
                    {
                        try? updateLocations(folder, root: state, entry: location)
                    }
                }
                // A parallel tool can finish after the parent's next call. Its own
                // matching return still clears the request in the specialist panel.
                if let launch, state.program == .codex, state.specialistSession == launch.session,
                    launch.date >= state.created,
                    launch.returned || (state != previous && state.last?.turn == launch.turn && state.problem == nil)
                {
                    _ = try? updateSpecialists(folder, root: state) { $0.receive(launch) }
                }
            }
        } catch {
            // A lost concurrent update is a gap, not permission to display an older signal as current.
            guard let state = try? read(folder, id: id), (state.program == .codex) == (hook == "codex") else { return }
            _ = try? folder.publish(Data(), as: Self.gap)
        }
    }

    func retire(_ session: WorkspaceSession) {
        guard session.observation == .hooks else { return }
        retire(id: session.id, program: session.program)
    }

    func retire(id: UUID, program: Program) {
        guard let folder = try? directory(id, create: false) else { return }
        try? folder.locked(until: .now() + Self.retirementLockWait) {
            let state = try read(folder, id: id)
            guard state.program == program else { return }
            if state.program == .copilot, let executable = helper?.path {
                let hooks = try folder.read("hooks.json", limit: 64 * 1024)
                for version in CopilotPlugin.allCases {
                    let plugin = try Self.copilotPlugin(executable, id: id, version: version)
                    guard hooks == plugin["hooks.json"] else { continue }
                    for (name, expected) in plugin { try folder.remove(name, matching: expected) }
                    break
                }
            }
            if let locations = try? readLocations(folder, root: state) {
                try? folder.remove(Self.locations, matching: WorkflowText.encode(locations))
            }
            if let specialists = try? readSpecialists(folder, root: state, retiring: true) {
                try? folder.remove(Self.specialists, matching: WorkflowText.encode(specialists))
            }
            if try folder.read(Self.gap, limit: 1) != nil { try folder.remove(Self.gap, matching: Data()) }
            try folder.remove(Self.record, matching: WorkflowText.encode(state))
            rmdir(folder.path)
        }
    }

    static func runHook(_ hook: String) {
        guard isatty(STDIN_FILENO) == 0, let value = getenv(Self.route), let route = String(validatingCString: value),
            let id = UUID(uuidString: route), id.uuidString == route
        else { return }
        let now = Date()
        let input = readInput() ?? Data()
        Self(support: WorkspaceStore()).receive(id: id, hook: hook, data: input, now: now)
    }

    private static func readInput() -> Data? {
        let deadline = DispatchTime.now() + .milliseconds(250)
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while data.count <= AgentEvent.limit {
            let now = DispatchTime.now()
            guard now < deadline else { return nil }
            let remaining = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000
            guard poll(&descriptor, 1, Int32(remaining)) > 0 else { return nil }
            let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
            guard count >= 0 else { return nil }
            if count == 0 { return data }
            data.append(buffer, count: count)
        }
        return nil
    }
}
