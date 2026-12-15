import Foundation

enum ReviewPatch {
    static let limit = 256 * 1024
    static let tooLarge = WorkspaceError("Preview omitted. Limit: 256 KiB per side, 2,400 lines combined.")

    private struct Line {
        let left: Int
        let right: Int
        let sign: String
        let bytes: Data
    }

    private static func lines(_ data: Data) throws -> [Data] {
        guard data.count <= limit else { throw tooLarge }
        guard let text = String(data: data, encoding: .utf8),
            (try? WorkflowText.check(text, limit: limit, field: "Preview", allowEmpty: true)) != nil
        else { throw WorkspaceError("Binary, non-UTF-8 or unsafe control characters. Text preview omitted.") }
        var result: [Data] = []
        var start = data.startIndex
        for end in data.indices where data[end] == 10 {
            guard result.count < 2400 else { throw tooLarge }
            result.append(data[start...end])
            start = end + 1
        }
        if start < data.endIndex { result.append(data[start...]) }
        return result
    }

    static func render(_ before: Data, _ after: Data) throws -> String {
        if before == after { return "No text changes. Check the file names and modes." }
        let left = try lines(before)
        let right = try lines(after)
        guard left.count + right.count <= 2400 else { throw tooLarge }
        var deletions = Set<Int>()
        var additions = Set<Int>()
        for change in right.difference(from: left) {
            switch change {
            case .remove(let index, _, _): deletions.insert(index)
            case .insert(let index, _, _): additions.insert(index)
            }
        }

        var rows: [Line] = []
        var i = 0
        var j = 0
        while i < left.count || j < right.count {
            if deletions.contains(i) {
                rows.append(Line(left: i, right: j, sign: "-", bytes: left[i]))
                i += 1
            } else if additions.contains(j) {
                rows.append(Line(left: i, right: j, sign: "+", bytes: right[j]))
                j += 1
            } else {
                rows.append(Line(left: i, right: j, sign: " ", bytes: left[i]))
                i += 1
                j += 1
            }
        }

        var hunks: [Range<Int>] = []
        for index in rows.indices where rows[index].sign != " " {
            var range = max(0, index - 3)..<min(rows.count, index + 4)
            if let prior = hunks.last, prior.upperBound >= range.lowerBound {
                range = hunks.removeLast().lowerBound..<range.upperBound
            }
            hunks.append(range)
        }
        var output = ""
        for range in hunks {
            let first = rows[range.lowerBound]
            let old = rows[range].filter { $0.sign != "+" }.count
            let new = rows[range].filter { $0.sign != "-" }.count
            output += "@@ -\(first.left + (old == 0 ? 0 : 1)),\(old) +\(first.right + (new == 0 ? 0 : 1)),\(new) @@\n"
            for row in rows[range] {
                output += row.sign + String(decoding: row.bytes, as: UTF8.self)
                if row.bytes.last != 10 { output += "\n\\ No newline at end of file\n" }
            }
        }
        return output.replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\u{2028}", with: "\\u{2028}")
            .replacingOccurrences(of: "\u{2029}", with: "\\u{2029}")
    }
}
