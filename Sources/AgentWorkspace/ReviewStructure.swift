import Foundation

enum ReviewStructure: Sendable {
    enum Kind: String, Sendable {
        case formatting = "Formatting-only candidate"
        case syntax = "Syntax or source content changed"
        case added = "File added"
        case deleted = "File deleted"
        case unchanged = "No text changes"
    }

    struct Location: Sendable {
        let lines: ClosedRange<Int>
        let landing: Int
        var preview: String? = nil
    }

    struct Change: Sendable {
        var name: String?
        let before: Location?
        let after: Location?
    }

    struct Summary: Sendable {
        let kind: Kind
        let renamed: Bool
        let changes: [Change]
        let omittedChanges: Int
        let moves: [Change]
    }

    case summary(Summary)
    case unavailable(String)

    // Preorder node kinds and depth describe the parsed shape. Preserve exact
    // bytes at leaves and across entire literals and comments, including gaps.
    struct Syntax {
        struct Atom: Hashable {
            let kind: String
            let depth: Int
            let bytes: Data
        }

        private let data: Data
        private let preserveNewlines: Bool
        private var consumed = 0
        private var atomicDepth: Int?
        private var starts: [Int] = []
        private(set) var atoms: [Atom] = []
        private(set) var problem: String?

        init(data: Data, fileExtension: String) {
            self.data = data
            preserveNewlines = fileExtension == "kt" || fileExtension == "kts"
            if fileExtension == "java", data.range(of: Data([92, 117])) != nil {
                problem = "Java Unicode escapes require raw review."
            }
        }

        mutating func record(kind: String, depth: Int, span: Range<Int>, leaf: Bool) -> Int? {
            guard problem == nil else { return nil }
            if let atomicDepth, depth > atomicDepth { return nil }
            atomicDepth = nil
            guard atoms.count < 100_000 else {
                problem = "The structural node limit was exceeded."
                return nil
            }
            guard !kind.hasPrefix("preproc_") else {
                problem = "Preprocessor directives require raw review."
                return nil
            }
            // Kotlin parsing can see one synthetic newline beyond the available bytes.
            guard span.lowerBound <= data.count else { return nil }
            let atomic =
                leaf || kind.contains("comment") || kind.contains("string_literal")
                || kind == "interpolated_string_expression" || kind == "character_literal"
            let end = min(span.upperBound, data.count)
            guard span.lowerBound >= consumed else {
                problem = "The parser returned overlapping source spans."
                return nil
            }
            gap(endingAt: span.lowerBound)
            if atomic {
                guard span.upperBound <= data.count else {
                    problem = "The parser returned a source span that could not be verified."
                    return nil
                }
                atomicDepth = depth
                consumed = end
            }
            starts.append(span.lowerBound)
            atoms.append(Atom(kind: kind, depth: depth, bytes: atomic ? data[span.lowerBound..<end] : Data()))
            return atoms.count - 1
        }

        mutating func finish() { gap(endingAt: data.count) }

        private mutating func gap(endingAt end: Int) {
            guard problem == nil else { return }
            var newlines = Data()
            for byte in data[consumed..<end] {
                switch byte {
                case 9, 32: break
                case 10, 13:
                    if preserveNewlines { newlines.append(byte) }
                default:
                    problem = "The parser left source bytes unclassified."
                    return
                }
            }
            if !newlines.isEmpty {
                starts.append(consumed)
                atoms.append(Atom(kind: "", depth: 0, bytes: newlines))
            }
            consumed = end
        }

        func fingerprint(_ method: ReviewSource.Method) -> ArraySlice<Atom> {
            guard let start = method.syntaxStart else { return atoms[0..<0] }
            var low = start
            var high = starts.count
            while low < high {
                let mid = (low + high) / 2
                if starts[mid] < method.bytes.upperBound { low = mid + 1 } else { high = mid }
            }
            return atoms[start..<low]
        }
    }

