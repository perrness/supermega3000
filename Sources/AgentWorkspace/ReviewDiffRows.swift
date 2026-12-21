import Foundation

// The document and all consumers of source locations keep the original patch indexes.
struct ReviewDiffRows {
    struct Pair: Equatable {
        let before: Int?
        let after: Int?
    }

    private enum Row {
        case shared(Int)
        case paired(Pair)
    }

    private var rows: [Row] = []
    private var visualByRaw: [Int] = []
    private(set) var count = 0

    init(_ diff: ReviewDiff, sideBySide: Bool) {
        guard sideBySide else {
            count = diff.count
            return
        }
        visualByRaw = Array(repeating: 0, count: diff.count)
        for section in diff.sections {
            append(section.header)
            var before: [Int] = []
            var after: [Int] = []
            var beforeMarker: Int?
            var afterMarker: Int?
            var precedingSign: String?
            func flush() {
                for index in 0..<max(before.count, after.count) {
                    append(
                        Pair(
                            before: before.indices.contains(index) ? before[index] : nil,
                            after: after.indices.contains(index) ? after[index] : nil))
                    let oldMarker = index + 1 == before.count ? beforeMarker : nil
                    let newMarker = index + 1 == after.count ? afterMarker : nil
                    if oldMarker != nil || newMarker != nil {
                        append(Pair(before: oldMarker, after: newMarker))
                    }
                }
                before.removeAll(keepingCapacity: true)
                after.removeAll(keepingCapacity: true)
                beforeMarker = nil
                afterMarker = nil
            }
            for raw in section.lines {
                guard let line = section.line(at: raw) else { continue }
                switch line.sign {
                case "-": before.append(raw)
                case "+": after.append(raw)
                case "" where line.text.hasPrefix("\\ No newline") && precedingSign == "-":
                    beforeMarker = raw
                case "" where line.text.hasPrefix("\\ No newline") && precedingSign == "+":
                    afterMarker = raw
                default:
                    flush()
                    if line.isCode { append(Pair(before: raw, after: raw)) } else { append(raw) }
                }
                precedingSign = line.sign
            }
            flush()
            if section.message != nil { append(section.end - 1) }
        }
        count = rows.count
    }

    private mutating func append(_ raw: Int) {
        visualByRaw[raw] = rows.count
        rows.append(.shared(raw))
    }

    private mutating func append(_ pair: Pair) {
        if let before = pair.before { visualByRaw[before] = rows.count }
        if let after = pair.after { visualByRaw[after] = rows.count }
        rows.append(.paired(pair))
    }

    func raw(at visual: Int, preferring side: ReviewSource.Side = .before) -> Int? {
        guard visual >= 0, visual < count else { return nil }
        guard !rows.isEmpty else { return visual }
        switch rows[visual] {
        case .shared(let raw): return raw
        case .paired(let pair):
            return side == .before ? pair.before ?? pair.after : pair.after ?? pair.before
        }
    }

    func pair(at visual: Int) -> Pair? {
        guard rows.indices.contains(visual), case .paired(let pair) = rows[visual] else { return nil }
        return pair
    }

    func visual(for raw: Int) -> Int? {
        guard raw >= 0 else { return nil }
        if visualByRaw.isEmpty { return raw < count ? raw : nil }
        return visualByRaw.indices.contains(raw) ? visualByRaw[raw] : nil
    }

    func rawSelection(_ selection: IndexSet) -> IndexSet {
        guard !rows.isEmpty else { return selection }
        var result = IndexSet()
        for visual in selection {
            if let raw = raw(at: visual) { result.insert(raw) }
            if let other = pair(at: visual)?.after { result.insert(other) }
        }
        return result
    }

    func visualSelection(_ selection: IndexSet) -> IndexSet {
        guard !rows.isEmpty else { return selection }
        return IndexSet(selection.compactMap { visual(for: $0) })
    }
}
