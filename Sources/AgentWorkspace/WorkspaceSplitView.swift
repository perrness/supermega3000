import SwiftUI

// The inspector shares the existing detail column. A window-level inspector adds
// its width to the window's minimum size, even when the window is already zoomed.
struct WorkspaceSplitView<Selection, Terminal: View, Inspector: View>: View {
    let selection: Selection?
    @ViewBuilder let terminal: (CGFloat) -> Terminal
    @ViewBuilder let inspector: (Selection) -> Inspector

    var body: some View {
        GeometryReader { space in
            let inspectorMinimum: CGFloat = 360
            let available = max(0, space.size.width - inspectorMinimum - 1)
            let terminalMinimum = selection == nil ? space.size.width : min(400, available)
            HSplitView {
                // Keep the same WebKit view alive through panel and size changes.
                GeometryReader { pane in
                    terminal(pane.size.width)
                }
                .frame(minWidth: terminalMinimum)
                .layoutPriority(1)
                if let selection {
                    // Keep the divider in place when switching between Workflow and Review.
                    VStack(spacing: 0) { inspector(selection) }
                        .frame(minWidth: inspectorMinimum, idealWidth: 380, maxWidth: 520)
                        .background(.bar)
                }
            }
        }
        .frame(minWidth: 630, minHeight: 420)
    }
}
