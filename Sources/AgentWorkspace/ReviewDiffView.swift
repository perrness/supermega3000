import SwiftUI

struct ReviewDiffView: View {
    let controller: ReviewController
    let file: ReviewFile
    let visit: UUID
    @ViewState private var patch: ReviewPatch?
    @ViewState private var expanded = false
    @ViewState private var finding = false
    @ViewState private var details = false
    @ViewState private var position = ReviewPosition()

    var body: some View {
        VStack(spacing: 0) {
            fileHeader
            Divider()
            if let patch {
                if let message = patch.message {
                    ContentUnavailableView("No text diff", systemImage: "doc", description: Text(verbatim: message))
                } else {
                    let display = expanded ? (patch.fullFile ?? patch.changes) : patch.changes
                    VStack(spacing: 0) {
                        if finding {
                            ReviewFindBar(display: display, position: position) { finding = false }
                            Divider()
                        }
                        ReviewCodeTable(display: display, columns: patch.columns, position: position) {
                            copy($0, in: display)
                        }
                    }
                    .id(expanded)
                    Divider()
                    controls(display, canExpand: patch.fullFile != nil)
                }
            } else {
                ProgressView("Reading diff...").controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            let result = await controller.patch(file, visit: visit)
            if !Task.isCancelled { patch = result ?? ReviewPatch(message: "Refresh to read this file.") }
        }
    }

    private var fileHeader: some View {
        let browser = controller.browser
        let path =
            if controller.comparisons.count > 1, let current = controller.selectedComparison {
                controller.label(for: current.checkout) + " / " + file.label
            } else {
                file.label
            }
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: path).font(.body.monospaced().weight(.medium))
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(path)
                HStack {
                    Text(verbatim: "\(file.change) · \(file.group.rawValue)")
                        .font(.caption).foregroundStyle(.secondary)
                    if let patch, patch.message == nil { ReviewLineCounts(stats: file.stats ?? patch.stats) }
                }
            }
            Button("File details", systemImage: "info.circle") { details.toggle() }
                .buttonStyle(.borderless).labelStyle(.iconOnly).help("File paths, modes and object IDs")
                .popover(isPresented: $details) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: file.label).bold()
                        if let before = file.before { Text(verbatim: "Before  \(before.mode)  \(before.oid)") }
                        if let after = file.after {
                            let disk = file.group == .unstaged || file.group == .untracked
                            let label = disk ? "Disk (computed)" : "After"
                            Text(verbatim: "\(label)  \(after.mode)  \(after.oid)")
                        }
                    }
                    .font(.callout.monospaced()).textSelection(.enabled).padding().frame(width: 460)
                }
            Spacer(minLength: 0)
            if let patch, patch.message == nil {
                Button("Find in diff", systemImage: "magnifyingglass") { finding.toggle() }
                    .keyboardShortcut("f").labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help("Find in displayed lines (⌘F)")
            }
            if let index = browser.index {
                HStack(spacing: 8) {
                    Button("Previous file", systemImage: "chevron.left") { controller.browser.step(-1) }
                        .keyboardShortcut(.upArrow, modifiers: [.option, .command])
                        .disabled(index == 0).help("Previous file (⌥⌘↑)")
                    Text("\(index + 1) of \(browser.matches.count)").font(.caption.monospacedDigit()).fixedSize()
                    Button("Next file", systemImage: "chevron.right") { controller.browser.step(1) }
                        .keyboardShortcut(.downArrow, modifiers: [.option, .command])
                        .disabled(index + 1 == browser.matches.count).help("Next file (⌥⌘↓)")
                }
                .labelStyle(.iconOnly).controlSize(.small)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private struct ReviewFindBar: View {
        let display: ReviewPatch.Display
        let position: ReviewPosition
        let close: () -> Void
        @FocusState private var focused: Bool
        @ViewState private var query = ""
        @ViewState private var matches: [Int] = []
        @ViewState private var index = 0

        var body: some View {
            HStack {
                TextField("Find in displayed lines", text: $query)
                    .textFieldStyle(.roundedBorder).focused($focused).disableAutocorrection(true)
                    .onSubmit { select(index + 1) }
                    .onExitCommand(perform: close)
                if !query.isEmpty {
                    Text(matches.isEmpty ? "No matches" : "\(index + 1) of \(matches.count)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Button("Previous match", systemImage: "chevron.up") { select(index - 1) }
                    .keyboardShortcut("g", modifiers: [.command, .shift]).disabled(matches.isEmpty)
                Button("Next match", systemImage: "chevron.down") { select(index + 1) }
                    .keyboardShortcut("g").disabled(matches.isEmpty)
                Button("Close find", systemImage: "xmark", action: close).buttonStyle(.borderless)
            }
            .labelStyle(.iconOnly).controlSize(.small).padding(8)
            .onAppear { focused = true }
            .task(id: query) {
                matches = []
                guard !query.isEmpty else { return }
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                let results = await Task.detached { [display, query] in display.matches(query) }.value
                guard !Task.isCancelled else { return }
                matches = results
                select(0)
            }
        }

        private func select(_ next: Int) {
            guard let table = position.table, !matches.isEmpty else { return }
            index = (next + matches.count) % matches.count
            let row = matches[index]
            position.hunk = display.hunks.lastIndex { $0 <= row } ?? 0
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
        }
    }

    private func controls(_ display: ReviewPatch.Display, canExpand: Bool) -> some View {
        HStack(spacing: 10) {
            if display.hunks.count > 1 {
                Button("Previous hunk", systemImage: "chevron.up") { position.move(-1, in: display) }
                    .labelStyle(.iconOnly).disabled(position.hunk == 0).help("Previous change")
                Text("Hunk \(position.hunk + 1) of \(display.hunks.count)").monospacedDigit().fixedSize()
                Button("Next hunk", systemImage: "chevron.down") { position.move(1, in: display) }
                    .labelStyle(.iconOnly).disabled(position.hunk + 1 == display.hunks.count).help("Next change")
            }
            if canExpand {
                Toggle("Full context", isOn: $expanded).toggleStyle(.button).fixedSize()
                    .help("Include unchanged lines throughout the file")
                    .onChange(of: expanded) {
                        position.selection = []
                        position.copied = false
                    }
            }
            Spacer(minLength: 0)
            if position.copied {
                Label("Copied with line numbers", systemImage: "checkmark").foregroundStyle(.secondary)
            } else if position.selection.isEmpty {
                ViewThatFits(in: .horizontal) {
                    Text("Select lines with Shift-click. ⌘C includes the path and line numbers.")
                    Text("Shift-click a range · ⌘C")
                }
                .foregroundStyle(.secondary)
            } else {
                Text("\(position.selection.count) selected").foregroundStyle(.secondary)
            }
            Button("Copy for Agent", systemImage: "doc.on.doc") { copy(position.selection, in: display) }
                .disabled(
                    position.selection.isEmpty || controller.selectedComparison?.problem != nil || controller.busy
                )
                .help("Copy selected lines with file paths and line numbers (⌘C). Nothing is sent to the terminal.")
                .fixedSize()
        }
        .font(.caption).controlSize(.small).padding(10).background(.bar)
    }

    private func copy(_ rows: IndexSet, in display: ReviewPatch.Display) {
        position.copied = controller.copyLines(rows, in: display, file: file, visit: visit)
    }
}

@MainActor @Observable
private final class ReviewPosition {
    var selection = IndexSet()
    var hunk = 0
    var copied = false
    @ObservationIgnored weak var table: NSTableView?

    func move(_ delta: Int, in display: ReviewPatch.Display) {
        guard display.hunks.indices.contains(hunk + delta), let table else { return }
        hunk += delta
        table.deselectAll(nil)
        table.scroll(table.rect(ofRow: display.hunks[hunk]).origin)
    }
}

// Reuse just the visible rows, including when a file is entirely new or rewritten.
private struct ReviewCodeTable: NSViewRepresentable {
    let display: ReviewPatch.Display
    let columns: Int
    let position: ReviewPosition
    let copy: (IndexSet) -> Void

    final class Table: NSTableView {
        var copyLines: ((IndexSet) -> Void)?

        @objc func copy(_ sender: Any?) { copyLines?(selectedRowIndexes) }
    }

    final class Row: NSTableRowView {
        var shade: NSColor = .clear

        override func drawBackground(in dirtyRect: NSRect) {
            super.drawBackground(in: dirtyRect)
            shade.setFill()
            dirtyRect.fill(using: .sourceOver)
            NSColor.labelColor.withAlphaComponent(0.04).setFill()
            NSRect(x: 0, y: 0, width: 110, height: bounds.height).fill(using: .sourceOver)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let table = Table()
        table.setAccessibilityLabel("Code changes, old and new line numbers")
        table.headerView = nil
        table.style = .plain
        table.rowHeight = 21
        table.intercellSpacing = .zero
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let gutter = NSTableColumn(identifier: .init("numbers"))
        gutter.width = 116
        gutter.resizingMask = []
        table.addTableColumn(gutter)
        let code = NSTableColumn(identifier: .init("code"))
        code.minWidth = max(260, CGFloat(columns + 2) * 8)
        code.width = code.minWidth
        table.addTableColumn(code)
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        table.copyLines = copy
        scroll.documentView = table
        position.table = table
        table.reloadData()
        table.scroll(table.rect(ofRow: display.hunks[position.hunk]).origin)
        NotificationCenter.default.addObserver(
            context.coordinator, selector: #selector(Coordinator.scrolled),
            name: NSScrollView.didLiveScrollNotification, object: scroll)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, NSTableViewDelegate, NSTableViewDataSource {
        private let source: ReviewCodeTable
        private let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        private let numbers = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

        init(_ source: ReviewCodeTable) { self.source = source }

        func numberOfRows(in tableView: NSTableView) -> Int { source.display.lines.count }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let id = NSUserInterfaceItemIdentifier("row")
            let view = tableView.makeView(withIdentifier: id, owner: nil) as? Row ?? Row()
            view.identifier = id
            switch source.display.lines[row].sign {
            case "+": view.shade = .systemGreen.withAlphaComponent(0.14)
            case "-": view.shade = .systemRed.withAlphaComponent(0.14)
            case "": view.shade = .systemBlue.withAlphaComponent(0.08)
            default: view.shade = .clear
            }
            return view
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let id = column?.identifier else { return nil }
            let line = source.display.lines[row]
            let label =
                tableView.makeView(withIdentifier: id, owner: nil) as? NSTextField
                ?? NSTextField(labelWithString: "")
            label.identifier = id
            label.lineBreakMode = .byClipping
            label.maximumNumberOfLines = 1
            if id.rawValue == "numbers" {
                func number(_ value: Int?) -> String {
                    let digits = value.map(String.init) ?? ""
                    return String(repeating: " ", count: 6 - digits.count) + digits
                }
                label.font = numbers
                label.stringValue = "\(number(line.old)) \(number(line.new))  \(line.sign)"
                switch line.sign {
                case "+": label.textColor = .systemGreen
                case "-": label.textColor = .systemRed
                default: label.textColor = .secondaryLabelColor
                }
            } else {
                label.font = font
                label.stringValue = line.displayText
                label.textColor = line.isCode ? .labelColor : .systemBlue
            }
            return label
        }

        func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
            proposed.filteredIndexSet { source.display.lines[$0].isCode }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard let table = notification.object as? NSTableView else { return }
            source.position.selection = table.selectedRowIndexes
            source.position.copied = false
        }

        @objc func scrolled() {
            guard let table = source.position.table else { return }
            let first = table.rows(in: table.visibleRect).location
            source.position.hunk = source.display.hunks.lastIndex { $0 <= first } ?? 0
        }
    }
}
