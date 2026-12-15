import SwiftUI

@main
struct AgentWorkspaceApp: App {
    @NSApplicationDelegateAdaptor(WorkspaceDelegate.self) private var delegate

    var body: some Scene {
        Window("Agent Workspace", id: "workspace") {
            WorkspaceView(terminal: delegate.terminal)
        }
        .defaultSize(width: 1120, height: 720)
        .windowResizability(.contentMinSize)
        .commands {
            SidebarCommands()
            CommandGroup(replacing: .pasteboard) {
                Button("Copy") { delegate.terminal.display?.copySelection() }
                    .keyboardShortcut("c")
                Button("Paste") {
                    guard delegate.terminal.phase == .attached else { return }
                    delegate.terminal.display?.pasteText()
                }
                .keyboardShortcut("v")
                Button("Select All") { delegate.terminal.display?.selectBuffer() }
                    .keyboardShortcut("a")
            }
        }
    }
}

@MainActor
final class WorkspaceDelegate: NSObject, NSApplicationDelegate {
    let terminal = TerminalController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        terminal.detach()
    }
}
