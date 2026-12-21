import SwiftUI

// A single virtualized table keeps selection, keyboard navigation and scrolling continuous
// across files. Only the visible rows need AppKit views, even for a large rewrite.
struct ReviewCodeTable: NSViewRepresentable {
    static let headerHeight: CGFloat = 40
    static let splitHeaderHeight: CGFloat = 60
    let controller: ReviewController
    let diff: ReviewDiff
    let navigation: UUID
    var modeNavigation: UUID? = nil
    var landing: Int? = nil
    let position: ReviewPosition
    let width: CGFloat
    let wrap: Bool
    var sideBySide = false
    let copy: (IndexSet) -> Void
    let ask: ((IndexSet) -> Void)?
    var preparePrompt: ((ReviewIntent, IndexSet) -> Void)?

    final class Table: NSTableView {
        weak var coordinator: Coordinator?

        var reviewDocument: UUID? { coordinator?.source.diff.id }

        var rawSelection: IndexSet { coordinator?.rawSelection(in: self) ?? [] }

        override func mouseDown(with event: NSEvent) {
            coordinator?.beginOrdinarySelection(in: self, at: row(at: convert(event.locationInWindow, from: nil)))
            super.mouseDown(with: event)
        }

        override func keyDown(with event: NSEvent) {
            if event.specialKey == .upArrow || event.specialKey == .downArrow {
                coordinator?.beginOrdinarySelection(in: self, at: selectedRow)
            }
            super.keyDown(with: event)
        }

        @objc private func preparePrompt(_ sender: NSMenuItem) {
            guard let intent = sender.representedObject as? ReviewIntent else { return }
            coordinator?.source.preparePrompt?(intent, rawSelection)
        }

        func keyboardSelectionMenu(for event: NSEvent) -> NSMenu? {
            let shortcut = ContextShortcut.reviewActions
            let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
            guard modifiers == shortcut.appKitModifiers,
                event.charactersIgnoringModifiers?.uppercased() == shortcut.appKitKey,
                window?.firstResponder === self
            else { return nil }
            return selectionMenu()
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard let menu = keyboardSelectionMenu(for: event) else { return super.performKeyEquivalent(with: event) }
            let rect = visibleRect.intersection(rect(ofRow: selectedRow))
            let anchor = rect.isEmpty ? visibleRect : rect
            menu.popUp(positioning: nil, at: NSPoint(x: anchor.minX + 80, y: anchor.maxY), in: self)
            return true
        }

        @objc func copy(_ sender: Any?) { coordinator?.source.copy(rawSelection) }
        @objc func addToChat(_ sender: Any?) { coordinator?.source.ask?(rawSelection) }

