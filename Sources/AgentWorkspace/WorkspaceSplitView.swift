import SwiftUI

// The inspector shares the existing detail column. A window-level inspector adds
// its width to the window's minimum size, even when the window is already zoomed.
struct WorkspaceSplitView<Selection, Terminal: View, Inspector: View>: View {
    let selection: Selection?
    var hideInspector = false
    @ViewBuilder let terminal: (CGFloat) -> Terminal
    @ViewBuilder let inspector: (Selection) -> Inspector

    var body: some View {
        GeometryReader { space in
            let inspectorMinimum: CGFloat = hideInspector ? 0 : 360
            let available = max(0, space.size.width - inspectorMinimum - 1)
            let terminalMinimum = selection == nil ? space.size.width : min(400, available)
            HSplitView {
                // Keep the same Ghostty view alive through panel and size changes.
                GeometryReader { pane in
                    terminal(pane.size.width)
                }
                .frame(minWidth: terminalMinimum)
                .layoutPriority(1)
                if let selection {
                    // Keep the Library in place while Review borrows the inspector's space.
                    VStack(spacing: 0) { inspector(selection) }
                        .frame(minWidth: 360)
                        .frame(
                            minWidth: inspectorMinimum, idealWidth: hideInspector ? 0 : 380,
                            maxWidth: hideInspector ? 0 : 520
                        )
                        .clipped().disabled(hideInspector).accessibilityHidden(hideInspector)
                        .background(.bar)
                }
            }
        }
        .frame(minWidth: 630, minHeight: 420)
    }
}

// Move the existing terminal, including its Ghostty and PTY state, into the right pane.
// The optional pane never adds to the minimum width of the detail column.
struct ReviewSplitView<Terminal: View, Review: View>: View {
    let reviewing: Bool
    let showSession: Bool
    @ViewBuilder let terminal: (CGFloat, Bool) -> Terminal
    @ViewBuilder let review: () -> Review
    @ViewState private var preferredWidth: CGFloat?
    @ViewState private var dragStart: CGFloat?

    var body: some View {
        GeometryReader { space in
            let width = space.size.width
            let side = reviewing && showSession
            let hidden = reviewing && !showSession
            let maximum = max(0, width - 321)
            let right = min(maximum, max(280, preferredWidth ?? min(470, width * 0.41)))
            let terminalWidth = side ? right : width
            ZStack(alignment: .trailing) {
                terminal(terminalWidth, hidden)
                    .frame(width: terminalWidth)
                    .opacity(hidden ? 0 : 1).disabled(hidden)
                    .allowsHitTesting(!hidden).accessibilityHidden(hidden)
                if reviewing {
                    review()
                        .frame(width: side ? max(0, width - right - 1) : width)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if side {
                    Color(nsColor: .separatorColor).frame(width: 1)
                        .overlay {
                            Color.clear.frame(width: 9)
                                .contentShape(Rectangle())
                                .onHover { over in
                                    if over { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                                }
                                .onTapGesture(count: 2) { preferredWidth = nil }
                                .gesture(
                                    DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                        .onChanged { drag in
                                            if dragStart == nil { dragStart = right }
                                            preferredWidth = min(
                                                maximum, max(280, (dragStart ?? right) - drag.translation.width))
                                        }
                                        .onEnded { _ in dragStart = nil })
                        }
                        .padding(.trailing, right)
                }
            }
        }
    }
}
