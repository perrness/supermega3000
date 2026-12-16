import SwiftUI
import Testing
import WebKit

@testable import AgentWorkspace

@MainActor
@Suite(.enabled(if: PrivateTmux.available, "Requires tmux on PATH"))
struct ReviewSessionTests {
    @Test(arguments: [Program.codex, .copilot])
    func reviewUsesTheAttachedAgentAndOnlyInsertsAnUnsubmittedReference(_ program: Program) async throws {
        _ = NSApplication.shared
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let fixture = try GitFixture()
        let executable = fixture.root.appendingPathComponent(try #require(program.executable))
        // Capture every byte in a private tmux pane. No provider or interactive account is used.
        try fixture.script(executable, """
            stty raw -echo
            exec /bin/cat > "$HOME/input"
            """)
        var environment = tmux.environment
        environment["PATH"] = fixture.root.path + ":" + (environment["PATH"] ?? "")
        let input = tmux.folder.appendingPathComponent("input")
        let terminal = TerminalController(manager: fixture.manager(environment: environment))
        defer { terminal.detachAll() }
        await terminal.selectRepository(at: fixture.repository)
        terminal.program = program
        let reference = "Sources/Editor.swift:2-4 (working tree)"
        let prefix = Data("Question about ".utf8)
        func detail(reviewing: Bool, panel: Bool = true) -> some View {
            WorkspaceSplitView(selection: "workflow", hideInspector: reviewing) { _ in
                ReviewSplitView(reviewing: reviewing, showSession: panel) { _, hidden in
                    TerminalGrid(terminal: terminal, reviewing: reviewing, hidden: hidden) { Text("Launch") }
                } review: {
                    Text("Review")
                }
            } inspector: { _ in
                Text("Workflow")
            }
        }
        let host = NSHostingView(rootView: detail(reviewing: false))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 640),
            styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        func wait(_ check: () -> Bool, at line: Int = #line) async throws {
            for _ in 0..<500 {
                if check() { return }
                window.layoutIfNeeded()
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            let bytes = (try? Data(contentsOf: input))?.count ?? 0
            try #require(check(), """
                Step \(line) · \(terminal.phase) · \(terminal.errorMessage ?? terminal.checkoutError ?? "No error") · \(bytes) bytes
                Display \(String(describing: terminal.display?.frame)) · \(String(describing: terminal.size))
                """)
        }
        terminal.resize(to: tmux.size, for: terminal.connectionID)
        try #require(terminal.canStart)
        #expect(terminal.reviewChat == nil)
        await terminal.start(terminal.launchRequest())
        try await wait { terminal.phase == .attached && FileManager.default.fileExists(atPath: input.path) }
        let session = try #require(terminal.selected)
        let connection = terminal.connectionID
        let display = try #require(terminal.display)
        let pid = try tmux.pid(session)
        let chat = try #require(terminal.reviewChat)
        #expect(chat.sessionID == session.id)
        terminal.send(prefix, for: connection)
        try await wait { (try? Data(contentsOf: input)) == prefix }
        host.rootView = detail(reviewing: true)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        try await wait { display.frame.width < 490 }
        #expect(terminal.display === display && terminal.connectionID == connection)
        #expect(!display.isHidden && display.convert(display.bounds, to: host).maxX >= 1098)
        let center = NSPoint(x: display.bounds.midX, y: display.bounds.midY)
        let hit = host.hitTest(display.convert(center, to: host.superview))
        #expect(hit?.isDescendant(of: display) == true)
        #expect(try await !chat.insert("unexpected\nsubmit"))
        #expect(try await !chat.insert("\u{1b}"))
        #expect(try Data(contentsOf: input) == prefix)
        #expect(try await chat.insert(reference))
        let expected = prefix + Data("[\(reference)] ".utf8)
        try await wait { (try? Data(contentsOf: input)) == expected }

        host.rootView = detail(reviewing: true, panel: false)
        host.layoutSubtreeIfNeeded()
        try await wait { display.isHidden }
        #expect(try await !chat.insert(reference))
        host.rootView = detail(reviewing: false)
        host.layoutSubtreeIfNeeded()
        try await wait { !display.isHidden && display.frame.width >= 500 }
        #expect(terminal.display === display && terminal.connectionID == connection)
        #expect(try tmux.pid(session) == pid)
        #expect(try Data(contentsOf: input) == expected)
        terminal.detach()
        #expect(terminal.reviewChat == nil)
        #expect(try await !chat.insert(reference))
        terminal.resume(session)
        try await wait { terminal.phase == .attached }
        #expect(terminal.reviewChat != nil && terminal.connectionID != connection)
        #expect(try await !chat.insert(reference))
        #expect(try Data(contentsOf: input) == expected)

        // A different focused session invalidates an insertion even while the
        // original agent and its renderer are still live in the same grid.
        let agent = terminal.activePane
        let reconnected = try #require(terminal.reviewChat)
        let repository = try #require(terminal.repository)
        let shell = try await terminal.manager.start(
            task: session.task, program: .shell, plan: .checkout(repository), size: tmux.size)
        await terminal.refresh()
        terminal.toggleSplit()
        try await wait { terminal.pane(showing: shell)?.phase == .attached }
        terminal.resume(shell)
        #expect(terminal.reviewChat == nil && agent.phase == .attached)
        #expect(try await !reconnected.insert(reference))
        terminal.focus(agent)
        #expect(try await reconnected.insert(reference))
        try await wait { (try? Data(contentsOf: input)) == expected + Data("[\(reference)] ".utf8) }
    }

    @Test func shellSessionDoesNotAcceptReviewReferences() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let fixture = try GitFixture()
        let terminal = TerminalController(manager: fixture.manager(environment: tmux.environment))
        defer { terminal.detach() }
        await terminal.selectRepository(at: fixture.repository)
        terminal.resize(to: tmux.size, for: terminal.connectionID)
        await terminal.start(terminal.launchRequest())
        await terminal.connect(terminal.connectionID, size: tmux.size) { _ in }
        #expect(terminal.phase == .attached && terminal.selected?.program == .shell)
        #expect(terminal.reviewChat == nil)
    }
}