        override func menu(for event: NSEvent) -> NSMenu? {
            let row = row(at: convert(event.locationInWindow, from: nil))
            guard coordinator?.isSelectable(row) == true
            else { return nil }
            if !selectedRowIndexes.contains(row) {
                selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
            return selectionMenu()
        }

        func selectionMenu() -> NSMenu? {
            guard let source = coordinator?.source, !selectedRowIndexes.isEmpty else { return nil }
            let menu = NSMenu()
            if source.preparePrompt != nil {
                for intent in ReviewIntent.allCases {
                    let item = menu.addItem(
                        withTitle: intent.rawValue, action: #selector(preparePrompt(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = intent
                }
                menu.addItem(.separator())
            }
            if source.ask != nil {
                menu.addItem(withTitle: "Add to Chat", action: #selector(addToChat(_:)), keyEquivalent: "l").target =
                    self
            }
            menu.addItem(withTitle: "Copy with Line Numbers", action: #selector(copy(_:)), keyEquivalent: "c").target =
                self
            return menu
        }
    }

    final class Row: NSTableRowView {
        var shade: NSColor = .clear
        var fileHeader = false
        var split = false

        override func drawBackground(in dirtyRect: NSRect) {
            super.drawBackground(in: dirtyRect)
            shade.setFill()
            dirtyRect.fill(using: .sourceOver)
            if fileHeader {
                NSColor.separatorColor.setFill()
                NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
                NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
            } else if !split {
                NSColor.labelColor.withAlphaComponent(0.04).setFill()
                NSRect(x: 0, y: 0, width: 80, height: bounds.height).fill(using: .sourceOver)
            }
        }

        override func drawSelection(in dirtyRect: NSRect) {
            NSColor.controlAccentColor.withAlphaComponent(0.24).setFill()
            dirtyRect.fill(using: .sourceOver)
            NSColor.controlAccentColor.setFill()
            NSRect(x: 0, y: 0, width: 3, height: bounds.height).fill()
        }

        override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.clipsToBounds = true
        let table = Table()
        table.setAccessibilityLabel("Review code with original line numbers")
        table.headerView = nil
        table.style = .plain
        table.floatsGroupRows = true
        table.backgroundColor = .clear
        table.rowHeight = 21
        table.intercellSpacing = .zero
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let gutter = NSTableColumn(identifier: .init("numbers"))
        gutter.width = 100
        gutter.resizingMask = []
        table.addTableColumn(gutter)
        let code = NSTableColumn(identifier: .init("code"))
        table.addTableColumn(code)
        table.coordinator = context.coordinator
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        scroll.documentView = table
        position.table = table
        context.coordinator.configureWidth(table)
        table.reloadData()
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            context.coordinator, selector: #selector(Coordinator.scrolled),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? Table else { return }
        context.coordinator.update(self, table: table)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDelegate, NSTableViewDataSource {
        fileprivate var source: ReviewCodeTable
        private let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        private let numbers = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        private let measure = NSTextFieldCell(textCell: "")
        private var updating = false
        private var pendingScroll = false
        private var scrollTarget: Int?
        private var trackScroll = false
        private var waitingForPreview: UUID?
        private var rows: ReviewDiffRows
        private var specificHit: Int?
        private var restoredSelection: (raw: IndexSet, visual: IndexSet)?
        private var split: Bool { source.sideBySide && source.diff.sourceSide == nil }
        private var headerHeight: CGFloat { split ? ReviewCodeTable.splitHeaderHeight : ReviewCodeTable.headerHeight }

        func rawSelection(in table: NSTableView) -> IndexSet {
            let selected = table.selectedRowIndexes
            if let specificHit, selected.count == 1, rows.visual(for: specificHit) == selected.first {
                return IndexSet(integer: specificHit)
            }
            if let restoredSelection, selected == restoredSelection.visual { return restoredSelection.raw }
            return rows.rawSelection(selected)
        }

        func isSelectable(_ visual: Int) -> Bool {
            guard let raw = rows.raw(at: visual) else { return false }
            return source.diff.section(at: raw)?.line(at: raw)?.isCode == true
        }

        func beginOrdinarySelection(in table: NSTableView, at visual: Int) {
            guard isSelectable(visual), specificHit != nil || restoredSelection != nil else { return }
            restoredSelection = nil
            setFindHit(nil, in: table)
            syncPosition()
        }

        private func setFindHit(_ next: Int?, in table: NSTableView) {
            let previous = specificHit
            specificHit = next
            for raw in [previous, next].compactMap({ $0 }) {
                guard let visual = rows.visual(for: raw), visual < table.numberOfRows,
                    let cell = table.view(atColumn: 1, row: visual, makeIfNecessary: false) as? SplitCodeCell
                else { continue }
                cell.highlight(rows.pair(at: visual), hit: next)
            }
        }

        init(_ source: ReviewCodeTable) {
            self.source = source
            rows = ReviewDiffRows(source.diff, sideBySide: source.sideBySide && source.diff.sourceSide == nil)
            measure.font = font
            measure.wraps = true
            measure.lineBreakMode = .byWordWrapping
        }

        func configureWidth(_ table: NSTableView) {
            let gutter = table.tableColumns[0]
            let code = table.tableColumns[1]
            gutter.isHidden = split
            let lineWidth = source.wrap ? 100 : max(180, CGFloat(source.diff.columns + 2) * 7.5)
            code.minWidth = split ? 2 * ((source.wrap ? 60 : lineWidth) + SplitCodeCell.gutter) : lineWidth
            code.width = max(code.minWidth, source.width - (split ? 0 : gutter.width))
        }

        func update(_ next: ReviewCodeTable, table: Table) {
            let old = source
            source = next
            let projectionChanged = old.diff.id != next.diff.id || old.sideBySide != next.sideBySide
            let reload = projectionChanged || old.wrap != next.wrap
            let resize = old.width != next.width
            let modeChanged = old.modeNavigation != next.modeNavigation
            let navigate = old.navigation != next.navigation || modeChanged
            let sourceChanged =
                old.diff.id != next.diff.id && (old.diff.sourceSide != nil || next.diff.sourceSide != nil)
            let file = next.controller.browser.selection
            let target = next.diff.sections.first { $0.file.id == file }
            if modeChanged {
                waitingForPreview = target?.message == "Loading diff…" && next.landing == nil ? file : nil
            } else if old.navigation != next.navigation || waitingForPreview != file {
                waitingForPreview = nil
            }
            let landing =
                modeChanged || sourceChanged || (waitingForPreview != nil && target?.message != "Loading diff…")
                ? next.landing : nil
            if landing != nil || target?.message != "Loading diff…" { waitingForPreview = nil }
            guard reload || navigate || resize || landing != nil else { return }
            updating = true
            defer { updating = false }

            let first = table.rows(in: table.visibleRect).location
            let origin = table.visibleRect.origin
            let firstRaw = rows.raw(at: first)
            let offset = first < table.numberOfRows ? origin.y - table.rect(ofRow: first).minY : 0
            if reload {
                let oldSelection = rawSelection(in: table)
                let selection =
                    old.diff.id == next.diff.id
                    ? oldSelection : next.diff.remapSelection(oldSelection, from: old.diff)
                if projectionChanged {
                    rows = ReviewDiffRows(next.diff, sideBySide: split)
                }
                if specificHit != nil { specificHit = selection.first }
                let visual = rows.visualSelection(selection)
                restoredSelection = rows.rawSelection(visual) == selection ? nil : (selection, visual)
                configureWidth(table)
                table.reloadData()
                table.selectRowIndexes(visual, byExtendingSelection: false)
            } else if resize {
                configureWidth(table)
                if next.wrap {
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = 0
                        table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<table.numberOfRows))
                    }
                }
            }
            if let row = landing {
                reveal(row, selecting: false)
                return
            } else if navigate || sourceChanged {
                restoredSelection = nil
                setFindHit(nil, in: table)
                table.deselectAll(nil)
                if let target, let visual = rows.visual(for: target.header) {
                    table.scroll(table.rect(ofRow: visual).origin)
                }
            } else if let firstRaw, let row = next.diff.remap(firstRaw, from: old.diff),
                let visual = rows.visual(for: row)
            {
                // A wrapped line can be taller than the window. Its offset would skip
                // past the entire next file when the pinned header collapses this one.
                let rect = table.rect(ofRow: visual)
                let becameHeader =
                    next.diff.section(at: row)?.header == row
                    && old.diff.section(at: firstRaw)?.header != firstRaw
                let inset = becameHeader || offset >= rect.height ? 0 : offset
                table.scroll(NSPoint(x: origin.x, y: max(0, rect.minY + inset)))
            } else if let target, let visual = rows.visual(for: target.header) {
                table.scroll(table.rect(ofRow: visual).origin)
            }
            syncPosition(target: navigate ? target?.lines.first : nil)
        }

        // Keep the intended destination even when there isn't enough content below it to
        // scroll it to the top. Several short changes may share the same viewport.
        func visibleAnchor(preferring side: ReviewSource.Side) -> Int? {
            guard let table = source.position.table else { return nil }
            let visible = table.visibleRect
            let content = table.row(at: NSPoint(x: visible.minX, y: visible.minY + headerHeight))
            let visual = content >= 0 ? content : table.rows(in: visible).location
            return rows.raw(at: visual, preferring: side)
        }

        func reveal(_ row: Int, selecting: Bool) {
            guard let table = source.position.table, let section = source.diff.section(at: row),
                let visual = rows.visual(for: row)
            else { return }
            updating = true
            defer { updating = false }
            restoredSelection = nil
            if selecting {
                table.selectRowIndexes(IndexSet(integer: visual), byExtendingSelection: false)
                setFindHit(row, in: table)
            } else {
                setFindHit(nil, in: table)
                table.deselectAll(nil)
            }
            let rect = table.rect(ofRow: visual)
            let top = table.visibleRect.minY + headerHeight
            if !selecting || rect.minY < top || rect.maxY > table.visibleRect.maxY {
                table.scroll(NSPoint(x: 0, y: max(0, rect.minY - headerHeight)))
            }
            if source.diff.sourceSide == nil, section.file.id != source.controller.browser.selection {
                source.controller.browser.track(section.file.id)
            }
            syncPosition(target: row)
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
            guard let raw = rows.raw(at: row) else { return false }
            return source.diff.section(at: raw)?.header == raw
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard let raw = rows.raw(at: row), let section = source.diff.section(at: raw) else { return 21 }
            if raw == section.header { return headerHeight }
            let width = tableView.tableColumns[1].width
            if let pair = rows.pair(at: row) {
                let before = pair.before.flatMap(section.line(at:))
                let after = pair.after.flatMap(section.line(at:))
                let codeWidth = width / 2 - SplitCodeCell.gutter - 6
                return max(height(before, width: codeWidth), height(after, width: codeWidth))
            }
            return height(section.line(at: raw), width: width - 6, message: section.message)
        }

        private func height(_ line: ReviewPatch.Line?, width: CGFloat, message: String? = nil) -> CGFloat {
            let base: CGFloat = line.map { $0.isCode ? 21 : 26 } ?? (message == nil ? 21 : 36)
            guard source.wrap || message != nil, let text = line?.displayText ?? message,
                CGFloat(text.utf8.count) * 8 > width
            else { return base }
            measure.stringValue = text
            let size = measure.cellSize(forBounds: NSRect(x: 0, y: 0, width: max(width, 1), height: 1_000_000))
            return max(base, ceil(size.height) + 6)
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            guard let raw = rows.raw(at: row), let section = source.diff.section(at: raw) else { return nil }
            let id = NSUserInterfaceItemIdentifier("row")
            let view = tableView.makeView(withIdentifier: id, owner: nil) as? Row ?? Row()
            view.identifier = id
            view.fileHeader = section.header == raw
            view.split = split
            switch rows.pair(at: row) == nil ? section.line(at: raw)?.sign : nil {
            case "+": view.shade = .systemGreen.withAlphaComponent(0.14)
            case "-": view.shade = .systemRed.withAlphaComponent(0.14)
            case "": view.shade = .systemBlue.withAlphaComponent(0.08)
            default: view.shade = view.fileHeader ? .windowBackgroundColor : .clear
            }
            return view
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let raw = rows.raw(at: row), let section = source.diff.section(at: raw) else { return nil }
            if raw == section.header {
                let id = NSUserInterfaceItemIdentifier("file")
                let item = tableView.makeView(withIdentifier: id, owner: nil) as? FileHeaderCell ?? FileHeaderCell()
                item.identifier = id
                item.show(section, controller: source.controller, visible: tableView.visibleRect, split: split)
                return item
            }
            guard let id = column?.identifier else { return nil }
            if let pair = rows.pair(at: row), id.rawValue == "code" {
                let identifier = NSUserInterfaceItemIdentifier("split code")
                let cell =
                    tableView.makeView(withIdentifier: identifier, owner: nil) as? SplitCodeCell ?? SplitCodeCell()
                cell.identifier = identifier
                cell.show(pair, in: section, wrap: source.wrap, font: font, numbers: numbers, hit: specificHit)
                return cell
            }
            let label =
                tableView.makeView(withIdentifier: id, owner: nil) as? NSTextField ?? NSTextField(labelWithString: "")
            label.identifier = id
            let wrap = id.rawValue == "code" && (source.wrap || section.message != nil)
            label.cell?.wraps = wrap
            label.lineBreakMode = wrap ? .byWordWrapping : .byClipping
            label.maximumNumberOfLines = wrap ? 0 : 1
            guard let line = section.line(at: raw) else {
                label.font = .systemFont(ofSize: 12)
                label.textColor = .secondaryLabelColor
                label.stringValue = id.rawValue == "numbers" ? "" : section.message ?? ""
                label.toolTip = section.message
                return label
            }
            label.toolTip = nil
            if id.rawValue == "numbers" {
                func number(_ value: Int?) -> String {
                    let digits = value.map(String.init) ?? ""
                    return String(repeating: " ", count: max(0, 5 - digits.count)) + digits
                }
                label.font = numbers
                label.stringValue = "\(number(line.old)) \(number(line.new))  \(line.sign)"
                switch line.sign {
                case "+": label.textColor = ReviewCodeStyle.addition
                case "-": label.textColor = ReviewCodeStyle.deletion
                default: label.textColor = .secondaryLabelColor
                }
            } else {
                let path = section.display.sourceSide?.path(section.file) ?? section.file.name
                label.attributedStringValue = ReviewCodeStyle.attributed(line, path: path, font: font)
            }
            return label
        }

        func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
            proposed.filteredIndexSet { isSelectable($0) }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table = notification.object as? NSTableView else { return }
            restoredSelection = nil
            setFindHit(nil, in: table)
            source.position.selection = rawSelection(in: table)
            source.position.document = source.diff.id
            source.position.receipt = nil
            if let raw = rows.raw(at: table.selectedRow), let section = source.diff.section(at: raw) {
                if source.diff.sourceSide == nil, section.file.id != source.controller.browser.selection {
                    source.controller.browser.track(section.file.id)
                }
                source.position.hunk = source.diff.hunks.lastIndex { $0 <= raw } ?? 0
            }
        }

        @objc func scrolled() {
            guard !updating else { return }
            syncPosition(trackScroll: true)
        }

        // Defer SwiftUI writes until AppKit has finished laying out and floating the group rows.
        private func syncPosition(trackScroll: Bool = false, target: Int? = nil) {
            self.trackScroll = trackScroll
            scrollTarget = target
            guard !pendingScroll else { return }
            pendingScroll = true
            Task { @MainActor [weak self] in
                guard let self, let table = source.position.table else { return }
                pendingScroll = false
                let isDiff = source.diff.sourceSide == nil
                guard table.coordinator === self,
                    !isDiff || source.diff.id == source.controller.browser.diff.id
                else { return }
                let visible = table.visibleRect
                table.enumerateAvailableRowViews { view, _ in
                    for case let header as FileHeaderCell in view.subviews { header.align(to: visible) }
                }
                let atEnd = visible.minY > 0 && visible.maxY >= table.bounds.maxY - 1
                let visibleRows = table.rows(in: visible)
                let first = rows.raw(at: visibleRows.location)
                let content = table.row(at: NSPoint(x: visible.minX, y: visible.minY + headerHeight))
                let anchor = scrollTarget ?? (atEnd ? source.diff.count - 1 : rows.raw(at: content) ?? first ?? 0)
                if isDiff, self.trackScroll, let row = atEnd ? anchor : first,
                    let section = source.diff.section(at: row),
                    section.file.id != source.controller.browser.selection
                {
                    source.controller.browser.track(section.file.id)
                }
                if isDiff, let viewport = source.controller.browser.viewport, visibleRows.length > 0,
                    let first, let last = rows.raw(at: NSMaxRange(visibleRows) - 1),
                    let start = source.diff.sectionIndex(at: first),
                    let end = source.diff.sectionIndex(at: last),
                    viewport != start..<(end + 1)
                {
                    source.controller.browser.showSections(start..<(end + 1))
                }
                if self.trackScroll || scrollTarget != nil || source.position.document != source.diff.id {
                    let hunk = source.diff.hunks.lastIndex { $0 <= anchor } ?? 0
                    if source.position.hunk != hunk { source.position.hunk = hunk }
                }
                if source.position.document != source.diff.id { source.position.document = source.diff.id }
                let selection = rawSelection(in: table)
                if source.position.selection != selection {
                    source.position.selection = selection
                    source.position.receipt = nil
                }
            }
        }
    }
}

private final class SplitCodeCell: NSView {
    static let gutter: CGFloat = 62
    private let before = Half()
    private let after = Half()

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        addSubview(before)
        addSubview(after)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func layout() {
        super.layout()
        let middle = floor(bounds.width / 2)
        before.frame = NSRect(x: 0, y: 0, width: middle, height: bounds.height)
        after.frame = NSRect(x: middle, y: 0, width: bounds.width - middle, height: bounds.height)
    }

