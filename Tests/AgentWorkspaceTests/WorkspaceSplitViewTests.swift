import SwiftUI
import Testing

@testable import AgentWorkspace

@MainActor
struct WorkspaceSplitViewTests {
    private struct Pane: NSViewRepresentable {
        let onCreate: (NSView) -> Void

        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            onCreate(view)
            return view
        }

        func updateNSView(_ view: NSView, context: Context) {}
    }

    @Test func inspectorStaysWithinTheExistingDetailColumn() throws {
        _ = NSApplication.shared
        var terminal: NSView?
        var inspector: NSView?
        func detail(_ selection: String?) -> some View {
            WorkspaceSplitView(selection: selection) { _ in
                Pane { terminal = $0 }
            } inspector: { _ in
                Pane { inspector = $0 }
            }
        }

        let host = NSHostingView(rootView: detail(nil))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 832, height: 600),
            styleMask: [.resizable, .titled], backing: .buffered, defer: true)
        window.contentView = host
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        let original = try #require(terminal)
        #expect(inspector == nil)

        // Toggle while zoomed, then resize with the inspector still open.
        let steps: [(CGFloat, String?)] = [
            (832, "workflow"), (832, nil),
            (1224, "workflow"), (1224, "review"),
            (630, "review"), (630, "workflow"), (630, nil),
        ]
        for (width, selection) in steps {
            window.setContentSize(NSSize(width: width, height: 600))
            window.layoutIfNeeded()
            let frame = window.frame
            host.rootView = detail(selection)
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()

            #expect(window.frame == frame)
            #expect(window.contentMinSize.width == 630)
            #expect(terminal === original)
            if selection != nil {
                let panel = try #require(inspector)
                #expect(panel.window === window)
                #expect(original.frame.width >= 260)
                #expect(panel.frame.width >= 360)
                let left = original.convert(original.bounds, to: host)
                let right = panel.convert(panel.bounds, to: host)
                #expect(left.minX == 0)
                #expect(left.maxX <= right.minX)
                #expect(right.maxX == width)
            } else {
                #expect(original.frame.width == width)
            }
        }
    }
}
