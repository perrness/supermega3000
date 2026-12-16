import SwiftUI

@main
enum WorkspaceMain {
    @MainActor static func main() {
        let arguments = CommandLine.arguments
        if arguments.dropFirst().first == "--agent-workspace-hook" {
            if arguments.count == 3 { AgentActivityStore.runHook(arguments[2]) }
            return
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
                reviews: delegate.reviews, theme: $theme)
        }
        .defaultSize(width: 1120, height: 720)
        .windowResizability(.contentMinSize)
        .commands {
            SidebarCommands()
            CommandMenu("Themes") {
                ThemePicker(selection: $theme)
            }
            CommandGroup(replacing: .pasteboard) {
                Button("Cut") { delegate.edit(#selector(NSText.cut(_:)), in: NSApp.keyWindow) }
                    .keyboardShortcut("x")
                Button("Copy") { delegate.edit(#selector(NSText.copy(_:)), in: NSApp.keyWindow) }
                    .keyboardShortcut("c")
                Button("Paste") { delegate.edit(#selector(NSText.paste(_:)), in: NSApp.keyWindow) }
                    .keyboardShortcut("v")
                Button("Select All") { delegate.edit(#selector(NSText.selectAll(_:)), in: NSApp.keyWindow) }
                    .keyboardShortcut("a")
            }
        }
    }
}

@MainActor
final class WorkspaceDelegate: NSObject, NSApplicationDelegate {
    let terminal = TerminalController()
    let jira = JiraController()
    let workflows = WorkflowController()
    lazy var reviews = ReviewController(jira: jira)

    func edit(_ action: Selector, in window: NSWindow?) {
        guard let window, window.attachedSheet == nil, let responder = window.firstResponder else { return }
        if let display = terminal.display, display.window === window,
            let focused = responder as? NSView, focused.isDescendant(of: display)
        {
            guard terminal.phase == .attached, !display.isHidden else { return }
            switch action {
            case #selector(NSText.copy(_:)): display.copySelection()
            case #selector(NSText.paste(_:)): display.pasteText()
            case #selector(NSText.selectAll(_:)): display.selectBuffer()
            default: break
            }
        } else {
            responder.tryToPerform(action, with: nil)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard workflows.pending || reviews.pending else { return .terminateNow }
        Task {
            let savedWorkflow = await workflows.flush()
            let savedReview = await reviews.flush()
            if savedWorkflow && savedReview && !workflows.pending && !reviews.pending {
                sender.reply(toApplicationShouldTerminate: true)
            } else {
                let alert = NSAlert()
                alert.messageText = "Some local edits haven't been saved."
                let problems = [workflows.saveProblem, reviews.saveProblem].compactMap { $0 }
                alert.informativeText =
                    problems.isEmpty
                    ? "Return to Workflow or Review to preserve your changes." : problems.joined(separator: "\n")
                alert.addButton(withTitle: "Keep Editing")
                alert.addButton(withTitle: "Quit Without Saving")
                sender.reply(toApplicationShouldTerminate: alert.runModal() == .alertSecondButtonReturn)
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        terminal.detach()
    }
}