    func show(
        _ pair: ReviewDiffRows.Pair, in section: ReviewDiff.Section, wrap: Bool,
        font: NSFont, numbers: NSFont, hit: Int?
    ) {
        before.show(
            pair.before.flatMap(section.line(at:)), side: .before, file: section.file,
            wrap: wrap, font: font, numbers: numbers)
        after.show(
            pair.after.flatMap(section.line(at:)), side: .after, file: section.file,
            wrap: wrap, font: font, numbers: numbers)
        highlight(pair, hit: hit)
    }

    func highlight(_ pair: ReviewDiffRows.Pair?, hit: Int?) {
        before.hit = hit != nil && pair?.before == hit
        after.hit = hit != nil && pair?.after == hit
    }

    private final class Half: NSView {
        private let gutter = NSTextField(labelWithString: "")
        private let code = NSTextField(labelWithString: "")
        private var shade: NSColor = .clear
        private var side: ReviewSource.Side = .before
        var hit = false { didSet { needsDisplay = true } }

        override var isFlipped: Bool { true }

        init() {
            super.init(frame: .zero)
            clipsToBounds = true
            addSubview(gutter)
            addSubview(code)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        override func layout() {
            super.layout()
            let width = SplitCodeCell.gutter
            gutter.frame = NSRect(x: 2, y: 2, width: width - 5, height: 17)
            code.frame = NSRect(
                x: width, y: 2, width: max(0, bounds.width - width - 3),
                height: max(0, bounds.height - 4))
        }

        override func draw(_ dirtyRect: NSRect) {
            shade.setFill()
            dirtyRect.intersection(bounds).fill(using: .sourceOver)
            NSColor.labelColor.withAlphaComponent(0.04).setFill()
            NSRect(x: 0, y: 0, width: SplitCodeCell.gutter, height: bounds.height).fill(using: .sourceOver)
            if side == .after {
                NSColor.separatorColor.setFill()
                NSRect(x: 0, y: 0, width: 1, height: bounds.height).fill()
            }
            if hit {
                NSColor.controlAccentColor.setStroke()
                NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1)).stroke()
            }
        }

