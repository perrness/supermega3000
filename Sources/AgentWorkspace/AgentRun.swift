import Foundation

// Runs one agent to completion. Problems are part of the result, and cancelling the task stops the run.
// `onEvent` is called in order on the thread that watches the agent. Return quickly, since blocking it
// delays cancellation and timeouts.
protocol AgentRunning: Sendable {
    func run(
        _ request: AgentRunRequest, onEvent: @escaping @Sendable (AgentRunEvent) -> Void
    ) async -> AgentRunResult
}

struct AgentRunRequest: Encodable, Sendable {
    struct ID: Codable, Hashable, Sendable {
        let run: UUID
        let stage: String
        let attempt: UUID
    }

    enum Access: String, Codable, Sendable {
        case readOnly = "read-only"
        case workspaceWrite = "workspace-write"
    }

    // The prompt, schema and skill contents are saved as their own files, so request.json leaves them out.
    // It includes the role's instructions exactly as written, without redaction.
    private enum CodingKeys: CodingKey {
        case id, checkout, role, skill, supporting, provider, model, effort, access, timeout
    }

    let id: ID
    let checkout: LibraryCheckout
    let role: AgentRole
    // Included in the prompt.
    var skill: SkillSnapshot?
    // Copied beside the main skill for the agent to open, but not included in the prompt.
    var supporting: [SkillSnapshot] = []
    let prompt: String
    let provider: Program
    let model: String
    let effort: String
    let access: Access
    // Passed to the provider as is.
    var outputSchema: Data?
    let timeout: TimeInterval
    var store = WorkspaceStore()

    var output: AgentRunOutput { AgentRunOutput(store: store, attempt: id.attempt) }
}

extension AgentRunRequest {
    // Uses the role's own Codex model and effort.
    init(
        id: ID, checkout: LibraryCheckout, role: AgentRole, skill: SkillSnapshot? = nil,
        supporting: [SkillSnapshot] = [], prompt: String, access: Access, outputSchema: Data? = nil,
        timeout: TimeInterval, store: WorkspaceStore = WorkspaceStore()
    ) throws {
        guard let model = role.model, let effort = role.effort else {
            throw WorkflowError("Set model and model_reasoning_effort in the \(role.name) role.")
        }
        self.init(
            id: id, checkout: checkout, role: role, skill: skill, supporting: supporting, prompt: prompt,
            provider: .codex, model: model, effort: effort, access: access, outputSchema: outputSchema,
            timeout: timeout, store: store)
    }
}

// A skill's files as they were when captured. Later edits in the Library don't affect a run.
struct SkillSnapshot: Encodable, Equatable, Sendable {
    struct File: Encodable, Equatable, Sendable {
        private enum CodingKeys: CodingKey {
            case path, sha256
        }

        let path: String
        let data: Data
        let sha256: String

        init(path: String, data: Data) {
            self.path = path
            self.data = data
            sha256 = WorkflowText.hash(data)
        }
    }

    private enum CodingKeys: CodingKey {
        case name, source, sha256, files
    }

    let name: String
    let source: String
    let files: [File]
    let instructions: String
    let sha256: String

    init(name: String, source: String, files: [File]) throws {
        let files = files.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        guard let main = files.first(where: { $0.path == "SKILL.md" }),
            let instructions = String(data: main.data, encoding: .utf8)
        else { throw WorkflowError("\(name) needs a UTF-8 SKILL.md file.") }
        self.name = name
        self.source = source
        self.files = files
        self.instructions = instructions
        // Paths can't contain line breaks, so this lists each file unambiguously.
        sha256 = WorkflowText.hash(Data(files.map { "\($0.sha256)  \($0.path)\n" }.joined().utf8))
    }
}

struct AgentRunEvent: Codable, Equatable, Sendable {
    enum Source: String, Codable, Sendable {
        case runner, providerStream, providerRecord
    }

    struct Configuration: Codable, Equatable, Sendable {
        let executable: String
        let version: String
        let directory: String
        let model: String
        let effort: String
        let access: AgentRunRequest.Access
    }

    // Command output and reasoning text are left out.
    struct Activity: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable {
            case message, reasoning, command, fileChange, tool, webSearch, plan
        }

        enum Phase: String, Codable, Sendable {
            case started, updated, completed
        }

        let item: String
        let kind: Kind
        let phase: Phase
        var text: String?
        var status: String?
    }

    enum Kind: Codable, Equatable, Sendable {
        case prepared(configuration: Configuration)
        case launched(pid: Int32, startedAt: Date)
        case session(id: String)
        case settingsConfirmed
        case turnStarted
        case activity(activity: Activity)
        case notice(message: String)
        case gap(reason: String)
        case stopping(reason: String)
        case turnEnded(problem: String?)
        case unrecognized(type: String)

        func mapText(_ transform: (String) -> String) -> Self {
            switch self {
            case .launched, .settingsConfirmed, .turnStarted: return self
            case .prepared(let settings):
                return .prepared(
                    configuration: Configuration(
                        executable: transform(settings.executable), version: transform(settings.version),
                        directory: transform(settings.directory), model: transform(settings.model),
                        effort: transform(settings.effort), access: settings.access))
            case .session(let id): return .session(id: transform(id))
            case .activity(let activity):
                return .activity(
                    activity: Activity(
                        item: transform(activity.item), kind: activity.kind, phase: activity.phase,
                        text: activity.text.map(transform), status: activity.status.map(transform)))
            case .notice(let message): return .notice(message: transform(message))
            case .gap(let reason): return .gap(reason: transform(reason))
            case .stopping(let reason): return .stopping(reason: transform(reason))
            case .turnEnded(let problem): return .turnEnded(problem: problem.map(transform))
            case .unrecognized(let type): return .unrecognized(type: transform(type))
            }
        }
    }

    let id: AgentRunRequest.ID
    let sequence: Int
    let time: Date
    let source: Source
    let kind: Kind
}

struct AgentRunResult: Encodable, Equatable, Sendable {
    // The exact bytes the agent returned. They aren't redacted, parsed or checked against any contract.
    struct Payload: Encodable, Equatable, Sendable {
        private enum CodingKeys: CodingKey {
            case sha256
        }

        let data: Data
        let sha256: String

        init(_ data: Data) {
            self.data = data
            sha256 = WorkflowText.hash(data)
        }
    }

    struct Failure: Encodable, Equatable, Sendable {
        enum Kind: String, Encodable, Sendable {
            case invalidRequest, missingExecutable, unsupported, checkoutBusy, launch
            case settingsMismatch, settingsUnconfirmed, modelRerouted
            case provider, exit, stream, output
        }

        let kind: Kind
        let message: String
    }

    enum Outcome: Encodable, Equatable, Sendable {
        // The provider completed the turn and returned a payload. This says nothing about its content.
        case finished(payload: Payload)
        case failed(failure: Failure)
        case cancelled
        case timedOut
    }

    enum Cleanup: Encodable, Equatable, Sendable {
        case notStarted
        case complete
        case unproven(reason: String)
    }

    let id: AgentRunRequest.ID
    let outcome: Outcome
    let processStarted: Bool
    var exitCode: Int32?
    var session: String?
    let cleanup: Cleanup
    var gaps: [String] = []
    var lastMessage: String?
    var artifacts: [String] = []
}
