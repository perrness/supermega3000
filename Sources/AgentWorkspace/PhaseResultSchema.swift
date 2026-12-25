import Foundation

// JSON read as strictly as the contract's own validator does. JSONSerialization keeps the last of two equal keys,
// and String equality treats differently encoded text as equal. Text stays as UTF-8 bytes here to avoid both.
enum PhaseJSON: Equatable, Sendable {
    struct Field: Equatable, Sendable {
        let name: [UInt8]
        let value: PhaseJSON
    }

    case object([Field])
    case array([PhaseJSON])
    case string([UInt8])
    case number(Double)
    case bool(Bool)
    case null

    static let depthLimit = 128

    static func parse(_ data: Data) throws -> PhaseJSON {
        guard !data.starts(with: [0xEF, 0xBB, 0xBF]) else { throw WorkflowError("Remove the byte order mark.") }
        guard String(data: data, encoding: .utf8) != nil else { throw WorkflowError("The text isn’t valid UTF-8.") }
        var parser = PhaseJSONParser(bytes: Array(data))
        return try parser.document()
    }

    subscript(name: String) -> PhaseJSON? {
        guard case .object(let fields) = self else { return nil }
        return fields.first { $0.name == Array(name.utf8) }?.value
    }

    // JSON Schema counts 1.0 as an integer.
    var integer: Double? {
        guard case .number(let value) = self, value.rounded() == value else { return nil }
        return value
    }
}

private struct PhaseJSONParser {
    let bytes: [UInt8]
    private var index = 0

    init(bytes: [UInt8]) { self.bytes = bytes }

    private var next: UInt8? { index < bytes.count ? bytes[index] : nil }

    mutating func document() throws -> PhaseJSON {
        let value = try value(depth: 0)
        skipSpace()
        guard next == nil else { throw problem("Unexpected content after the JSON value") }
        return value
    }

    private mutating func value(depth: Int) throws -> PhaseJSON {
        skipSpace()
        switch next {
        case UInt8(ascii: "{"): return .object(try object(depth: depth + 1))
        case UInt8(ascii: "["): return .array(try array(depth: depth + 1))
        case UInt8(ascii: "\""): return .string(try string())
        case .some(UInt8(ascii: "0")...UInt8(ascii: "9")), UInt8(ascii: "-"): return .number(try number())
        case UInt8(ascii: "t"): return try literal("true", .bool(true))
        case UInt8(ascii: "f"): return try literal("false", .bool(false))
        case UInt8(ascii: "n"): return try literal("null", .null)
        default: throw problem("Expected a JSON value")
        }
    }

    private mutating func object(depth: Int) throws -> [PhaseJSON.Field] {
        try open(depth: depth)
        var fields: [PhaseJSON.Field] = []
        var names: Set<[UInt8]> = []
        if take("}") { return fields }
        repeat {
            skipSpace()
            guard next == UInt8(ascii: "\"") else { throw problem("Expected a field name") }
            let start = index
            let name = try string()
            guard names.insert(name).inserted else {
                index = start
                throw problem("Duplicate field “\(PhaseResultSchema.label(name))”")
            }
            guard take(":") else { throw problem("Expected a colon") }
            fields.append(.init(name: name, value: try value(depth: depth)))
        } while take(",")
        guard take("}") else { throw problem("Expected a comma or closing brace") }
        return fields
    }

    private mutating func array(depth: Int) throws -> [PhaseJSON] {
        try open(depth: depth)
        var items: [PhaseJSON] = []
        if take("]") { return items }
        repeat { items.append(try value(depth: depth)) } while take(",")
        guard take("]") else { throw problem("Expected a comma or closing bracket") }
        return items
    }

    private mutating func open(depth: Int) throws {
        guard depth <= PhaseJSON.depthLimit else {
            throw problem("The JSON is nested more than \(PhaseJSON.depthLimit) levels deep")
        }
        index += 1
    }

    private mutating func string() throws -> [UInt8] {
        index += 1
        var text: [UInt8] = []
        while let byte = next {
            switch byte {
            case UInt8(ascii: "\""):
                index += 1
                return text
            case UInt8(ascii: "\\"):
                text += try escape()
            case 0..<32:
                throw problem("Unescaped control character")
            default:
                text.append(byte)
                index += 1
            }
        }
        throw problem("Unterminated string")
    }