        func show(
            _ line: ReviewPatch.Line?, side: ReviewSource.Side, file: ReviewFile, wrap: Bool,
            font: NSFont, numbers: NSFont
        ) {
            self.side = side
            gutter.font = numbers
            gutter.alignment = .right
            gutter.stringValue = line.flatMap(side.number).map { "\($0)  \(line?.sign ?? "") " } ?? ""
            switch line?.sign {
            case "+":
                shade = .systemGreen.withAlphaComponent(0.14)
                gutter.textColor = ReviewCodeStyle.addition
            case "-":
                shade = .systemRed.withAlphaComponent(0.14)
                gutter.textColor = ReviewCodeStyle.deletion
            default:
                shade = line == nil ? .labelColor.withAlphaComponent(0.035) : .clear
                gutter.textColor = .secondaryLabelColor
            }
            code.cell?.wraps = wrap
            code.lineBreakMode = wrap ? .byWordWrapping : .byClipping
            code.maximumNumberOfLines = wrap ? 0 : 1
            if let line {
                code.attributedStringValue = ReviewCodeStyle.attributed(line, path: side.path(file), font: font)
            } else {
                code.stringValue = ""
            }
            needsDisplay = true
        }
    }
}

// Group rows span the table's document width. Keep the header actions in the viewport
// even when a long source line needs horizontal scrolling.
private final class FileHeaderCell: NSView {
    private var header: NSHostingView<ReviewFileHeader>?
    private var split = false

