import Foundation

struct ReviewPatch: Sendable {
    static let limit = 4 * 1024 * 1024
    private static let lineLimit = 64_000
    static let tooLarge = WorkspaceError(
        "Preview omitted. Limit: 4 MiB per side, 64,000 lines combined, 16 KiB per line.")

    struct Line: Sendable {
        let old: Int?
        let new: Int?
        let text: String
        let sign: String
        let displayText: String

        init(old: Int?, new: Int?, text: String, sign: String? = nil) {
            self.old = old
            self.new = new
            self.text = text
            self.sign = sign ?? Self.diffSign(old: old, new: new)
            if text.contains(where: { $0 == "\t" || $0.isNewline }) {
                displayText = text.replacingOccurrences(of: "\t", with: "    ")
                    .replacingOccurrences(of: "\r", with: "\\r")
                    .replacingOccurrences(of: "\u{2028}", with: "\\u{2028}")
                    .replacingOccurrences(of: "\u{2029}", with: "\\u{2029}")
            } else {
                displayText = text
            }
        }

        var isCode: Bool { old != nil || new != nil }

        private static func diffSign(old: Int?, new: Int?) -> String {
            switch (old, new) {
            case (nil, nil): ""
            case (nil, _): "+"
            case (_, nil): "-"
            default: " "
            }
        }
    }

    struct Display: Sendable {
        var sourceSide: ReviewSource.Side?
        var lines: [Line] = []
        var hunks: [Int] = []

        func matches(_ query: String) -> [Int] {
            var matches: [Int] = []
            for (index, line) in lines.enumerated() where line.isCode {
                if index.isMultiple(of: 256), Task.isCancelled { return [] }
                if line.text.localizedCaseInsensitiveContains(query) { matches.append(index) }
            }
            return matches
        }

        func excerpt(
            _ selection: IndexSet, file: ReviewFile, includeCode: Bool = true, sourceReference: String? = nil
        ) -> String? {
            let selected = selection.filteredIndexSet { lines.indices.contains($0) && lines[$0].isCode }
            guard !selected.isEmpty else { return nil }
            return selected.rangeView.map { range in
                let rows = lines[range]
                let hasOld = sourceSide.map { $0 == .before } ?? rows.contains { $0.new == nil }
                let hasNew = sourceSide.map { $0 == .after } ?? rows.contains { $0.old == nil }
                let mixed = hasOld && hasNew
                var references: [String] = []
                func reference(_ name: String, _ side: String, _ numbers: [Int]) {
                    guard let first = numbers.first, let last = numbers.last else { return }
                    let span = first == last ? "\(first)" : "\(first)-\(last)"
                    references.append("\(ReviewFile.display(name)):\(span) (\(side))")
                }
                if hasOld {
                    reference(
                        file.oldName ?? file.name, sourceReference ?? file.beforeReference, rows.compactMap(\.old))
                }
                if hasNew || !hasOld {
                    reference(file.name, sourceReference ?? file.afterReference, rows.compactMap(\.new))
                }
                let location = references.joined(separator: " → ")
                guard includeCode else { return location }
                let source = rows.map { (mixed ? $0.sign : "") + $0.text }.joined(separator: "\n")
                var ticks = 0
                var length = 3
                for byte in source.utf8 {
                    ticks = byte == 96 ? ticks + 1 : 0
                    length = max(length, ticks + 1)
                }
                let fence = String(repeating: "`", count: length)
                return location + "\n" + fence + (mixed ? "diff" : "")
                    + "\n" + source + "\n" + fence
            }.joined(separator: includeCode ? "\n\n" : ", ")
        }
    }

    private(set) var message: String?
    private(set) var changes = Display()
    private(set) var fullFile: Display?
    let hasStats: Bool
    private(set) var stats = ReviewFile.Stats(added: 0, removed: 0)
    private(set) var columns = 0
    private(set) var estimatedBytes = 0

    init(message: String) {
        self.message = message
        hasStats = false
    }

    static func lines(_ data: Data) throws -> [Data] {
        guard data.count <= limit else { throw tooLarge }
        guard let text = String(data: data, encoding: .utf8),
            (try? WorkflowText.check(text, limit: limit, field: "Preview", allowEmpty: true)) != nil
        else { throw WorkspaceError("Binary, non-UTF-8 or unsafe control characters. Text preview omitted.") }
        var result: [Data] = []
        var start = data.startIndex
        for end in data.indices where data[end] == 10 {
            guard result.count < lineLimit, end - start <= 16 * 1024 else { throw tooLarge }
            result.append(data[start...end])
            start = end + 1
        }
        guard data.endIndex - start <= 16 * 1024 else { throw tooLarge }
        if start < data.endIndex { result.append(data[start...]) }
        return result
    }

    static func checkLineCount(_ count: Int) throws {
        guard count <= lineLimit else { throw tooLarge }
    }

