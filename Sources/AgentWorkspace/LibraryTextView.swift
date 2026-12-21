import AppKit
import SwiftUI

struct LibraryTextView: NSViewRepresentable {
    enum Content: Equatable {
        case wrapped(String)
        case code(String)
        case table([[AttributedString]], header: Bool)

        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.wrapped(let left), .wrapped(let right)), (.code(let left), .code(let right)):
                // String equality treats canonically equivalent spellings as equal.
                return left.utf8.elementsEqual(right.utf8)
            case (.table(let left, let leftHeader), .table(let right, let rightHeader)):
                return leftHeader == rightHeader && left == right
            default:
                return false
            }
        }
    }

    let content: Content

    static func prefersNativeText(_ text: String) -> Bool {
        text.utf8.count >= 16 * 1024 || text.lazy.filter(\.isNewline).prefix(499).count == 499
    }

    static func replacement(for block: IssueBlock.Content) -> Self? {
        switch block {
        case .code(let text, _) where prefersNativeText(text):
            Self(content: .code(text))
        case .table(let rows, let header) where rows.reduce(0, { $0 + $1.count }) >= 128:
            Self(content: .table(rows, header: header))
        default:
            nil
        }
    }

    func makeNSView(context: Context) -> TextView {
        TextView.configured()
    }

    func updateNSView(_ view: TextView, context: Context) {
        view.show(content)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TextView, context: Context) -> CGSize? {
        nsView.measure(proposedWidth: proposal.width)
    }

    final class TextView: NSTextView {
        private var shown: Content?
        // SwiftUI can alternate among several proposals for the same text.
        private var wrappedHeights: [(width: CGFloat, height: CGFloat)] = []

        static func configured() -> TextView {
            let view = TextView(frame: .zero)
            view.isEditable = false
            view.isSelectable = true
            view.drawsBackground = false
            view.importsGraphics = false
            view.isAutomaticLinkDetectionEnabled = false
            view.isAutomaticDataDetectionEnabled = false
            view.isHorizontallyResizable = false
            view.isVerticallyResizable = false
            view.textContainerInset = .zero
            view.textContainer?.lineFragmentPadding = 0
            view.textContainer?.heightTracksTextView = false
            return view
        }

        func show(_ content: Content) {
            guard shown != content, let container = textContainer, let storage = textStorage else { return }
            shown = content
            wrappedHeights.removeAll(keepingCapacity: true)
            switch content {
            case .wrapped(let text):
                container.widthTracksTextView = true
                setMonospace(text, size: 12)
            case .code(let text):
                container.widthTracksTextView = false
                // Leave room for wide glyphs and tab stops even if the whole file is one line.
                container.containerSize = NSSize(
                    width: max(1, CGFloat(text.utf16.count) * 128),
                    height: .greatestFiniteMagnitude)
                setMonospace(text, size: 13)
            case .table(let rows, let header):
                container.widthTracksTextView = false
                let (table, width) = Self.tableText(rows, header: header)
                container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
                storage.setAttributedString(table)
            }
        }

        func measure(proposedWidth: CGFloat?) -> CGSize? {
            guard let shown, let layout = layoutManager, let container = textContainer else { return nil }
            if case .wrapped = shown {
                let fallbackWidth = bounds.width > 0 ? bounds.width : 500
                let width = proposedWidth.flatMap { $0.isFinite ? $0 : nil } ?? fallbackWidth
                guard width > 0 else { return .zero }
                if let cached = wrappedHeights.first(where: { $0.width == width }) {
                    return CGSize(width: width, height: cached.height)
                }
                // SwiftUI can measure an arbitrary width before setting the view's frame.
                // Restore the live wrapping width so measurement does not affect display.
                defer {
                    container.containerSize = NSSize(width: max(1, bounds.width), height: .greatestFiniteMagnitude)
                }
                container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
                layout.ensureLayout(for: container)
                let height = textHeight(layout, in: container)
                if wrappedHeights.count == 4 { wrappedHeights.removeFirst() }
                wrappedHeights.append((width, height))
                return CGSize(width: width, height: height)
            }
            layout.ensureLayout(for: container)
            switch shown {
            case .code:
                return CGSize(
                    width: ceil(layout.usedRect(for: container).maxX), height: textHeight(layout, in: container))
            case .table:
                return CGSize(width: container.containerSize.width, height: ceil(layout.usedRect(for: container).maxY))
            case .wrapped:
                return nil
            }
        }

        private func textHeight(_ layout: NSLayoutManager, in container: NSTextContainer) -> CGFloat {
            let end = layout.extraLineFragmentTextContainer === container ? layout.extraLineFragmentRect.maxY : 0
            return ceil(max(layout.usedRect(for: container).maxY, end))
        }

        private func setMonospace(_ text: String, size: CGFloat) {
            let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
            textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attributes))
            typingAttributes = attributes
        }

        private static func tableText(_ rows: [[AttributedString]], header: Bool) -> (NSAttributedString, CGFloat) {
            let table = NSTextTable()
            table.numberOfColumns = rows.map(\.count).max() ?? 0
            table.collapsesBorders = true
            table.layoutAlgorithm = .fixedLayoutAlgorithm
            var widths = [CGFloat](repeating: 12, count: table.numberOfColumns)
            let cells = rows.enumerated().map { row, cells in
                cells.enumerated().map { column, cell in
                    let text = cellText(cell, header: header && row == 0)
                    widths[column] = max(widths[column], min(280, ceil(text.size().width)))
                    return text
                }
            }
            let text = NSMutableAttributedString()
            for (row, cells) in cells.enumerated() {
                for (column, cell) in cells.enumerated() {
                    let block = NSTextTableBlock(
                        table: table, startingRow: row, rowSpan: 1,
                        startingColumn: column, columnSpan: 1)
                    if row.isMultiple(of: 2) { block.backgroundColor = .secondaryLabelColor.withAlphaComponent(0.09) }
                    block.setWidth(7, type: .absoluteValueType, for: .padding)
                    block.setWidth(12, type: .absoluteValueType, for: .padding, edge: .minX)
                    block.setWidth(12, type: .absoluteValueType, for: .padding, edge: .maxX)
                    block.setContentWidth(widths[column], type: .absoluteValueType)
                    let style = NSMutableParagraphStyle()
                    style.textBlocks = [block]
                    cell.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 14)]))
                    cell.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: cell.length))
                    text.append(cell)
                }
            }
            return (text, widths.reduce(0) { $0 + $1 + 24 })
        }

        private static func cellText(_ cell: AttributedString, header: Bool) -> NSMutableAttributedString {
            let text = NSMutableAttributedString()
            for run in cell.runs {
                let intent = run.inlinePresentationIntent ?? []
                let weight: NSFont.Weight = header || intent.contains(.stronglyEmphasized) ? .semibold : .regular
                var font =
                    intent.contains(.code)
                    ? NSFont.monospacedSystemFont(ofSize: 14, weight: weight)
                    : NSFont.systemFont(ofSize: 14, weight: weight)
                if intent.contains(.emphasized) {
                    font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                }
                var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
                if let link = IssueBlock.webLink(run.link) { attributes[.link] = link }
                if intent.contains(.strikethrough) {
                    attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
                text.append(NSAttributedString(string: String(cell[run.range].characters), attributes: attributes))
            }
            return text
        }
    }
}