    static func compare(
        file: ReviewFile, before: ReviewMethodParser.Parsed?, after: ReviewMethodParser.Parsed?,
        changes: [ReviewPatch.Line], removed: IndexSet, added: IndexSet
    ) throws -> Self {
        if let problem = before?.syntax.problem ?? after?.syntax.problem { return .unavailable(problem) }
        let kind: Kind
        var moves: [Change] = []
        if let before, let after {
            guard before.fileExtension == after.fileExtension else {
                return .unavailable("The file extension changed between parser modes.")
            }
            if changes.isEmpty {
                kind = .unchanged
            } else if before.syntax.atoms == after.syntax.atoms {
                kind = .formatting
            } else {
                kind = .syntax
                guard let candidates = try moved(before, after, removed: removed, added: added) else {
                    return .unavailable("The structural declaration matching limit was exceeded.")
                }
                moves = candidates
            }
        } else {
            kind = before == nil ? .added : .deleted
        }

        let rangeLimit = 300
        var ranges: [Change] = []
        var omittedChanges = 0
        var hunks = 0
        var old: ClosedRange<Int>?
        var new: ClosedRange<Int>?
        func finishRange() {
            guard old != nil || new != nil else { return }
            if ranges.count < rangeLimit {
                ranges.append(
                    Change(
                        before: old.map { Location(lines: $0, landing: $0.lowerBound) },
                        after: new.map { Location(lines: $0, landing: $0.lowerBound) }))
            } else {
                omittedChanges += 1
            }
            old = nil
            new = nil
        }
        for (index, row) in changes.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            if row.sign == "-", let line = row.old { old = (old?.lowerBound ?? line)...line }
            if row.sign == "+", let line = row.new { new = (new?.lowerBound ?? line)...line }
            let hunkHeader = !row.isCode && row.text.hasPrefix("@@")
            if hunkHeader { hunks += 1 }
            if row.sign == " " || hunkHeader { finishRange() }
        }
        finishRange()
        guard hunks <= rangeLimit, moves.count <= rangeLimit else {
            return .unavailable("The structural range limit was exceeded.")
        }
        return .summary(
            Summary(
                kind: kind, renamed: file.oldName != nil,
                changes: ranges, omittedChanges: omittedChanges, moves: moves))
    }

    private static func moved(
        _ before: ReviewMethodParser.Parsed, _ after: ReviewMethodParser.Parsed,
        removed: IndexSet, added: IndexSet
    ) throws -> [Change]? {
        typealias Key = ArraySlice<Syntax.Atom>
        func fingerprints(_ parsed: ReviewMethodParser.Parsed) throws -> [Key: Int]? {
            var unique: [Key: Int] = [:]
            var budget = 8 * 1024 * 1024
            for (index, method) in parsed.methods.enumerated() {
                if index.isMultiple(of: 128) { try Task.checkCancellation() }
                let key = parsed.syntax.fingerprint(method)
                // Nested methods share atoms. Bound the total work spent hashing them.
                budget -= method.bytes.count + key.count * 32
                guard budget >= 0 else { return nil }
                if !key.isEmpty { unique[key] = unique[key] == nil ? index : -1 }
            }
            return unique
        }
        guard let left = try fingerprints(before), let right = try fingerprints(after) else { return nil }
        let pairs = left.compactMap { key, old -> (old: Int, new: Int)? in
            guard old >= 0, let new = right[key], new >= 0 else { return nil }
            return (old, new)
        }.sorted { $0.old < $1.old }
        var maximum = -1
        var inverted: Set<Int> = []
        for pair in pairs {
            if pair.new < maximum { inverted.insert(pair.old) }
            maximum = max(maximum, pair.new)
        }
        var minimum = Int.max
        for pair in pairs.reversed() {
            if pair.new > minimum { inverted.insert(pair.old) }
            minimum = min(minimum, pair.new)
        }
        func location(_ method: ReviewSource.Method, changes: IndexSet) -> Location? {
            guard let line = changes.integerGreaterThanOrEqualTo(method.lines.lowerBound),
                method.lines.contains(line)
            else { return nil }
            return Location(lines: method.lines, landing: line, preview: method.preview)
        }
        return pairs.compactMap { pair in
            guard inverted.contains(pair.old) else { return nil }
            let old = before.methods[pair.old]
            let new = after.methods[pair.new]
            guard let from = location(old, changes: removed), let to = location(new, changes: added) else { return nil }
            return Change(name: new.name, before: from, after: to)
        }
    }
}
