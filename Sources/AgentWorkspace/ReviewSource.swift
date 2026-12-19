import Foundation
import TreeSitter
import TreeSitterCSharp
import TreeSitterJava
import TreeSitterKotlin

struct ReviewSource: Sendable {
    enum Side: String, CaseIterable, Identifiable, Sendable {
        case before = "Before"
        case after = "After"

        var id: Self { self }
        func path(_ file: ReviewFile) -> String { self == .before ? file.oldName ?? file.name : file.name }
        func number(_ line: ReviewPatch.Line) -> Int? { self == .before ? line.old : line.new }
    }

    struct Method: Identifiable, Hashable, Sendable {
        let name: String
        let bytes: Range<Int>
        let lines: ClosedRange<Int>
        var id: Range<Int> { bytes }
    }

    struct Version: Sendable {
        let changed: IndexSet
        let display: ReviewPatch.Display
        let methods: [Method]
        let methodProblem: String?

        func focus(_ method: Method?) -> ReviewPatch.Display {
            guard let method else { return display }
            let offset = method.lines.lowerBound - 1
            let range = offset..<method.lines.upperBound
            return ReviewPatch.Display(sourceSide: display.sourceSide, lines: Array(display.lines[range]),
                hunks: display.hunks.filter { range.contains($0) }.map { $0 - offset })
        }

        func change(in method: Method) -> Int {
            let first = changed.integerGreaterThanOrEqualTo(method.lines.lowerBound)
            return first.flatMap { method.lines.contains($0) ? $0 : nil } ?? method.lines.lowerBound
        }
    }

    let before: Version?
    let after: Version?

    subscript(side: Side) -> Version? { side == .before ? before : after }

    init(file: ReviewFile, before: Data, after: Data, disk: Data?) throws {
        let left = try ReviewPatch.lines(before)
        let right = try ReviewPatch.lines(disk ?? after)
        try ReviewPatch.checkLineCount(left.count + right.count)
        let changes = try ReviewPatch(before, after).changes.lines
        let removed = IndexSet(changes.filter { $0.new == nil }.compactMap(\.old))
        let added = IndexSet(changes.filter { $0.old == nil }.compactMap(\.new))
        self.before = if file.before != nil {
            try Self.version(.before, file: file, data: before, lines: left, changed: removed)
        } else { nil }
        self.after = if (file.disk.map { $0.version } ?? file.after) != nil {
            try Self.version(.after, file: file, data: disk ?? after, lines: right, changed: added)
        } else { nil }
    }

    private static func version(
        _ side: Side, file: ReviewFile, data: Data, lines: [Data], changed: IndexSet
    ) throws -> Version {
        var rows: [ReviewPatch.Line] = []
        var starts: [Int] = []
        var offset = 0
        for (index, bytes) in lines.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            let number = index + 1
            let sign = changed.contains(number) ? (side == .before ? "-" : "+") : " "
            let text = String(decoding: bytes.last == 10 ? bytes.dropLast() : bytes, as: UTF8.self)
            rows.append(.init(old: side == .before ? number : nil, new: side == .after ? number : nil,
                text: text, sign: sign))
            starts.append(offset)
            offset += bytes.count
        }
        let display = ReviewPatch.Display(sourceSide: side, lines: rows, hunks: changed.rangeView.map { $0.lowerBound - 1 })
        do {
            let methods = try ReviewMethodParser.methods(in: data, path: side.path(file), lineStarts: starts)
            return Version(changed: changed, display: display, methods: methods.filter { changed.intersects(integersIn: $0.lines.lowerBound..<($0.lines.upperBound + 1)) },
                methodProblem: nil)
        } catch let error as WorkspaceError {
            return Version(changed: changed, display: display, methods: [], methodProblem: error.message)
        }
    }
}

enum ReviewMethodParser {
    private static let incomplete = WorkspaceError("Method navigation is unavailable because parsing did not complete. Use the source or diff.")

