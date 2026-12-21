import SwiftUI
import Testing

@testable import AgentWorkspace

@MainActor
struct WorkspaceCommandTests {
    @Test func nativeAndContextualShortcutsKeepTheirExpectedBindings() {
        let commands =
            WorkspaceCommand.actions + [.palette]
            + WorkspaceCommand.Kind.allCases.flatMap(WorkspaceCommand.navigation)
        let shortcuts = commands.filter { $0 != .resume }.flatMap(\.shortcuts).map(\.label)
        #expect(shortcuts.count == Set(shortcuts).count)
        #expect(WorkspaceCommand.navigation(.tab).dropFirst(2).map(\.hint) == (1...9).map { "⌘\($0)" })
        #expect(WorkspaceCommand.navigation(.session).dropFirst(2).map(\.hint) == (1...9).map { "⌥⌘\($0)" })
        #expect(WorkspaceCommand.navigation(.pane).dropFirst(2).map(\.hint) == (1...4).map { "⌃⌘\($0)" })
        #expect(WorkspaceCommand.cycle(.tab, .next).hint == "⇧⌘] or ⌥⌘→")
        #expect(WorkspaceCommand.cycle(.tab, .next).shortcuts.first?.appKitKey == "}")
        #expect(WorkspaceCommand.review.shortcuts.first?.appKitKey == "R")
        #expect(WorkspaceCommand.library.shortcuts.first?.appKitKey == "I")
        #expect(WorkspaceCommand.focus.hint == "⌘0")
        #expect(WorkspaceCommand.palette.hint == "⌘K")
        #expect(WorkspaceCommand.guide.hint == "⌃⌘K")
        #expect(WorkspaceCommand.refresh.hint == ContextShortcut.refreshReview.label)
        #expect(WorkspaceCommand.resume.hint == WorkspaceCommand.launch.hint)
        #expect(WorkspaceCommand.closeTab.shortcuts.isEmpty)
    }

    @Test func cyclesUseTheEntireCollectionIncludingPositionsPastNine() {
        let items = (1...12).map { "item \($0)" }
        let next = WorkspaceCommand.Direction.next
        let previous = WorkspaceCommand.Direction.previous
        #expect(next.item(in: items, current: nil) == "item 1")
        #expect(previous.item(in: items, current: nil) == "item 12")
        #expect(next.item(in: items, current: 8) == "item 10")
        #expect(next.item(in: items, current: 11) == "item 1")
        #expect(previous.item(in: items, current: 0) == "item 12")
        #expect(next.item(in: [String](), current: nil) == nil)
    }

    @Test func searchFindsDestinationMetadataAndSelectionKeepsItsExactIntent() {
        let first = UUID()
        let other = UUID()
        let pane = UUID()
        let one = WorkspaceCommandEntry(
            id: .session(first), intent: .session(first),
            title: "Go to Session · Terminal", detail: "DEV-9 · /work/api · issue-branch")
        let two = WorkspaceCommandEntry(
            id: .session(other), intent: .session(other),
            title: "Go to Session · Terminal", detail: "/work/web · main")
        let command = WorkspaceCommandEntry(
            id: .command(.stop), intent: .sessionAction(.stop, first, pane: pane),
            title: "Stop Session…", detail: one.detail)
        let entries = [command, two, one]
        #expect(WorkspaceCommandEntry.matching("session", in: entries).map(\.id) == [two.id, one.id, command.id])
        #expect(WorkspaceCommandEntry.matching("DEV-9  API", in: [two, one]).map(\.id) == [one.id])
        #expect(WorkspaceCommandEntry.current(one, in: [two]) == nil)
        #expect(WorkspaceCommandEntry.current(one, in: [two, one])?.id == one.id)
        let replacement = WorkspaceCommandEntry(
            id: command.id, intent: .sessionAction(.stop, other, pane: pane),
            title: command.title, detail: two.detail)
        #expect(WorkspaceCommandEntry.current(command, in: [replacement, one, two]) == nil)
    }

    @Test func sessionSearchUsesTheSidebarAgentAndLocalTaskForBackgroundTabs() {
        var session = WorkspaceSession(
            id: UUID(), task: .investigate, program: .shell,
            directory: URL(fileURLWithPath: "/work/checkout"), worktreeID: nil)
        session.customName = "Release triage"
        let agent = ShellAgent(id: UUID(), program: .codex, pid: 1, observation: .hooks)
        let backgroundTab = TerminalTab(id: 5, index: 1, active: false, pane: 2, agent: agent)
        let labels = RunningSessionLabel(session: session, reportingTab: backgroundTab, issueKey: nil)
        let entry = WorkspaceCommandEntry.sessionDestination(labels, branch: "fix/search", position: 2)
        for query in ["codex", "release triage", "LOCAL-02", "checkout", "fix/search"] {
            #expect(WorkspaceCommandEntry.matching(query, in: [entry]).map(\.id) == [.session(session.id)])
        }
        #expect(entry.intent == .session(session.id))
        #expect(entry.shortcut == "⌥⌘2")
    }

