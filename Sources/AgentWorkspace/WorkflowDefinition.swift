import CryptoKit
import Foundation
import Yams

struct WorkflowError: LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }

    static let changed = WorkflowError("The saved workflow changed. Preserve your edits and reload before continuing.")
    static let damaged = WorkflowError("Invalid or damaged workflow record. Inspect the saved files before continuing.")
}

enum WorkflowText {
    static let sourceLimit = 32 * 1024
    static let resultLimit = 64 * 1024
    static let promptLimit = 640 * 1024

    static func check(_ text: String, limit: Int, field: String, allowEmpty: Bool = false) throws {
        guard text.utf8.count <= limit else { throw WorkflowError("\(field) exceeds \(limit) UTF-8 bytes.") }
        guard allowEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorkflowError("\(field) is empty.")
        }
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0...8, 11, 12, 14...31, 127...159, 0x202A...0x202E, 0x2066...0x2069:
                throw WorkflowError("\(field) contains unsupported control characters.")
            default: break
            }
        }
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}

enum WorkflowStep: String, CaseIterable, Sendable {
    case investigate, design, plan, implement, verify, review

    var title: String { rawValue.capitalized }

    var template: String {
        switch self {
        case .design: "architecture"
        case .review: "code-review"
        default: rawValue
        }
    }
}

struct WorkflowStage: Identifiable, Codable, Equatable, Sendable {
    enum Session: String, Codable {
        case choice, reuse, new

        var advice: String {
            switch self {
            case .choice: "Choose any session"
            case .reuse: "Prefer an existing session"
            case .new: "Prefer a new session"
            }
        }
    }

    let id: String
    let goal: String
    let prompt: String
    let template: String
    let inputs: [String]
    let outputs: [String]
    let criteria: String
    let approval: Bool
    let session: Session
    let model: String?
    let effort: String?
}