    init(_ before: Data, _ after: Data, statsOnly: Bool = false) throws {
        hasStats = true
        guard before != after else {
            message = "No text changes. Check the file names and modes."
            return
        }
        let left = try Self.lines(before)
        let right = try Self.lines(after)
        try Self.checkLineCount(left.count + right.count)
        var removed = IndexSet()
        var added = IndexSet()
        try Self.compare(left[...], right[...], removed: &removed, added: &added)
        stats = ReviewFile.Stats(added: added.count, removed: removed.count)
        if statsOnly { return }

        var rows: [Line] = []
        var i = 0
        var j = 0
        while i < left.count || j < right.count {
            if rows.count.isMultiple(of: 1024) { try Task.checkCancellation() }
            let deletion = removed.contains(i)
            let insertion = !deletion && added.contains(j)
            let old = insertion ? nil : i + 1
            let new = deletion ? nil : j + 1
            let bytes = old != nil ? left[i] : right[j]
            let terminated = bytes.last == 10
            let text = String(decoding: terminated ? bytes.dropLast() : bytes, as: UTF8.self)
            let line = Line(old: old, new: new, text: text)
            columns = max(columns, line.displayText.utf8.count)
            rows.append(line)
            if !terminated { rows.append(Line(old: nil, new: nil, text: "\\ No newline at end of file")) }
            if old != nil { i += 1 }
            if new != nil { j += 1 }
        }

        var ranges: [Range<Int>] = []
        for index in rows.indices where rows[index].isCode && rows[index].sign != " " {
            var end = min(rows.count, index + 4)
            if end < rows.count, !rows[end].isCode { end += 1 }
            var range = max(0, index - 3)..<end
            if let prior = ranges.last, prior.upperBound >= range.lowerBound {
                range = ranges.removeLast().lowerBound..<range.upperBound
            }
            ranges.append(range)
        }
        for range in ranges {
            let old = rows[range].compactMap(\.old)
            let new = rows[range].compactMap(\.new)
            let header = "@@ -\(old.first ?? 0),\(old.count) +\(new.first ?? 0),\(new.count) @@"
            changes.hunks.append(changes.lines.count)
            changes.lines.append(Line(old: nil, new: nil, text: header))
            changes.lines.append(contentsOf: rows[range])
        }
        if changes.lines.count - ranges.count < rows.count {
            fullFile = Display(lines: rows, hunks: ranges.map(\.lowerBound))
        }
        estimatedBytes =
            before.count + after.count + MemoryLayout<Line>.stride
            * (changes.lines.count + (fullFile?.lines.count ?? 0))
    }

    // CollectionDifference's edit trace can grow quadratically on a rewrite. Split large
    // regions at a matching line near the middle, keeping the exact byte comparison bounded.
    private static func compare(
        _ before: ArraySlice<Data>, _ after: ArraySlice<Data>, removed: inout IndexSet, added: inout IndexSet,
        depth: Int = 0
    ) throws {
        try Task.checkCancellation()
        var left = before
        var right = after
        while !left.isEmpty && left.first == right.first {
            left.removeFirst()
            right.removeFirst()
        }
        while !left.isEmpty && left.last == right.last {
            left.removeLast()
            right.removeLast()
        }
        if !left.isEmpty, !right.isEmpty, left.count + right.count <= 1200 {
            for change in right.difference(from: left) {
                switch change {
                case .remove(let index, _, _): removed.insert(left.startIndex + index)
                case .insert(let index, _, _): added.insert(right.startIndex + index)
                }
            }
            return
        }
        if !left.isEmpty, !right.isEmpty, depth < 20, let (i, j) = anchor(left, right) {
            try compare(left[..<i], right[..<j], removed: &removed, added: &added, depth: depth + 1)
            try compare(left[(i + 1)...], right[(j + 1)...], removed: &removed, added: &added, depth: depth + 1)
            return
        }
        removed.insert(integersIn: left.indices)
        added.insert(integersIn: right.indices)
    }

    private static func anchor(_ left: ArraySlice<Data>, _ right: ArraySlice<Data>) -> (Int, Int)? {
        let middle = left.startIndex + left.count / 2
        let other = right.startIndex + right.count / 2
        // Prefer distinctive lines over a coincidental blank or closing brace at the midpoint.
        var positions: [Data: (index: Int, count: Int)] = [:]
        for j in right.indices {
            let match = positions[right[j]] ?? (j, 0)
            let closest = abs(match.index - other) <= abs(j - other) ? match.index : j
            positions[right[j]] = (closest, match.count + 1)
        }
        for line in left { positions[line]?.count += 1 }
        var best: (Int, Int)?
        var bestScore = (Int.max, Int.max)
        for i in left.indices {
            guard let match = positions[left[i]] else { continue }
            let score = (match.count, abs(i - middle) + abs(match.index - other))
            if score < bestScore {
                best = (i, match.index)
                bestScore = score
            }
        }
        return best
    }
}
