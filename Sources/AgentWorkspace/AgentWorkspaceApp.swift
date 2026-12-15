import SwiftUI

@main
struct AgentWorkspaceApp: App {
    @NSApplicationDelegateAdaptor(WorkspaceDelegate.self) private var delegate

    var body: some Scene {
        Window("Agent Workspace", id: "workspace") {
            WorkspaceView(terminal: delegate.terminal, jira: delegate.jira)
        }
        .defaultSize(width: 1120, height: 720)
        .windowResizability(.contentMinSize)
        .commands {
            SidebarCommands()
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

    func edit(_ action: Selector, in window: NSWindow?) {
        guard let window, window.attachedSheet == nil, let responder = window.firstResponder else { return }
        if let display = terminal.display, display.window === window,
            let focused = responder as? NSView, focused.isDescendant(of: display)
        {
            guard terminal.phase == .attached else { return }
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

    func applicationWillTerminate(_ notification: Notification) {
        terminal.detach()
    }
}
