import Foundation

struct JiraIssue: Identifiable, Sendable {
    let id: WorkspaceTask
    let number: UInt64
    let key: String
    let summary: String
    let status: String
    let project: JiraProject?

    func matches(search: String, status filter: String?) -> Bool {
        (filter == nil || filter == status)
            && (search.isEmpty || key.localizedStandardContains(search) || summary.localizedStandardContains(search))
    }
}

struct JiraProject: Equatable, Sendable {
    struct Reference: Identifiable, Decodable, Equatable, Sendable {
        let id: UInt64
        let name: String

        init(from decoder: Decoder) throws {
            enum Key: CodingKey { case id, name, key }
            let fields = try decoder.container(keyedBy: Key.self)
            let raw = try fields.decode(String.self, forKey: .id)
            guard let number = UInt64(raw), number > 0, String(number) == raw else { throw JiraError.invalidResponse }
            id = number
            name =
                try fields.decodeIfPresent(String.self, forKey: .name)
                ?? fields.decodeIfPresent(String.self, forKey: .key) ?? raw
        }
    }

    let cloudID: UUID
    let project: Reference
    let components: [Reference]
}

struct JiraAssignments: Sendable {
    let issues: [JiraIssue]
    let criteria: CriteriaField
}

enum CriteriaField: Equatable, Sendable {
    case mapped(String)
    case unmapped
    case ambiguous
    case unavailable

    var explanation: String {
        switch self {
        case .mapped: "The mapped field is empty, unavailable or not text."
        case .unmapped: "No matching custom field is visible."
        case .ambiguous: "Multiple fields match. Reconnect with the exact field ID."
        case .unavailable: "Could not verify the custom field mapping."
        }
    }
}

struct JiraDetails: Sendable {
    let version = UUID()
    let description: String?
    let criteria: String?
}

struct JiraComment: Identifiable, Decodable, Sendable {
    struct Author: Decodable, Sendable {
        let displayName: String?
    }

    let id: String
    let author: Author?
    let created: String?
    let body: JiraText?
}

struct JiraCommentPage: Sendable {
    let comments: [JiraComment]
    let nextStart: Int?
}

// Only text and structure cross this boundary. Never interpret marks, URLs, HTML or media.
struct JiraText: Decodable, Sendable {
    let value: String?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text: String
        if let plain = try? container.decode(String.self) {
            text = plain
        } else if let doc = try? container.decode(Node.self), doc.type == "doc" {
            text = doc.render()
        } else {
            value = nil
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        value = trimmed.isEmpty ? nil : trimmed
    }

    private struct Node: Decodable {
        struct Attributes: Decodable {
            let text: String?
            let shortName: String?
            let state: String?
        }

        let type: String
        let text: String?
        let attrs: Attributes?
        let content: [Node]?

        func render(depth: Int = 0) -> String {
            guard depth < 32 else { return "[nested content omitted]" }
            switch type {
            case "text": return text ?? ""
            case "hardBreak": return "\n"
            case "mention", "status", "emoji": return attrs?.text ?? attrs?.shortName ?? ""
            case "inlineCard", "blockCard", "embedCard": return "[link]"
            case "media", "mediaInline": return "[media]"
            case "rule": return "---"
            default: break
            }
            let children = (content ?? []).map { $0.render(depth: depth + 1) }
            switch type {
            case "doc": return children.joined(separator: "\n\n")
            case "heading", "paragraph", "codeBlock": return children.joined()
            case "bulletList": return children.map { "- " + $0 }.joined(separator: "\n")
            case "orderedList":
                return children.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
            case "taskItem": return (attrs?.state == "DONE" ? "[x] " : "[ ] ") + children.joined()
            case "tableRow": return children.joined(separator: " | ")
            default: return children.joined(separator: "\n")
            }
        }
    }
}
