import SwiftUI
import Testing
import WebKit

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

    @Test func issueHeightStaysStableWhenWorktreeAndAgentControlsAppear() throws {
        _ = NSApplication.shared
        let repository = try #require(GitHubRepository(remote: "https://github.com/team/app"))
        let task = WorkspaceTask(github: repository, number: 42)
        let text = "Check that the account stays selected when opening another workspace. "
        let steps = [4, 5, 5, 5, 4, 6].map { "- [ ] " + String(repeating: text, count: $0) }
        let blocks = IssueBlock.markdown("""
            ## Overview

            \(String(repeating: text, count: 7))

            ## Acceptance criteria

            \(steps.joined(separator: "\n"))

            ## Further reading

            See the [workspace notes](https://example.org/notes) for more information about this task.
            """)
        var bodyProbe: NSView?
        let reader = IssueReader(
            issue: task, key: "#42",
            title: "Keep the selected account when switching workspaces and reopening a previous task",
            status: "Open", project: repository.slug, url: nil
        ) {
            IssueBody(blocks: blocks).background { Pane { bodyProbe = $0 } }
        }
        let host = NSHostingView(rootView: reader)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 832, height: 788),
            styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }

        // Each launch row takes space from the reader without changing the text width.
        func measure(_ height: CGFloat) throws -> CGFloat {
            window.setContentSize(NSSize(width: 832, height: height))
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            return try #require(bodyProbe).frame.height
        }
        let height = try measure(788)
        #expect(height > 0)
        for available: CGFloat in [759, 730, 759, 788] {
            let measured = try measure(available)
            #expect(measured == height, "Reader height \(available)")
        }
    }

    @Test func gitOptionsUseAtMostOneExtraRowWithTheInspectorOpen() async throws {
        _ = NSApplication.shared
        let fixture = try GitFixture()
        try fixture.git("remote", "add", "origin", fixture.root.appendingPathComponent("origin").path)
        try fixture.git("switch", "-qc", "feature/working-on-sign-in")
        let terminal = TerminalController(manager: fixture.manager())
        await terminal.selectRepository(at: fixture.repository)
        try #require(terminal.checkout != nil)

        func height(_ width: CGFloat) -> CGFloat {
            let bar = GitWorkspaceBar(
                terminal: terminal, project: nil, suggestedName: "api-42-fix-sign-in", width: width)
            return NSHostingView(rootView: bar.frame(width: width)).fittingSize.height
        }

        let oneRow = height(832)
        for mode in [TerminalController.LaunchMode.switchBranch, .branch, .worktree] {
            terminal.launchMode = mode
            for width: CGFloat in [832, 450, 270] {
                #expect(height(width) <= 2 * oneRow, "\(mode) at \(width) pt")
            }
        }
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

    @Test func switchingThemesPreservesTerminalOutputEvenBehindReview() async throws {
        _ = NSApplication.shared
        let terminal = TerminalController()
        func pane(_ theme: WorkspaceTheme, reviewing: Bool = false) -> some View {
            TerminalView(terminal: terminal, connectionID: terminal.connectionID, hidden: reviewing)
                .overlay { WorkspaceEffects() }
                .environment(\.workspaceTheme, theme)
                .environment(\.scenePhase, .active)
        }

        let host = NSHostingView(rootView: pane(.light))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        try await waitUntil { terminal.size != nil && terminal.display?.isLoading == false }
        let display = try #require(terminal.display)
        try await display.render(Data("keep this line".utf8))
        let grid = try #require(terminal.size)
        let contrast = try await display.evaluateJavaScript("term.options.minimumContrastRatio")
        #expect(contrast as? Double == 4.5)

        func background(_ theme: WorkspaceTheme, reviewing: Bool = false) async throws -> String {
            host.rootView = pane(theme, reviewing: reviewing)
            host.layoutSubtreeIfNeeded()
            try await waitUntil { display.theme == theme && display.isHidden == reviewing }
            let result = try await display.evaluateJavaScript("term.options.theme")
            let colors = try #require(result as? [String: String])
            for key in ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white"] {
                let bright = "bright" + key.capitalized
                #expect(colors[key]?.count == 7)
                #expect(colors[bright]?.count == 7)
                #expect(colors[key] != colors[bright])
            }
            #expect(terminal.size == grid)
            return try #require(colors["background"])
        }

        let light = try await background(.light)
        let dark = try await background(.dark)
        let christmas = try await background(.christmas, reviewing: true)
        let sunset = try await background(.gta6, reviewing: true)
        #expect(Set([light, dark, christmas, sunset]).count == 4)
        display.appearance = NSAppearance(named: .darkAqua)
        #expect(try await background(.system) == dark)
        display.appearance = NSAppearance(named: .aqua)
        #expect(try await background(.system) == light)
        #expect(terminal.display === display)
        let line = try await display.evaluateJavaScript("term.buffer.active.getLine(0).translateToString(true)")
        #expect(line as? String == "keep this line")
    }
}