    private mutating func escape() throws -> [UInt8] {
        index += 1
        guard let byte = next else { throw problem("Unterminated string") }
        index += 1
        switch byte {
        case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): return [byte]
        case UInt8(ascii: "b"): return [8]
        case UInt8(ascii: "f"): return [12]
        case UInt8(ascii: "n"): return [10]
        case UInt8(ascii: "r"): return [13]
        case UInt8(ascii: "t"): return [9]
        case UInt8(ascii: "u"):
            var scalar = try hex()
            if 0xD800..<0xDC00 ~= scalar, bytes[index...].starts(with: Array("\\u".utf8)) {
                index += 2
                let low = try hex()
                guard 0xDC00..<0xE000 ~= low else { throw problem("Unpaired surrogate") }
                scalar = 0x10000 + (scalar - 0xD800) << 10 + (low - 0xDC00)
            }
            guard let scalar = Unicode.Scalar(scalar) else { throw problem("Unpaired surrogate") }
            return Array(String(Character(scalar)).utf8)
        default:
            throw problem("Unknown escape")
        }
    }

    private mutating func hex() throws -> UInt32 {
        let digits = bytes[index...].prefix(4)
        // UInt32 would also accept a leading sign.
        guard digits.count == 4, digits.allSatisfy({ isxdigit(Int32($0)) != 0 }),
            let value = UInt32(String(decoding: digits, as: UTF8.self), radix: 16)
        else { throw problem("Expected four hexadecimal digits") }
        index += 4
        return value
    }

    private mutating func number() throws -> Double {
        let start = index
        if next == UInt8(ascii: "-") { index += 1 }
        if next == UInt8(ascii: "0") { index += 1 } else { try digits() }
        if next == UInt8(ascii: ".") {
            index += 1
            try digits()
        }
        if next == UInt8(ascii: "e") || next == UInt8(ascii: "E") {
            index += 1
            if next == UInt8(ascii: "+") || next == UInt8(ascii: "-") { index += 1 }
            try digits()
        }
        // Unlike strtod, this doesn't depend on the locale.
        let value = Double(String(decoding: bytes[start..<index], as: UTF8.self)) ?? .nan
        guard value.isFinite else {
            index = start
            throw problem("The number is out of range")
        }
        return value
    }

    private mutating func digits() throws {
        let start = index
        while let byte = next, UInt8(ascii: "0")...UInt8(ascii: "9") ~= byte { index += 1 }
        guard index > start else { throw problem("Expected a digit") }
    }

    private mutating func literal(_ text: String, _ value: PhaseJSON) throws -> PhaseJSON {
        guard bytes[index...].starts(with: text.utf8) else { throw problem("Expected a JSON value") }
        index += text.utf8.count
        return value
    }

    private mutating func take(_ character: Unicode.Scalar) -> Bool {
        skipSpace()
        guard next == UInt8(ascii: character) else { return false }
        index += 1
        return true
    }

    private mutating func skipSpace() {
        while let byte = next, [9, 10, 13, 32].contains(byte) { index += 1 }
    }

    private func problem(_ message: String) -> WorkflowError { WorkflowError("\(message) at byte \(index).") }
}

// The part of JSON Schema the contract uses. Anything else is refused, so no rule is silently skipped.
struct PhaseResultSchema: Sendable {
    struct Mismatch: Equatable {
        let at: String
        let message: String
    }

    private enum ValueType: String {
        case object, array, string, integer, null
    }

    private struct Node {
        var reference: [UInt8]?
        var options: [Node] = []
        var types: [ValueType] = []
        var allowed: [PhaseJSON]?
        var minLength = 0
        var minItems = 0
        var minimum: Double?
        var required: [[UInt8]] = []
        var properties: [[UInt8]: Node] = [:]
        var refusesUnknownFields = false
        // Empty or one schema that applies to every item.
        var items: [Node] = []
    }

    private let root: Node
    private let definitions: [[UInt8]: Node]

    init(_ data: Data) throws {
        let schema = try PhaseJSON.parse(data)
        definitions = try Self.nodes(schema["$defs"])
        root = try Self.node(schema)
        for node in [root] + definitions.values { try checkReferences(node) }
    }

    // Returns the first problem only.
    func mismatch(in value: PhaseJSON, at location: String) -> Mismatch? { mismatch(value, root, location) }

    private func mismatch(_ value: PhaseJSON, _ node: Node, _ at: String) -> Mismatch? {
        if let name = node.reference { return definitions[name].flatMap { mismatch(value, $0, at) } }
        // The contract lists an object before null, so the first option explains the most.
        var problems: [Mismatch] = []
        for option in node.options {
            guard let problem = mismatch(value, option, at) else {
                problems = []
                break
            }
            problems.append(problem)
        }
        if let first = problems.first { return first }

        if !node.types.isEmpty, !node.types.contains(where: { Self.matches(value, $0) }) {
            return .init(at: at, message: "Expected \(node.types.map(\.rawValue).joined(separator: " or ")).")
        }
        if let allowed = node.allowed, !allowed.contains(value) {
            return .init(at: at, message: "Expected \(allowed.map(Self.describe).joined(separator: ", ")).")
        }
        if let minimum = node.minimum, let number = value.integer, number < minimum {
            return .init(at: at, message: "Must be at least \(minimum.formatted(.number.grouping(.never))).")
        }
        switch value {
        case .string(let text):
            // Counts Unicode scalars, as JSON Schema does.
            let length = text.count { $0 & 0xC0 != 0x80 }
            if length < node.minLength {
                return .init(
                    at: at, message: length == 0 ? "Must not be empty." : "Needs \(node.minLength) characters.")
            }
        case .array(let items):
            if items.count < node.minItems {
                return .init(at: at, message: "Needs at least \(node.minItems) item(s).")
            }
            guard let schema = node.items.first else { return nil }
            for (index, item) in items.enumerated() {
                if let problem = mismatch(item, schema, "\(at)[\(index)]") { return problem }
            }
        case .object(let fields):
            let names = Set(fields.map(\.name))
            if let missing = node.required.first(where: { !names.contains($0) }) {
                return .init(at: "\(at).\(Self.label(missing))", message: "Required field is missing.")
            }
            for field in fields {
                if let schema = node.properties[field.name] {
                    let path = "\(at).\(Self.label(field.name))"
                    if let problem = mismatch(field.value, schema, path) { return problem }
                } else if node.refusesUnknownFields {
                    return .init(at: "\(at).\(Self.label(field.name))", message: "Unknown field.")
                }
            }
        case .number, .bool, .null: break
        }
        return nil
    }

