import SwiftUI

@main
enum WorkspaceMain {
    @MainActor static func main() {
        let arguments = CommandLine.arguments
        if arguments.dropFirst().first == "--agent-workspace-hook" {
            if arguments.count == 3 { AgentActivityStore.runHook(arguments[2]) }
            return
        }
        if arguments.dropFirst().first == "--agent-workspace-run" {
            exit(ShellAgent.run(Array(arguments.dropFirst(2))))
        }
        AgentWorkspaceApp.main()
    }
}

struct AgentWorkspaceApp: App {
    @NSApplicationDelegateAdaptor(WorkspaceDelegate.self) private var delegate
    @AppStorage("workspaceTheme") private var theme = WorkspaceTheme.system

    var body: some Scene {
        Window("Agent Workspace", id: "workspace") {
            WorkspaceView(
                terminal: delegate.terminal, jira: delegate.jira, workflows: delegate.workflows,
                reviews: delegate.reviews, keepAwake: delegate.keepAwake, theme: $theme,
                keyboardCommands: delegate.keyboardCommands, updates: delegate.updates)
        }
        .defaultSize(width: 1120, height: 720)
        .windowResizability(.contentMinSize)
        .commands {
            SidebarCommands()
            CommandGroup(after: .appInfo) {
                if delegate.updates.enabled {
                    Button("Check for Updates…") { delegate.updates.check(manual: true) }
                }
            }
            CommandGroup(replacing: .help) {
                Button(WorkspaceCommand.guide.title) { delegate.keyboardCommands.perform(.guide) }
                    .workspaceShortcut(WorkspaceCommand.guide.shortcuts.first)
            }
            CommandMenu("Themes") {
                ThemePicker(selection: $theme)
            }
            CommandGroup(replacing: .pasteboard) {
                Button("Cut") { delegate.edit(#selector(NSText.cut(_:)), in: NSApp.keyWindow) }
                    .workspaceShortcut(ContextShortcut.cut)
                Button("Copy") { delegate.edit(#selector(NSText.copy(_:)), in: NSApp.keyWindow) }
                    .workspaceShortcut(ContextShortcut.copy)
                Button("Paste") { delegate.edit(#selector(NSText.paste(_:)), in: NSApp.keyWindow) }
                    .workspaceShortcut(ContextShortcut.paste)
                Button("Select All") { delegate.edit(#selector(NSText.selectAll(_:)), in: NSApp.keyWindow) }
                    .workspaceShortcut(ContextShortcut.selectAll)
            }
        }
    }
}

@MainActor
final class WorkspaceDelegate: NSObject, NSApplicationDelegate {
    let terminal = TerminalController()
    let keyboardCommands = WorkspaceCommandRouter()
    let jira = JiraController()
    let workflows = WorkflowController()
    let reviews = ReviewController()
    let keepAwake = KeepAwakeController()
    let updates = UpdateController()
    private var terminationPending = false

    func edit(_ action: Selector, in window: NSWindow?) {
        guard let window, window.attachedSheet == nil, let responder = window.firstResponder else { return }
        if let pane = terminal.panes.first(where: { $0.display?.hasKeyboardFocus == true }),
            let display = pane.display, display.window === window
        {
            guard pane.phase == .attached, !display.isHidden else { return }
            switch action {
            case #selector(NSText.copy(_:)): display.copy(nil)
            case #selector(NSText.paste(_:)): display.pasteText()
            case #selector(NSText.selectAll(_:)): display.selectAll(nil)
            default: break
            }
        } else {
            responder.tryToPerform(action, with: nil)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        updates.start(arguments: CommandLine.arguments)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationPending { return .terminateLater }
        guard workflows.pending else { return updates.finishQuit(approved: true) ? .terminateNow : .terminateCancel }
        terminationPending = true
        Task {
            let savedWorkflow = await workflows.flush()
            let approved: Bool
            if savedWorkflow && !workflows.pending {
                approved = true
            } else {
                let alert = NSAlert()
                alert.messageText = "Some local edits haven't been saved."
                alert.informativeText = workflows.saveProblem ?? "Keep Agent Workspace open to preserve your changes."
                alert.addButton(withTitle: "Keep Editing")
                alert.addButton(withTitle: "Quit Without Saving")
                approved = alert.runModal() == .alertSecondButtonReturn
            }
            terminationPending = false
            sender.reply(toApplicationShouldTerminate: updates.finishQuit(approved: approved))
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        keepAwake.select(.off)
        terminal.detachAll()
    }
}