    static func methods(in data: Data, path: String, lineStarts: [Int]) throws -> [ReviewSource.Method] {
        let language: OpaquePointer?
        let declarations: Set<String>
        let fileExtension = (path as NSString).pathExtension.lowercased()
        var inputData = data
        switch fileExtension {
        case "java":
            language = tree_sitter_java()
            declarations = ["method_declaration", "constructor_declaration", "compact_constructor_declaration"]
        case "kt", "kts":
            language = tree_sitter_kotlin()
            // The Kotlin scanner's annotation lookahead needs a newline before EOF.
            // Keep the sentinel out of the source rows and reject spans outside the original bytes.
            if data.last != 10 { inputData.append(10) }
            declarations = ["function_declaration", "primary_constructor", "secondary_constructor"]
        case "cs":
            language = tree_sitter_c_sharp()
            declarations = ["method_declaration", "constructor_declaration", "local_function_statement",
                "operator_declaration", "conversion_operator_declaration", "destructor_declaration"]
        default:
            throw WorkspaceError("Method navigation supports Java, Kotlin and C#. Use the source or diff.")
        }
        try Task.checkCancellation()
        guard let parser = ts_parser_new() else { throw incomplete }
        defer { ts_parser_delete(parser) }
        guard ts_parser_set_language(parser, language) else { throw incomplete }
        var deadline = ContinuousClock.now + .milliseconds(750)
        let tree = withUnsafeMutablePointer(to: &deadline) { deadline in
            inputData.withUnsafeBytes { contents in
                let input = TSInput(payload: nil, read: {
                    payload, offset, _, length in
                    let input = payload!.assumingMemoryBound(to: SourceInput.self).pointee
                    let remaining = input.bytes.count - Int(offset)
                    length?.pointee = UInt32(max(0, remaining))
                    return remaining > 0 ? input.bytes.baseAddress?.advanced(by: Int(offset))
                        .assumingMemoryBound(to: CChar.self) : nil
                }, encoding: TSInputEncodingUTF8, decode: nil)
                var buffer = SourceInput(bytes: contents)
                return withUnsafeMutablePointer(to: &buffer) { buffer in
                    var input = input
                    input.payload = UnsafeMutableRawPointer(buffer)
                    let options = TSParseOptions(payload: UnsafeMutableRawPointer(deadline), progress_callback: { state in
                        Task.isCancelled || ContinuousClock.now >= state!.pointee.payload
                            .assumingMemoryBound(to: ContinuousClock.Instant.self).pointee
                    })
                    return ts_parser_parse_with_options(parser, nil, input, options)
                }
            }
        }
        defer { if let tree { ts_tree_delete(tree) } }
        try Task.checkCancellation()
        guard let tree, ContinuousClock.now < deadline else { throw incomplete }
        let root = ts_tree_root_node(tree)
        guard !ts_node_has_error(root) else { throw incomplete }
        var cursor = ts_tree_cursor_new(root)
        defer { ts_tree_cursor_delete(&cursor) }

        func line(_ offset: Int) -> Int {
            var low = 0
            var high = lineStarts.count
            while low < high {
                let mid = (low + high) / 2
                if lineStarts[mid] <= offset { low = mid + 1 } else { high = mid }
            }
            return low
        }

        var methods: [ReviewSource.Method] = []
        var visited = 0
        repeat {
            if visited.isMultiple(of: 256) {
                try Task.checkCancellation()
                guard visited < 500_000, ContinuousClock.now < deadline else { throw incomplete }
            }
            visited += 1
            let node = ts_tree_cursor_current_node(&cursor)
            let kind = String(cString: ts_node_type(node))
            let endByte = declarations.contains(kind) ? ts_node_end_byte(node)
                : try primaryConstructorEnd(node, kind: kind, fileExtension: fileExtension, deadline: deadline)
            if let endByte {
                let start = Int(ts_node_start_byte(node))
                let end = Int(endByte)
                guard start < end, end <= data.count else { throw incomplete }
                let name = ts_node_child_by_field_name(node, "name", 4)
                let label: String
                if !ts_node_is_null(name) {
                    let first = Int(ts_node_start_byte(name))
                    let last = Int(ts_node_end_byte(name))
                    guard start <= first, first < last, last <= end else { throw incomplete }
                    label = ReviewFile.display(String(decoding: data[first..<last].prefix(256), as: UTF8.self))
                } else {
                    label = kind.contains("constructor") ? "constructor" : kind.replacingOccurrences(of: "_declaration", with: "")
                }
                methods.append(.init(name: label, bytes: start..<end, lines: line(start)...line(end - 1)))
            }
            if ts_tree_cursor_goto_first_child(&cursor) { continue }
            while !ts_tree_cursor_goto_next_sibling(&cursor) {
                if !ts_tree_cursor_goto_parent(&cursor) { return methods }
            }
        } while true
    }

    private static func primaryConstructorEnd(
        _ node: TSNode, kind: String, fileExtension: String, deadline: ContinuousClock.Instant
    ) throws -> UInt32? {
        guard fileExtension == "cs", ["class_declaration", "struct_declaration", "record_declaration"].contains(kind)
        else { return nil }
        var cursor = ts_tree_cursor_new(node)
        defer { ts_tree_cursor_delete(&cursor) }
        guard ts_tree_cursor_goto_first_child(&cursor) else { return nil }

        var hasParameters = false
        var headerEnd = ts_node_start_byte(node)
        var visited = 0
        repeat {
            if visited.isMultiple(of: 256) {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw incomplete }
            }
            visited += 1
            let child = ts_tree_cursor_current_node(&cursor)
            if ts_node_is_extra(child) { continue }
            let childKind = String(cString: ts_node_type(child))
            if childKind == "declaration_list" { return hasParameters ? headerEnd : nil }
            if childKind == "parameter_list" { hasParameters = true }
            headerEnd = ts_node_end_byte(child)
        } while ts_tree_cursor_goto_next_sibling(&cursor)
        return hasParameters ? ts_node_end_byte(node) : nil
    }

    private struct SourceInput {
        let bytes: UnsafeRawBufferPointer
    }
}
