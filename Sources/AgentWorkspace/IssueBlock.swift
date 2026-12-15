import Foundation

// Native display data only. Workflow and Review never use the rendered document as input.
struct IssueBlock: Equatable, Sendable {
    enum Content: Equatable, Sendable {
        case paragraph(AttributedString)
        case heading(Int, AttributedString)
        case code(String, language: String?)
        case divider
        case table([[AttributedString]], header: Bool)
    }

    enum Marker: Equatable, Sendable {
        case bullet
        case number(Int)
        case task(checked: Bool)
    }

    var content: Content
    var marker: Marker?
    var depth = 0
    var quoted = false

    static func webLink(_ url: URL?) -> URL? {
        guard let url, ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
            url.host?.isEmpty == false, url.user == nil, url.password == nil
        else { return nil }
        return url
    }

    static func markdown(_ source: String) -> [IssueBlock] {
        guard !source.allSatisfy(\.isWhitespace) else { return [] }
        guard let parsed = try? AttributedString(markdown: source) else {
            return [IssueBlock(content: .paragraph(AttributedString(source)))]
        }

        var blocks: [IssueBlock] = []
        var items = Set<Int>()
        var tableID: Int?
        var rowID: Int?
        var rows: [[AttributedString]] = []
        func finishTable() {
            guard !rows.isEmpty else { return }
            blocks.append(IssueBlock(content: .table(rows, header: true)))
            rows = []
            tableID = nil
            rowID = nil
        }

        // Foundation identifies blocks separately from inline runs. Keep each paragraph
        // together even when a word in the middle changes style.
        for (intent, range) in parsed.runs[\.presentationIntent] {
            let parts = intent?.components ?? []
            var text = inline(parsed[range])
            if case .tableCell(let column) = parts.first?.kind, parts.count >= 3 {
                if tableID != parts[2].identity {
                    finishTable()
                    tableID = parts[2].identity
                }
                if rowID != parts[1].identity {
                    rows.append([])
                    rowID = parts[1].identity
                }
                let last = rows.count - 1
                while rows[last].count < column { rows[last].append(AttributedString()) }
                rows[last].append(text)
                continue
            }
            finishTable()
            guard !text.characters.isEmpty else { continue }

            var marker: Marker?
            var depth = 0
            for (index, part) in parts.enumerated() {
                guard case .listItem(let ordinal) = part.kind else { continue }
                depth += 1
                guard depth == 1, items.insert(part.identity).inserted else { continue }
                let prefix = String(text.characters.prefix(4)).lowercased()
                if prefix == "[x] " || prefix == "[ ] " {
                    marker = .task(checked: prefix == "[x] ")
                    text.characters.removeFirst(4)
                } else {
                    marker = parts.dropFirst(index + 1).first?.kind == .orderedList ? .number(ordinal) : .bullet
                }
            }
            let content: Content
            switch parts.first?.kind {
            case .header(let level): content = .heading(level, text)
            case .codeBlock(let language):
                var code = String(text.characters)
                if code.last == "\n" { code.removeLast() }
                content = .code(code, language: language)
            case .thematicBreak: content = .divider
            default: content = .paragraph(text)
            }
            blocks.append(
                IssueBlock(
                    content: content, marker: marker, depth: depth,
                    quoted: parts.contains { $0.kind == .blockQuote }))
        }
        finishTable()
        return blocks
    }

    private static func inline(_ source: AttributedSubstring) -> AttributedString {
        var result = AttributedString()
        for run in source.runs {
            let style = run.inlinePresentationIntent ?? []
            var value = String(source[run.range].characters)
            if style.contains(.softBreak) || style.contains(.lineBreak) {
                value = "\n"
            } else if style.contains(.inlineHTML) || style.contains(.blockHTML) {
                // Hide template comments. Other HTML stays literal, never loaded as a document.
                value = value.replacing(/<!--(?s:.*?)-->/, with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if ["<br>", "<br/>", "<br />"].contains(value.lowercased()) { value = "\n" }
            } else if run.imageURL != nil {
                value = value == "\u{FFFC}" ? "[Image]" : "[Image: \(value)]"
            }
            var span = AttributedString(value)
            let allowed = style.intersection([.stronglyEmphasized, .emphasized, .code, .strikethrough])
            if !allowed.isEmpty { span.inlinePresentationIntent = allowed }
            span.link = webLink(run.link)
            result += span
        }
        return result
    }
}