    func show(_ section: ReviewDiff.Section, controller: ReviewController, visible: NSRect, split: Bool) {
        self.split = split
        let content = ReviewFileHeader(section: section, controller: controller, split: split)
        if let header {
            header.rootView = content
        } else {
            let view = NSHostingView(rootView: content)
            view.sizingOptions = []
            addSubview(view)
            header = view
        }
        align(to: visible)
    }

    func align(to rect: NSRect) {
        let height = split ? ReviewCodeTable.splitHeaderHeight : ReviewCodeTable.headerHeight
        let next = NSRect(x: rect.minX, y: 0, width: rect.width, height: height)
        if header?.frame != next { header?.frame = next }
    }
}

private struct ReviewFileHeader: View {
    let section: ReviewDiff.Section
    let controller: ReviewController
    let split: Bool
    @ViewState private var details = false

    var body: some View {
        VStack(spacing: 0) {
            fileControls.frame(height: ReviewCodeTable.headerHeight)
            if split {
                HStack(spacing: 0) {
                    Text("Before").frame(maxWidth: .infinity)
                    Divider()
                    Text("After").frame(maxWidth: .infinity)
                }
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .frame(height: ReviewCodeTable.splitHeaderHeight - ReviewCodeTable.headerHeight)
                .background(.quaternary.opacity(0.4))
                .overlay(alignment: .top) { Divider() }
            }
        }
    }

