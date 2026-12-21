import CryptoKit
import Foundation

struct ReviewRequirements: Equatable {
    struct Criterion: Identifiable, Equatable {
        let id: String
        let text: String
    }

    enum Origin: Equatable {
        case issue(WorkspaceTask)
        case manual
    }

    enum Issue: Equatable {
        case none
        case unavailable
        case noCriteria
        case ready(ReviewRequirements)
    }

    enum Decision: String {
        case confirmed = "Human verified"
        case flagged = "Flagged for follow-up"
    }

    enum Evidence: String {
        case located = "Evidence located"
        case partial = "Partial or unknown evidence"
        case missing = "No evidence found"
    }

    struct Mapping: Decodable {
        let criterion: String
        let implementation: [ReviewGuide.SourceAnchor]?
        let tests: [ReviewGuide.SourceAnchor]?
        let gaps: [String]?
    }

    let origin: Origin
    let digest: SHA256.Digest
    let criteria: [Criterion]
    let omitted: Bool

    static func issue(for task: WorkspaceTask, criteria: String? = nil, description: String?, loaded: Bool) -> Issue {
        guard task.isIssue else { return .none }
        guard loaded else { return .unavailable }
        let field = criteria?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let body = description ?? ""
        let criteria = field.isEmpty ? section(in: body) : items(in: field)
        guard
            let input = Self(
                origin: .issue(task.source), items: criteria,
                digest: SHA256.hash(data: Data((field.isEmpty ? "description\n" + body : "criteria\n" + field).utf8)))
        else { return .noCriteria }
        return .ready(input)
    }

    static func manual(_ content: String) -> Self? {
        Self(
            origin: .manual, items: items(in: content, preserveLines: true),
            digest: SHA256.hash(data: Data(content.utf8)))
    }

    private init?(origin: Origin, items sourceItems: [String], digest: SHA256.Digest) {
        // Keep complete source items within the prompt budget. Omitted criteria stay visible as a gap.
        var items: [Criterion] = []
        var remaining = 3_600
        var omitted = false
        for item in sourceItems {
            let size = ReviewPrompt.quote(item, limit: remaining).utf8.count + 12
            guard items.count < 24, size <= remaining else {
                omitted = true
                continue
            }
            items.append(Criterion(id: "R\(items.count + 1)", text: item))
            remaining -= size
        }
        guard !items.isEmpty else { return nil }
        self.origin = origin
        self.digest = digest
        self.criteria = items
        self.omitted = omitted
    }

    private static func section(in body: String) -> [String] {
        var lines: [String] = []
        var visible: [String] = []
        var headingLevel: Int?
        var fence: Character?
        for line in body.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                if fence == nil { fence = trimmed.first } else if fence == trimmed.first { fence = nil }
                continue
            }
            if fence != nil { continue }
            visible.append(String(line))
            let level = trimmed.prefix(while: { $0 == "#" }).count
            let title = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "#*: "))
            if ["acceptance criteria", "acceptance tests", "requirements"].contains(title.lowercased()) {
                headingLevel = level
                continue
            }
            if let current = headingLevel, level > 0 && (current == 0 || level <= current) {
                headingLevel = nil
            }
            if headingLevel != nil { lines.append(String(line)) }
        }
        if !lines.isEmpty { return items(in: lines.joined(separator: "\n")) }
        // Jira and GitHub can expose explicit checklists without a requirements heading.
        return items(in: visible.joined(separator: "\n")).filter { item in
            item.prefix(while: { !$0.isNewline }).wholeMatch(of: /(?:[-*+] )?\[[ xX]\]\s+.+/) != nil
        }
    }

    private static func items(in content: String, preserveLines: Bool = false) -> [String] {
        let lines = content.split(whereSeparator: \.isNewline)
        var items: [String] = []
        var inList = false
        for line in lines {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            if !preserveLines, inList, line.first?.isWhitespace == true, !listItem(text) {
                items[items.count - 1] += "\n" + String(line)
            } else {
                items.append(text)
                inList = listItem(text)
            }
        }
        return items
    }

    private static func listItem(_ text: String) -> Bool {
        text.wholeMatch(of: /(?:[-*+]|[0-9]+[.)]|\[[ xX]\])\s+.+/) != nil
    }
}
