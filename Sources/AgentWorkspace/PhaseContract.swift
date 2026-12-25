import Foundation

// The external phase contract from perrness/skills, bundled at one commit. An installed copy is never used.
struct PhaseContract: Sendable {
    static let version = 1
    // Support/refresh-phase-contract.sh prints both values.
    static let revision = "21e3baf3175bc3e4b32753925b8e623ae0554978"
    private static let sha256 = "ecfe1e38c77d9620df36c400e34f8fde030c15e5e304e98c9a85740b11fbec12"

    private static let schemaFile = "schemas/external-result-v1.schema.json"
    private static let files = [
        "SKILL.md", "references/external-phase-v1.md", schemaFile,
        "fixtures/external-v1/plan/completed.result.json", "fixtures/external-v1/repair/disputed.result.json",
        "fixtures/external-v1/re-review/completed.result.json",
    ]

    // Goes in AgentRunRequest.supporting, so the agent can open the contract, its schema and the examples.
    let skill: SkillSnapshot
    // Goes in AgentRunRequest.outputSchema.
    let resultSchema: Data
    private let schema: PhaseResultSchema

    // Call this before starting a run. It fails if the bundled files changed or the schema can't be fully checked.
    static func load(from folder: URL? = nil) throws -> PhaseContract {
        guard
            let folder = folder
                ?? Assets.bundle.resourceURL?.appendingPathComponent("PhaseContract/orchestrate")
        else { throw LaunchError.resources }
        let skill = try SkillSnapshot(
            name: "orchestrate", source: "perrness/skills@\(revision)/orchestrate",
            files: files.map { .init(path: $0, data: try Data(contentsOf: folder.appendingPathComponent($0))) })
        guard skill.sha256 == sha256, let resultSchema = skill.files.first(where: { $0.path == schemaFile })?.data
        else { throw WorkflowError("The bundled phase contract is damaged. Reinstall supermega3000.") }
        return PhaseContract(skill: skill, resultSchema: resultSchema, schema: try PhaseResultSchema(resultSchema))
    }

    // Checks the shape of a result only. The caller still has to compare it with the assignment and the checkout.
    func check(_ payload: AgentRunResult.Payload) throws(PhaseResultProblem) -> UnacceptedPhaseResult {
        guard !payload.data.isEmpty else {
            throw .init(kind: .missing, at: "result", message: "The phase returned no result.")
        }
        let value: PhaseJSON
        do { value = try PhaseJSON.parse(payload.data) } catch {
            throw .init(kind: .malformed, at: "result", message: error.localizedDescription)
        }
        // Checked first, so a newer contract isn't reported as a list of schema problems.
        if let version = value["version"]?.integer, version != Double(Self.version) {
            throw .init(
                kind: .unsupportedVersion, at: "result.version",
                message: "Version \(version.formatted(.number.grouping(.never))) isn’t supported.")
        }
        if let mismatch = schema.mismatch(in: value, at: "result") {
            throw .init(kind: .schemaViolation, at: mismatch.at, message: mismatch.message)
        }
        return UnacceptedPhaseResult(payload)
    }
}

struct PhaseResultProblem: LocalizedError, Equatable {
    enum Kind: String, Sendable {
        case missing, malformed, unsupportedVersion, schemaViolation
    }

    let kind: Kind
    let at: String
    let message: String
    var errorDescription: String? { "\(at): \(message)" }
}

// A result with the right shape. It may still answer another assignment, claim edits that don't exist or lack
// evidence, so it is no basis for accepting a phase.
struct UnacceptedPhaseResult: Equatable, Sendable {
    let payload: AgentRunResult.Payload

    fileprivate init(_ payload: AgentRunResult.Payload) { self.payload = payload }
}