    @Test func libraryAliasAndKeepAwakeChoicesAreDiscoverableWithoutExtraBindings() {
        let workspace = makeWorkspace(TerminalController())
        let library = WorkspaceCommandEntry(
            id: .command(.library), intent: .command(.library),
            title: "Open Library", detail: "")
        let saved = WorkspaceCommandEntry(
            id: .task(.change), intent: .task(.change),
            title: "Saved workflow", detail: "Task")
        #expect(WorkspaceCommandEntry.matching("workflow", in: [saved, library]).map(\.id) == [library.id, saved.id])
        #expect(WorkspaceCommand.library.hint == "⇧⌘I")
        for choice in KeepAwakeController.Choice.allCases {
            let command = WorkspaceCommand.keepAwake(choice)
            #expect(WorkspaceCommand.actions.contains(command))
            #expect(workspace.resolve(command) == .command(command))
            #expect(command.title == "Keep Awake · \(choice.title)")
            #expect(command.shortcuts.isEmpty)
        }
    }

    @Test func commandsResolveOnlyAvailableDestinationsAndIncludeEmptyPanes() {
        let terminal = TerminalController()
        let workspace = makeWorkspace(terminal)
        #expect(workspace.resolve(.focus) == nil)
        #expect(workspace.resolve(.newTab) == nil)
        #expect(workspace.resolve(.closeTab) == nil)
        #expect(workspace.resolve(.numbered(.session, 1)) == nil)
        #expect(workspace.resolve(.numbered(.pane, 1)) == nil)
        #expect(workspace.resolve(.closePane) == nil)
        #expect(workspace.resolve(.openRepository) == nil)
        terminal.setPaneCount(4)
        #expect(workspace.resolve(.numbered(.pane, 4)) == .pane(terminal.panes[3].id))
        #expect(workspace.resolve(.cycle(.pane, .previous)) == .pane(terminal.panes[3].id))
        terminal.focus(terminal.panes[3])
        #expect(workspace.resolve(.cycle(.pane, .next)) == .pane(terminal.panes[0].id))
        terminal.toggleSplit()
        #expect(workspace.resolve(.cycle(.pane, .next)) == nil)
    }

    @Test(.enabled(if: PrivateTmux.available))
    func numberedAndCycledTargetsUseSidebarAndTabOrder() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let configuration = try #require(Assets.tmux)
        for index in 1...10 {
            let launch = try TerminalLaunch(
                task: WorkspaceTask.local[index % 3], program: .shell,
                directory: tmux.folder, environment: tmux.environment)
            try #require(
                try CommandOutput(launch.create(config: configuration, size: tmux.size), timeout: 2).status == 0)
        }
        let terminal = TerminalController(manager: tmux.manager)
        defer { terminal.detachAll() }
        await terminal.refresh()
        let workspace = makeWorkspace(terminal)
        let sidebar = terminal.sessions
        try #require(sidebar.count == 10)
        #expect(workspace.resolve(.cycle(.session, .next)) == .session(sidebar[0].id))
        #expect(workspace.resolve(.cycle(.session, .previous)) == .session(sidebar[9].id))
        #expect(workspace.resolve(.numbered(.session, 9)) == .session(sidebar[8].id))
        terminal.resume(sidebar[8])
        #expect(workspace.resolve(.cycle(.session, .next)) == .session(sidebar[9].id))
        terminal.resume(sidebar[9])
        #expect(workspace.resolve(.cycle(.session, .next)) == .session(sidebar[0].id))
        await terminal.connect(terminal.connectionID, size: tmux.size) { _ in }
        await terminal.refreshActivity()
        let pane = terminal.connectionID
        let first = try #require(terminal.activeTab(in: sidebar[9]))
        #expect(workspace.resolve(.closeTab) == nil)
        await terminal.changeTab(.create, in: sidebar[9])
        let second = try #require(terminal.activeTab(in: sidebar[9]))
        #expect(workspace.resolve(.numbered(.tab, 1)) == .tab(session: sidebar[9].id, id: first.id, pane: pane))
        #expect(workspace.resolve(.cycle(.tab, .next)) == .tab(session: sidebar[9].id, id: first.id, pane: pane))
        #expect(workspace.resolve(.closeTab) == .closeTab(session: sidebar[9].id, id: second.id, pane: pane))
    }

    private func makeWorkspace(_ terminal: TerminalController) -> WorkspaceView {
        WorkspaceView(
            terminal: terminal, jira: JiraController(), workflows: WorkflowController(),
            reviews: ReviewController(), keepAwake: KeepAwakeController(acquire: { _ in nil }, release: { _ in true }),
            theme: .constant(.system), keyboardCommands: WorkspaceCommandRouter())
    }
}
