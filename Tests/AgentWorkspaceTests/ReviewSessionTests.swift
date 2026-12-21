import SwiftUI
import Testing

@testable import AgentWorkspace

@MainActor
@Suite(.enabled(if: PrivateTmux.available, "Requires tmux on PATH"))
struct ReviewSessionTests {
    @Test(arguments: [Program.codex, .copilot])
    func firstReviewFollowsANewWorktreeAndRemembersItWithoutAPoll(_ program: Program) async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let fixture = try GitFixture()
        let executable = fixture.root.appendingPathComponent(try #require(program.executable))
        try fixture.script(
            executable,
            """
            set -eu
            [ "$1" = "--worktree" ]
            while [ ! -f "$HOME/create-worktree" ]; do /bin/sleep 0.02; done
            /usr/bin/git -c core.hooksPath=/dev/null worktree add -b provider/worktree ../provider-tree
            cd ../provider-tree
            admin=$(/usr/bin/git rev-parse --absolute-git-dir)
            /usr/bin/git config --file "$admin/config.worktree" core.worktree "$PWD"
            printf 'provider edit\n' > provider-only.txt
            touch "$HOME/worktree-ready"
            while [ ! -f "$HOME/return-to-launch" ]; do /bin/sleep 0.02; done
            """)
        var environment = tmux.environment
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_ALLOW_PROTOCOL"] = ""
        let terminal = TerminalController(manager: fixture.manager(environment: environment))
        terminal.observeAgentCommands = false
        defer { terminal.detachAll() }
        await terminal.selectRepository(at: fixture.repository)
        terminal.resize(to: tmux.size, for: terminal.connectionID)
        await terminal.start(terminal.launchRequest())
        let session = try #require(terminal.selected)
        let command = "'\(executable.path)' --worktree && /usr/bin/touch \"$HOME/back-at-launch\""
        try tmux.command(session.socket, ["send-keys", "-l", command])
        try tmux.command(session.socket, ["send-keys", "Enter"])
        let context = terminal.reviewContext
        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        let tree = fixture.root.appendingPathComponent("provider-tree")
        try Data("launch edit\n".utf8).write(to: fixture.repository.appendingPathComponent("launch-only.txt"))
        func signal(_ name: String) throws {
            try Data().write(to: tmux.folder.appendingPathComponent(name))
        }
        func waitForSignal(_ name: String) async throws {
            let path = tmux.folder.appendingPathComponent(name).path
            for _ in 0..<250 {
                if FileManager.default.fileExists(atPath: path) { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(FileManager.default.fileExists(atPath: path), "Private stand-in did not reach \(name)")
        }
        func openReview() async {
            await review.open(context) { isCurrent in
                await terminal.initialReviewCheckout(for: context, isCurrent: isCurrent)
            }
        }

        #expect(terminal.reviewChoices(for: context).alternatives.isEmpty)
        try signal("create-worktree")
        try await waitForSignal("worktree-ready")
        await openReview()
        #expect(review.snapshot?.target.checkout.path == tree.path)
        #expect(review.snapshot?.files.map(\.name) == ["provider-only.txt"])
        #expect(terminal.reviewChoices(for: context).alternatives.first?.evidence == .live)
        let selectedVisit = review.visit
        try signal("return-to-launch")
        try await waitForSignal("back-at-launch")
        await review.checkForChanges(visit: selectedVisit)
        #expect(review.visit == selectedVisit && review.primaryCheckout?.path == tree.path)
        review.leave()
        await openReview()
        #expect(terminal.reviewChoices(for: context).alternatives.first?.evidence == .last)
        #expect(review.snapshot?.files.map(\.name) == ["provider-only.txt"])
        await review.chooseSessionCheckout(nil, visit: review.visit)
        #expect(review.snapshot?.files.map(\.name) == ["launch-only.txt"])
        let launchVisit = review.visit
        let unobserved = fixture.root.appendingPathComponent("another checkout")
        try fixture.git("worktree", "add", "--detach", unobserved.path)
        await terminal.refresh()
        func addedChoice() -> SessionReviewChoices.Choice? {
            terminal.reviewChoices(for: context).alternatives.first { $0.id == unobserved.path }
        }
        for _ in 0..<250 {
            if addedChoice() != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let added = try #require(addedChoice())
        #expect(added.evidence == nil && added.location.branch == "Detached HEAD")
        #expect(review.visit == launchVisit && review.snapshot?.files.map(\.name) == ["launch-only.txt"])
        #expect(terminal.selected?.id == session.id && terminal.reviewContext == context)
    }

    @Test func unavailableOpeningKeepsAmbiguousCachedLiveCheckouts() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let fixture = try GitFixture()
        let first = fixture.root.appendingPathComponent("first")
        let second = fixture.root.appendingPathComponent("second")
        try fixture.git("worktree", "add", "-b", "first", first.path)
        try fixture.git("worktree", "add", "-b", "second", second.path)
        let terminal = TerminalController(manager: fixture.manager(environment: tmux.environment))
        terminal.observeAgentCommands = false
        defer { terminal.detachAll() }
        await terminal.selectRepository(at: fixture.repository)
        terminal.resize(to: tmux.size, for: terminal.connectionID)
        await terminal.start(terminal.launchRequest())
        let session = try #require(terminal.selected)
        let initial = try #require(try await terminal.manager.terminalSnapshot(session)?.tabs.first)
        let snapshot = try await terminal.manager.changeTab(.create, in: session)
        let next = try #require(snapshot.tabs.first { $0.id != initial.id })
        for (tab, checkout) in [(initial, first), (next, second)] {
            try tmux.command(session.socket, ["send-keys", "-t", "%\(tab.pane)", "-l", "cd '\(checkout.path)'"])
            try tmux.command(session.socket, ["send-keys", "-t", "%\(tab.pane)", "Enter"])
        }
        let context = terminal.reviewContext
        func live() -> [String] {
            terminal.reviewChoices(for: context).alternatives.filter { $0.evidence == .live }.map(\.id)
        }
        for _ in 0..<40 {
            await terminal.refreshActivity()
            if live().count == 2 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(Set(live()) == Set([first.path, second.path]))
        try tmux.command(session.socket, ["set-option", "-t", "=workspace:", "@aw-task", "unknown"])
        defer {
            _ = try? tmux.command(session.socket, ["set-option", "-t", "=workspace:", "@aw-task", session.task.id])
        }
        try #require(try await terminal.manager.terminalSnapshot(session) == nil)
        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        await review.open(context) { isCurrent in
            await terminal.initialReviewCheckout(for: context, isCurrent: isCurrent)
        }
        #expect(review.snapshot?.target.checkout.path == fixture.repository.path)
        #expect(Set(live()) == Set([first.path, second.path]))
    }

    @Test(arguments: [Program.codex, .copilot])
    func reviewUsesTheAttachedAgentAndOnlyInsertsAnUnsubmittedReference(_ program: Program) async throws {
        _ = NSApplication.shared
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let fixture = try GitFixture()
        let executable = fixture.root.appendingPathComponent(try #require(program.executable))
        // Capture every byte in a private tmux pane. No provider or interactive account is used.
        try fixture.script(
            executable,
            """
            stty raw -echo
            exec /bin/cat > "$HOME/input"
            """)
        var environment = tmux.environment
        environment["PATH"] = fixture.root.path + ":" + (environment["PATH"] ?? "")
        let input = tmux.folder.appendingPathComponent("input")
        let terminal = TerminalController(manager: fixture.manager(environment: environment))
        defer { terminal.detachAll() }
        await terminal.selectRepository(at: fixture.repository)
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
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 640),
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
            try #require(
                check(),
                """
                Step \(line) · \(terminal.phase) · \(terminal.errorMessage ?? terminal.checkoutError ?? "No error") · \(bytes) bytes
                Display \(String(describing: terminal.display?.frame)) · \(String(describing: terminal.size))
                """)
        }
        terminal.resize(to: tmux.size, for: terminal.connectionID)
        try #require(terminal.canStart)
        #expect(terminal.reviewChat == nil)
        await terminal.start(terminal.launchRequest(program: program))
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
        let referenced = prefix + Data("[\(reference)] ".utf8)
        try await wait { (try? Data(contentsOf: input)) == referenced }

        let prompt = "Explain the selection. Respond with analysis only. Source data: [1,2,4,\"let x = 1\"]"
        #expect(try await chat.isAvailable())
        var checked = false
        #expect(
            try await !chat.insert(prompt, asPrompt: true) {
                checked = true
                return false
            })
        #expect(checked)
        #expect(try Data(contentsOf: input) == referenced)
        #expect(try await chat.insert(prompt, asPrompt: true))
        let expected = referenced + Data(prompt.utf8)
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
        if program == .copilot {
            // An existing session without a launch pin can still verify its original CLI startup.
            try tmux.command(
                session.socket, ["set-option", "-u", "-t", "=workspace:", TerminalLaunch.directAgentPIDOption])
        }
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
        #expect(try await !reconnected.insert(prompt, asPrompt: true))
        terminal.focus(agent)
        #expect(try await reconnected.insert(reference))
        try await wait { (try? Data(contentsOf: input)) == expected + Data("[\(reference)] ".utf8) }

        // Respawning the original pane preserves its IDs, but a new shell must not receive a draft.
        let replacement = tmux.folder.appendingPathComponent("replacement-input")
        try tmux.command(
            session.socket,
            [
                "respawn-pane", "-k", "-t", "%0",
                "/bin/sh", "-c", #"stty raw -echo; exec /bin/cat > "$HOME/replacement-input""#,
            ])
        try await wait { FileManager.default.fileExists(atPath: replacement.path) }
        #expect(try await !reconnected.isAvailable())
        #expect(try await !reconnected.insert(prompt, asPrompt: true))
        terminal.detach()
        terminal.resume(session)
        try await wait { terminal.phase == .attached }
        #expect(terminal.reviewChat == nil)
        #expect(try Data(contentsOf: replacement).isEmpty)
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
