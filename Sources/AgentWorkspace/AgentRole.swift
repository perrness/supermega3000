import Foundation

// A personal Codex role. Every setting in the file must be understood, because a run applies only the ones below.
struct AgentRole: Codable, Equatable, Sendable {
    private enum Key: String {
        case name, description, model
        case effort = "model_reasoning_effort"
        case instructions = "developer_instructions"
    }

    let name: String
    let description: String
    let model: String?
    let effort: String?
    let instructions: String

    static func personal(_ name: String, codexHome: String) throws -> AgentRole {
        guard name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_-]{0,63}/) != nil else {
            throw WorkflowError("Choose a role by name.")
        }
        let file = "\(name).toml"
        let limit = 256 * 1024
        let data = try WorkflowDirectory.readFile(codexHome + "/agents/" + file, name: file, limit: limit)
        guard let text = String(data: data, encoding: .utf8) else { throw WorkflowError("Save \(file) as UTF-8.") }
        let role = try AgentRole(toml: text)
        guard role.name == name else { throw WorkflowError("\(file) defines the role \(role.name).") }
        return role
    }

    init(toml: String) throws {
        var reader = TOMLReader(toml)
        var fields: [Key: String] = [:]
        while let found = try reader.nextKey() {
            guard let key = Key(rawValue: found) else {
                throw WorkflowError("Agent runs don’t support \(found) in a role file.")
            }
            guard fields[key] == nil else { throw WorkflowError("The role file sets \(found) more than once.") }
            let value = try reader.string(for: found)
            guard !value.allSatisfy(\.isWhitespace) else { throw WorkflowError("The role file has an empty \(found).") }
            fields[key] = value
        }
        func required(_ key: Key) throws -> String {
            guard let value = fields[key] else { throw WorkflowError("The role file is missing \(key.rawValue).") }
            return value
        }
        name = try required(.name)
        description = try required(.description)
        model = fields[.model]
        effort = fields[.effort]
        instructions = try required(.instructions)
    }
}

enum TOMLString {
    // JSON encoding isn't a substitute: it may escape "/" and leaves DEL alone, and TOML rejects both.
    static func encode(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case "\0"..<" ", "\u{7F}": result += String(format: "\\u%04X", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }
}

// Reads top-level `key = "string"` lines, the only TOML a role file needs. Anything else is an error.
private struct TOMLReader {
    private let scalars: [Unicode.Scalar]
    private var index = 0

    // Scalars keep CRLF line endings and combining marks from merging with TOML syntax.
    init(_ text: String) { scalars = Array(text.unicodeScalars) }

    private var next: Unicode.Scalar? { index < scalars.count ? scalars[index] : nil }

    private mutating func skip(_ matches: (Unicode.Scalar) -> Bool) {
        while let next, matches(next) { index += 1 }
    }

    private mutating func skipSpaces() { skip { $0 == " " || $0 == "\t" } }

    // Returns the text before "=", or the whole line for a table or malformed setting.
    mutating func nextKey() throws -> String? {
        while true {
            skip { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }
            guard next == "#" else { break }
            skip { $0 != "\n" }
        }
        guard next != nil else { return nil }
        let start = index
        skip { $0 != "=" && $0 != "\n" }
        var key = String.UnicodeScalarView()
        key.append(contentsOf: scalars[start..<index].prefix(80))
        let name = String(key).trimmingCharacters(in: .whitespaces.union(.newlines))
        guard next == "=" else { throw WorkflowError("Agent runs don’t support \(name) in a role file.") }
        index += 1
        return name
    }

    mutating func string(for key: String) throws -> String {
        let failure = WorkflowError("The role file’s \(key) must be a valid TOML string.")
        skipSpaces()
        guard let quote = next, quote == "\"" || quote == "'" else { throw failure }
        let multiline = scalars[index...].prefix(3).elementsEqual([quote, quote, quote])
        index += multiline ? 3 : 1
        if multiline {
            // TOML drops a line break right after the opening quotes.
            if next == "\r" { index += 1 }
            if next == "\n" { index += 1 }
        }
        var text = String.UnicodeScalarView()
        while let scalar = next {
            index += 1
            switch scalar {
            case quote:
                guard multiline else { return try finish(text, failure) }
                let start = index
                skip { $0 == quote }
                let run = index - start + 1
                // Up to two quotes can precede the closing three.
                guard run <= 5 else { throw failure }
                text.append(contentsOf: repeatElement(quote, count: run < 3 ? run : run - 3))
                if run >= 3 { return try finish(text, failure) }
            case "\\" where quote == "\"":
                if let escaped = try escape(multiline: multiline, failure) { text.append(escaped) }
            case "\r" where multiline && next == "\n": break
            case "\n" where multiline: text.append(scalar)
            case "\0"..<"\t", "\n"..<" ", "\u{7F}": throw failure
            default: text.append(scalar)
            }
        }
        throw failure
    }

    // Returns nil for a backslash that joins two lines.
    private mutating func escape(multiline: Bool, _ failure: WorkflowError) throws -> Unicode.Scalar? {
        guard let code = next else { throw failure }
        index += 1
        switch code {
        case "\"", "\\": return code
        case "b": return "\u{8}"
        case "t": return "\t"
        case "n": return "\n"
        case "f": return "\u{C}"
        case "r": return "\r"
        case "u", "U":
            let count = code == "u" ? 4 : 8
            let digits = scalars[index...].prefix(count)
            guard digits.count == count, digits.allSatisfy(\.properties.isASCIIHexDigit),
                let value = UInt32(String(String.UnicodeScalarView(digits)), radix: 16),
                let scalar = Unicode.Scalar(value)
            else { throw failure }
            index += count
            return scalar
        case " ", "\t", "\r", "\n":
            guard multiline else { throw failure }
            index -= 1
            skipSpaces()
            guard next == "\n" || next == "\r" else { throw failure }
            skip { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }
            return nil
        default: throw failure
        }
    }

    private mutating func finish(_ text: String.UnicodeScalarView, _ failure: WorkflowError) throws -> String {
        skipSpaces()
        if next == "#" { skip { $0 != "\n" } }
        if next == "\r" { index += 1 }
        guard next == nil || next == "\n" else { throw failure }
        return String(text)
    }
}