struct WorkflowDefinition: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let title: String
    let source: String
    let stages: [WorkflowStage]

    static func validName(_ name: String) -> Bool {
        name.wholeMatch(of: /[a-z][a-z0-9-]{0,47}/) != nil
    }

    static func validPrompt(_ file: String) -> Bool {
        file.hasSuffix(".md") && validName(String(file.dropLast(3)))
    }

    init(source: String, yaml: String, readPrompt: (String) throws -> String) throws {
        let root = try Fields(Self.compose(yaml), keys: ["id", "title", "stages"])
        self.source = source
        id = try root.text("id")
        title = try root.text("title")
        let nodes = try root.list("stages")
        guard (1...12).contains(nodes.count) else { throw WorkflowError("Specify 1 to 12 ordered stages.") }
        stages = try nodes.map { node in
            let fields = try Fields(
                node,
                keys: [
                    "id", "goal", "prompt", "inputs", "outputs", "criteria", "approval", "session", "model", "effort",
                ])
            let id = try fields.text("id")
            let file = try fields.text("prompt")
            guard Self.validPrompt(file) else { throw WorkflowError("Use a prompt filename like plan.md in \(id).") }
            guard let session = try WorkflowStage.Session(rawValue: fields.text("session")) else {
                throw WorkflowError("Stage \(id): session must be choice, reuse or new.")
            }
            guard let flag = fields.values["approval"]?.scalar, flag.style == .plain,
                let approval = Bool(flag.string)
            else { throw WorkflowError("Stage \(id): set approval to true or false.") }
            return try WorkflowStage(
                id: id, goal: fields.text("goal"), prompt: file, template: readPrompt(file),
                inputs: fields.names("inputs"), outputs: fields.names("outputs"), criteria: fields.text("criteria"),
                approval: approval, session: session, model: fields.optional("model"), effort: fields.optional("effort")
            )
        }
        try validate()
    }

    func validate() throws {
        guard Self.validName(id) else { throw WorkflowError("Use a lowercase workflow ID such as my-workflow.") }
        try WorkflowText.check(title, limit: 160, field: "Title")
        guard (1...12).contains(stages.count) else { throw WorkflowError("Specify 1 to 12 ordered stages.") }
        var seen = Set<String>()
        var available = Set<String>()
        for stage in stages {
            guard Self.validName(stage.id), seen.insert(stage.id).inserted else {
                throw WorkflowError("Invalid or duplicate stage ID: \(stage.id).")
            }
            guard Self.validPrompt(stage.prompt) else { throw WorkflowError("Invalid prompt in \(stage.id).") }
            try WorkflowText.check(stage.template, limit: WorkflowText.sourceLimit, field: stage.prompt)
            try WorkflowText.check(stage.goal, limit: 512, field: "Goal in \(stage.id)")
            try WorkflowText.check(stage.criteria, limit: 1024, field: "Criteria in \(stage.id)")
            for preference in [stage.model, stage.effort].compactMap({ $0 }) {
                try WorkflowText.check(preference, limit: 128, field: "Preference in \(stage.id)")
            }
            guard stage.inputs.count <= 4, Set(stage.inputs).count == stage.inputs.count,
                (1...4).contains(stage.outputs.count)
            else { throw WorkflowError("Stage \(stage.id) needs 0-4 distinct inputs and 1-4 outputs.") }
            for input in stage.inputs where !available.contains(input) {
                throw WorkflowError("Stage \(stage.id) needs \(input) from an earlier stage.")
            }
            for name in stage.outputs {
                guard Self.validName(name), available.insert(name).inserted else {
                    throw WorkflowError("Invalid or duplicate output \(name) in \(stage.id). Use names like plan.")
                }
            }
        }
    }

    private static func compose(_ yaml: String) throws -> Node {
        try WorkflowText.check(yaml, limit: WorkflowText.sourceLimit, field: "YAML")
        // Yams resolves aliases and recursively constructs collections before returning the first node.
        let scalars = yaml.unicodeScalars
        guard !scalars.contains(where: { $0 == "!" || $0 == "&" || $0 == "*" }) else {
            throw WorkflowError("No tags, anchors or aliases. Move !, & and * to the Markdown template.")
        }
        guard !scalars.contains("\t"), !scalars.contains("\u{2028}"), !scalars.contains("\u{2029}"),
            scalars.filter({ $0 == "[" || $0 == "{" }).count <= 32,
            scalars.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).allSatisfy({ line in
                line.prefix(while: { $0 == " " }).count <= 16
                    && line.filter({ $0 == "-" || $0 == ":" || $0 == "?" }).count <= 16
            })
        else { throw WorkflowError("Simplify the YAML nesting and use spaces, not tabs.") }
        do {
            if let root = try Yams.compose(yaml: yaml, .basic, .default, .utf8) { return root }
        } catch YamlError.duplicatedKeysInMapping(_, let context) {
            throw WorkflowError("Duplicate YAML key at \(context.mark).")
        } catch YamlError.scanner(_, let problem, let mark, _), YamlError.parser(_, let problem, let mark, _),
            YamlError.composer(_, let problem, let mark, _)
        {
            throw WorkflowError("YAML at \(mark): \(problem)")
        } catch {
            throw WorkflowError("Invalid YAML. Check encoding and indentation.")
        }
        throw WorkflowError("Specify a workflow mapping.")
    }

    private struct Fields {
        var values: [String: Node] = [:]
        let line: Int

        init(_ node: Node, keys: Set<String>) throws {
            line = node.mark?.line ?? 1
            guard let mapping = node.mapping else { throw WorkflowError("Expected a mapping at line \(line).") }
            for (key, value) in mapping {
                guard let name = key.scalar?.string, keys.contains(name), values[name] == nil else {
                    throw WorkflowError("Unknown or duplicate field at line \(key.mark?.line ?? line).")
                }
                values[name] = value
            }
        }

        func text(_ name: String) throws -> String {
            guard let text = values[name]?.scalar?.string else {
                throw WorkflowError("Specify \(name) as text in the mapping at line \(line).")
            }
            return text
        }

        func optional(_ name: String) throws -> String? {
            try values[name] == nil ? nil : text(name)
        }

        func list(_ name: String) throws -> Node.Sequence {
            guard let list = values[name]?.sequence else {
                throw WorkflowError("Specify \(name) as a list in the mapping at line \(line).")
            }
            return list
        }

        func names(_ name: String) throws -> [String] {
            try list(name).map { node in
                guard let value = node.scalar?.string else {
                    throw WorkflowError("Use names in \(name) at line \(line).")
                }
                return value
            }
        }
    }
}