    // Field names can come from the agent, so they're shortened and kept on one line.
    static func label(_ name: [UInt8]) -> String {
        let text = String(decoding: name, as: UTF8.self)
        let shown = text.unicodeScalars.prefix(64)
            .map { CharacterSet.controlCharacters.union(.newlines).contains($0) ? "\u{FFFD}" : String($0) }.joined()
        return shown + (text.unicodeScalars.count > 64 ? "…" : "")
    }

    private static func describe(_ value: PhaseJSON) -> String {
        switch value {
        case .string(let text): "“\(label(text))”"
        case .number(let number): number.formatted(.number.grouping(.never))
        default: "null"
        }
    }

    private static func matches(_ value: PhaseJSON, _ type: ValueType) -> Bool {
        switch (type, value) {
        case (.object, .object), (.array, .array), (.string, .string), (.null, .null): true
        case (.integer, _): value.integer != nil
        default: false
        }
    }

    // MARK: Reading a schema

    private static func nodes(_ value: PhaseJSON?) throws -> [[UInt8]: Node] {
        guard let value else { return [:] }
        guard case .object(let fields) = value else { throw WorkflowError("The schema has invalid field schemas.") }
        return Dictionary(uniqueKeysWithValues: try fields.map { ($0.name, try node($0.value)) })
    }

    private static func node(_ schema: PhaseJSON) throws -> Node {
        guard case .object(let keywords) = schema else { throw WorkflowError("The schema must use objects.") }
        var node = Node()
        for keyword in keywords {
            let name = label(keyword.name)
            func invalid() -> WorkflowError { WorkflowError("The schema has an unsupported \(name) value.") }
            func list() throws -> [PhaseJSON] {
                guard case .array(let items) = keyword.value, !items.isEmpty else { throw invalid() }
                return items
            }
            func string(_ value: PhaseJSON) throws -> [UInt8] {
                guard case .string(let text) = value else { throw invalid() }
                return text
            }
            func count() throws -> Int {
                guard let value = keyword.value.integer, 0...1_000_000 ~= value else { throw invalid() }
                return Int(value)
            }
            switch name {
            case "$schema", "$id", "title", "description": _ = try string(keyword.value)
            case "$defs": _ = try nodes(keyword.value)
            case "$ref":
                let prefix = Array("#/$defs/".utf8)
                let target = try string(keyword.value)
                guard keywords.count == 1, target.starts(with: prefix) else { throw invalid() }
                node.reference = Array(target.dropFirst(prefix.count))
            case "type":
                let types = if case .string = keyword.value { [keyword.value] } else { try list() }
                node.types = try types.map {
                    guard let type = ValueType(rawValue: String(decoding: try string($0), as: UTF8.self)) else {
                        throw invalid()
                    }
                    return type
                }
            case "properties": node.properties = try nodes(keyword.value)
            case "required": node.required = try list().map(string)
            case "additionalProperties":
                guard keyword.value == .bool(false) else { throw invalid() }
                node.refusesUnknownFields = true
            case "items": node.items = [try Self.node(keyword.value)]
            case "enum":
                node.allowed = try list()
                for value in node.allowed ?? [] {
                    switch value {
                    case .string, .number, .null: break
                    case .object, .array, .bool: throw invalid()
                    }
                }
            case "anyOf": node.options = try list().map(Self.node)
            case "minItems": node.minItems = try count()
            case "minLength": node.minLength = try count()
            case "minimum":
                guard let minimum = keyword.value.integer else { throw invalid() }
                node.minimum = minimum
            default: throw WorkflowError("The schema uses the unsupported keyword \(name).")
            }
        }
        return node
    }

    private func checkReferences(_ node: Node) throws {
        if let name = node.reference, definitions[name] == nil {
            throw WorkflowError("The schema refers to a missing definition, \(Self.label(name)).")
        }
        for child in node.options + node.items + node.properties.values { try checkReferences(child) }
    }
}
