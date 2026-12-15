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
    let description: JiraText?
    let criteria: JiraText?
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

// Keep Review's plain-text representation independent of display formatting.
struct JiraText: Decodable, Sendable {
    let value: String?
    let blocks: [IssueBlock]

    init(_ plain: String) {
        let trimmed = plain.trimmingCharacters(in: .whitespacesAndNewlines)
        value = trimmed.isEmpty ? nil : trimmed
        blocks = IssueBlock.markdown(plain)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let plain = try? container.decode(String.self) {
            self = JiraText(plain)
        } else if let doc = try? container.decode(Node.self), doc.type == "doc" {
            let text = doc.render().trimmingCharacters(in: .whitespacesAndNewlines)
            value = text.isEmpty ? nil : text
            blocks = doc.blocks()
        } else {
            value = nil
            blocks = []
        }
    }

    private struct Node: Decodable {
        struct Attributes: Decodable {
            let text: String?
            let shortName: String?
            let state: String?
            let level: Int?
            let order: Int?
            let language: String?
            let url: String?
            let href: String?
            let title: String?
            let alt: String?
            let timestamp: String?
        }

        struct Mark: Decodable {
            let type: String
            let attrs: Attributes?
        }

        let type: String
        let text: String?
        let attrs: Attributes?
        let marks: [Mark]?
        let content: [Node]?

        init(from decoder: Decoder) throws {
            enum Key: CodingKey { case type, text, attrs, marks, content }
            let fields = try decoder.container(keyedBy: Key.self)
            type = try fields.decode(String.self, forKey: .type)
            text = try fields.decodeIfPresent(String.self, forKey: .text)
            content = try fields.decodeIfPresent([Node].self, forKey: .content)
            // Unknown formatting on one node must not hide the rest of the issue.
            attrs = try? fields.decode(Attributes.self, forKey: .attrs)
            marks = try? fields.decode([Mark].self, forKey: .marks)
        }

        // ADF text nodes are literal, even if they contain Markdown punctuation.
        func inline(depth: Int) -> AttributedString {
            guard depth < 32 else { return AttributedString("[nested content omitted]") }
            if let content {
                var text = AttributedString()
                for (index, child) in content.enumerated() {
                    if index > 0, child.type == "paragraph" { text += AttributedString("\n") }
                    text += child.inline(depth: depth + 1)
                }
                return text
            }
            var span = AttributedString(render(depth: depth))
            if type == "date", let timestamp = attrs?.timestamp, let milliseconds = Int64(timestamp) {
                let date = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
                span = AttributedString(date.formatted(.iso8601.year().month().day()))
            }
            if type == "media" || type == "mediaInline", let alt = attrs?.alt, !alt.isEmpty {
                span = AttributedString("[Image: \(alt)]")
            }
            if ["inlineCard", "blockCard", "embedCard"].contains(type),
                let url = IssueBlock.webLink(attrs?.url.flatMap { URL(string: $0) })
            {
                span = AttributedString(url.absoluteString)
                span.link = url
            }
            var style: InlinePresentationIntent = []
            for mark in marks ?? [] {
                switch mark.type {
                case "strong": style.insert(.stronglyEmphasized)
                case "em": style.insert(.emphasized)
                case "code": style.insert(.code)
                case "strike": style.insert(.strikethrough)
                case "link": span.link = IssueBlock.webLink(mark.attrs?.href.flatMap { URL(string: $0) })
                default: continue
                }
            }
            if !style.isEmpty { span.inlinePresentationIntent = style }
            return span
        }

        func blocks(depth: Int = 0) -> [IssueBlock] {
            guard depth < 32 else {
                return [IssueBlock(content: .paragraph(AttributedString("[nested content omitted]")))]
            }
            let children = content ?? []
            switch type {
            case "heading":
                return [IssueBlock(content: .heading(attrs?.level ?? 2, inline(depth: depth)))]
            case "codeBlock":
                return [IssueBlock(content: .code(render(depth: depth), language: attrs?.language))]
            case "rule":
                return [IssueBlock(content: .divider)]
            case "bulletList", "orderedList", "taskList":
                let start = min(max(attrs?.order ?? 1, 1), Int.max - children.count)
                return children.enumerated().flatMap { index, item in
                    var list = item.blocks(depth: depth + 1)
                    for i in list.indices { list[i].depth += 1 }
                    if !list.isEmpty, list[0].marker == nil {
                        list[0].marker = type == "orderedList" ? .number(start + index) : .bullet
                    }
                    return list
                }
            case "taskItem":
                return [
                    IssueBlock(
                        content: .paragraph(inline(depth: depth)), marker: .task(checked: attrs?.state == "DONE"))
                ]
            case "blockquote", "panel":
                var blocks = children.flatMap { $0.blocks(depth: depth + 1) }
                for i in blocks.indices { blocks[i].quoted = true }
                return blocks
            case "expand", "nestedExpand":
                var blocks = children.flatMap { $0.blocks(depth: depth + 1) }
                if let title = attrs?.title, !title.isEmpty {
                    blocks.insert(IssueBlock(content: .heading(3, AttributedString(title))), at: 0)
                }
                return blocks
            case "table":
                let rows = children.map { row in (row.content ?? []).map { $0.inline(depth: depth + 2) } }
                let header = children.first?.content?.first?.type == "tableHeader"
                return [IssueBlock(content: .table(rows, header: header))]
            default:
                if type != "paragraph", !children.isEmpty {
                    return children.flatMap { $0.blocks(depth: depth + 1) }
                }
                let text = inline(depth: depth)
                return text.characters.isEmpty ? [] : [IssueBlock(content: .paragraph(text))]
            }
        }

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