    @ViewBuilder private var fileControls: some View {
        let file = section.file
        let active = controller.browser.selection == file.id
        let repo = controller.comparisons.first { $0.id == section.root }
        let prefix =
            controller.comparisons.count > 1 ? repo.map { controller.label(for: $0.checkout) + " / " } ?? "" : ""
        let path = prefix + file.label
        let name = Text(verbatim: path).font(.callout.monospaced().weight(.medium))
            .lineLimit(1).truncationMode(.head)
        let status = Text(file.group.rawValue).font(.caption2.weight(.medium))
            .foregroundStyle(.secondary).fixedSize()
            .padding(.vertical, 2).padding(.horizontal, 6)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
            .help(file.group.explanation)
        HStack(spacing: 8) {
            if let side = section.display.sourceSide {
                Text(verbatim: ReviewFile.display(side.path(file))).font(.callout.monospaced().weight(.medium))
                    .lineLimit(1).truncationMode(.head)
                Text(
                    verbatim: section.sourceReference ?? (side == .before ? file.beforeReference : file.afterReference)
                )
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
            } else {
                Button {
                    controller.browser.toggleFile(file.id)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: section.collapsed ? "chevron.right" : "chevron.down")
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 12)
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) {
                                name
                                status
                                Spacer(minLength: 0)
                                if let stats = section.stats { ReviewLineCounts(stats: stats) }
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                name
                                HStack(spacing: 8) {
                                    status
                                    if let stats = section.stats { ReviewLineCounts(stats: stats) }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(path)
                .accessibilityValue(section.collapsed ? "Collapsed" : "Expanded")
                if section.canExpand && !section.collapsed {
                    Button(
                        "Full context",
                        systemImage: section.expanded
                            ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
                    ) { controller.browser.toggleContext(file.id) }
                    .help(section.expanded ? "Show changes only" : "Show full context")
                }
                Button("File details", systemImage: "info.circle") { details.toggle() }
                    .help("File paths, modes and object IDs")
                    .popover(isPresented: $details) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(verbatim: file.label).bold()
                            Text(verbatim: "\(file.change) · \(file.group.explanation)")
                            if let before = file.before { Text(verbatim: "Before  \(before.mode)  \(before.oid)") }
                            if let after = file.after { Text(verbatim: "After   \(after.mode)  \(after.oid)") }
                        }
                        .font(.callout.monospaced()).textSelection(.enabled).padding().frame(width: 460)
                    }
            }
            if controller.browser.changedSinceViewed.contains(file.id) {
                Text("Changed since viewed").font(.caption).foregroundStyle(.orange)
            }
            Toggle(
                "Viewed",
                isOn: Binding(
                    get: { controller.browser.viewed.contains(file.id) },
                    set: { value in
                        let visit = controller.visit
                        Task { await controller.setViewed(value, for: file.id, visit: visit) }
                    })
            )
            .toggleStyle(.checkbox).controlSize(.small).fixedSize()
            .accessibilityLabel(Text(verbatim: "Viewed, \(file.group.rawValue) \(path)"))
            .help("Check to collapse this change. Uncheck to reopen it.")
            .disabled(
                controller.browser.viewed.contains(file.id)
                    ? controller.busy || controller.marking != nil : !controller.canMarkViewed(file.id))
        }
        .buttonStyle(.borderless).labelStyle(.iconOnly).padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.accentColor.opacity(active ? 0.075 : 0))
        .overlay(alignment: .leading) {
            if active { Color.accentColor.frame(width: 3) }
        }
    }
}
