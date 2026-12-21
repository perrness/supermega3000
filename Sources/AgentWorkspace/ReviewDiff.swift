import Foundation

// One scrollable document. Keep the patches in place and index file boundaries instead of
// copying every line into another array whenever a preview arrives.
struct ReviewDiff: Sendable {
    struct Section: Sendable {
        let root: String
        let file: ReviewFile
        let header: Int
        let collapsed: Bool
        let display: ReviewPatch.Display
        let message: String?
        let stats: ReviewFile.Stats?
        let canExpand: Bool
        let expanded: Bool
        var sourceReference: String? = nil

        var lines: Range<Int> { (header + 1)..<(header + 1 + display.lines.count) }
        var end: Int { lines.upperBound + (message == nil ? 0 : 1) }

        func line(at row: Int) -> ReviewPatch.Line? {
            lines.contains(row) ? display.lines[row - lines.lowerBound] : nil
        }

        func excerpt(_ rows: IndexSet, includeCode: Bool) -> String? {
            var selected = rows.intersection(IndexSet(integersIn: lines))
            selected.shift(startingAt: lines.lowerBound, by: -lines.lowerBound)
            return display.excerpt(selected, file: file, includeCode: includeCode, sourceReference: sourceReference)
        }
    }

    struct Anchor {
        let file: UUID
        let side: ReviewSource.Side
        let line: Int
        var exact = false
    }

    let id = UUID()
    private(set) var sections: [Section] = []
    private(set) var hunks: [Int] = []
    private(set) var columns = 0
    var sourceSide: ReviewSource.Side? { sections.first?.display.sourceSide }
    var count: Int { sections.last?.end ?? 0 }

    init() {}

    init(root: String, file: ReviewFile, source: ReviewPatch.Display, reference: String? = nil) {
        sections = [
            Section(
                root: root, file: file, header: 0, collapsed: false, display: source,
                message: source.lines.isEmpty ? "Empty file" : nil, stats: nil, canExpand: false, expanded: false,
                sourceReference: reference)
        ]
        columns = source.lines.lazy.map { $0.displayText.utf8.count }.max() ?? 0
        hunks = source.hunks.map { $0 + 1 }
    }

    func anchor(at row: Int, file: UUID, preferring side: ReviewSource.Side) -> Anchor? {
        guard let section = sections.first(where: { $0.file.id == file }) else { return nil }
        let start = section.lines.contains(row) ? row : section.lines.lowerBound
        for row in start..<section.lines.upperBound {
            guard let line = section.line(at: row) else { continue }
            if let number = side.number(line) { return Anchor(file: file, side: side, line: number) }
            let other: ReviewSource.Side = side == .before ? .after : .before
            if let number = other.number(line) { return Anchor(file: file, side: other, line: number) }
        }
        return nil
    }

    func row(for anchor: Anchor) -> Int? {
        guard let section = sections.first(where: { $0.file.id == anchor.file }) else { return nil }
        let side = sourceSide ?? anchor.side
        var best: Int?
        var distance = Int.max
        for (offset, line) in section.display.lines.enumerated() {
            guard let number = side.number(line) else { continue }
            if anchor.exact, number != anchor.line { continue }
            let delta = abs(number - anchor.line)
            if delta < distance {
                best = section.lines.lowerBound + offset
                distance = delta
                if delta == 0 { break }
            }
        }
        return best
    }

    mutating func append(
        root: String, file: ReviewFile, patch: ReviewPatch?, collapsed: Bool, expanded: Bool
    ) {
        let header = count
        var display = ReviewPatch.Display()
        var message: String?
        if !collapsed {
            if let patch {
                display = expanded ? patch.fullFile ?? patch.changes : patch.changes
                message = patch.message
                columns = max(columns, patch.columns)
                hunks.append(contentsOf: display.hunks.map { header + 1 + $0 })
            } else {
                message = "Loading diff…"
            }
        }
        let stats = file.stats ?? (patch?.message == nil ? patch?.stats : nil)
        sections.append(
            Section(
                root: root, file: file, header: header, collapsed: collapsed, display: display, message: message,
                stats: stats, canExpand: patch?.fullFile != nil, expanded: expanded))
    }

    func section(at row: Int) -> Section? {
        sectionIndex(at: row).map { sections[$0] }
    }

    func sectionIndex(at row: Int) -> Int? {
        guard row >= 0, row < count else { return nil }
        var low = 0
        var high = sections.count
        while low < high {
            let mid = (low + high) / 2
            if sections[mid].header <= row { low = mid + 1 } else { high = mid }
        }
        return low - 1
    }

    func matches(_ query: String) -> [Int] {
        var result: [Int] = []
        for section in sections {
            if Task.isCancelled { return [] }
            result.append(contentsOf: section.display.matches(query).map { section.lines.lowerBound + $0 })
        }
        return result
    }

    // Map a row across changes to *other* files, e.g. a preview loading above the viewport.
    func remap(_ row: Int, from prior: ReviewDiff) -> Int? {
        guard let old = prior.section(at: row),
            let new = sections.first(where: { $0.file.id == old.file.id })
        else { return nil }
        if new.expanded != old.expanded || new.collapsed != old.collapsed { return new.header }
        return min(new.end - 1, new.header + row - old.header)
    }

    func remapSelection(_ rows: IndexSet, from prior: ReviewDiff) -> IndexSet {
        guard !rows.isEmpty else { return [] }
        var result = IndexSet()
        let byID = Dictionary(uniqueKeysWithValues: sections.map { ($0.file.id, $0) })
        for old in prior.sections where rows.intersects(integersIn: old.lines) {
            guard let new = byID[old.file.id], old.expanded == new.expanded, new.lines.count == old.lines.count
            else { continue }
            var selected = rows.intersection(IndexSet(integersIn: old.lines))
            selected.shift(startingAt: old.lines.lowerBound, by: new.header - old.header)
            result.formUnion(selected)
        }
        return result
    }
}
