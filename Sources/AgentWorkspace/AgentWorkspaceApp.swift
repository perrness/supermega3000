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
    @ViewState private var intro = LaunchIntro()

    @ViewState private var jiraSetup = false
    @ViewState private var jiraRecovery = false

    private var canPresentJira: Bool {
        guard !intro.isVisible, !jiraSetup, !jiraRecovery, !delegate.updates.presentsDetails,
            let window = NSApp.keyWindow, window.sheetParent == nil, window.attachedSheet == nil
        else { return false }
        return true
    }

    private var jiraRecoveryTitle: String {
        delegate.jira.connection == .forgetFailed ? "Retry Jira Disconnect" : "Retry Jira Restore"
    }

    var body: some Scene {
        Window("supermega3000", id: "workspace") {
            ZStack {
                WorkspaceView(
                    terminal: delegate.terminal, jira: delegate.jira, workflows: delegate.workflows,
                    reviews: delegate.reviews, keepAwake: delegate.keepAwake, theme: $theme,
                    keyboardCommands: delegate.keyboardCommands, updates: delegate.updates,
                    verification: delegate.verification,
                    acceptsInput: !intro.isVisible
                )
                .disabled(intro.isVisible)
                .allowsHitTesting(!intro.isVisible)
                .accessibilityHidden(intro.isVisible)
                if intro.isVisible {
                    LaunchIntroView(intro: intro)
                }
            }
            .task { await delegate.jira.restore() }
            .onChange(of: delegate.jira.connection) {
                if delegate.jira.recoveryMessage != nil && canPresentJira { jiraRecovery = true }
            }
            .onChange(of: intro.isVisible) {
                if delegate.jira.recoveryMessage != nil && canPresentJira { jiraRecovery = true }
            }
            .sheet(isPresented: $jiraSetup) { JiraSetup(jira: delegate.jira) }
            .alert("Jira Keychain Access", isPresented: $jiraRecovery) {
                Button("Retry") { Task { await delegate.jira.retryConnectionRecovery() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(delegate.jira.recoveryMessage ?? "")
            }
            .sheet(
                isPresented: Binding(
                    get: { !intro.isVisible && !jiraSetup && !jiraRecovery && delegate.updates.presentsDetails },
                    set: { delegate.updates.presentsDetails = $0 }
                ), onDismiss: { delegate.updates.detailsDidDismiss() }
            ) {
                UpdateDetailsSheet(updates: delegate.updates)
            }
            .environment(\.workspaceTheme, theme)
            .preferredColorScheme(theme.colorScheme)
        }
        .defaultSize(width: 1120, height: 720)
        .windowResizability(.contentMinSize)
        .commands {
            if !intro.isVisible { SidebarCommands() }
            CommandGroup(after: .appInfo) {
                if delegate.jira.connection == .disconnected {
                    Button("Connect Jira Cloud…") {
                        if canPresentJira && delegate.jira.connection == .disconnected { jiraSetup = true }
                    }
                    .disabled(intro.isVisible || jiraSetup || delegate.updates.presentsDetails)
                } else if delegate.jira.recoveryMessage != nil {
                    Button("\(jiraRecoveryTitle)…") {
                        if canPresentJira && delegate.jira.recoveryMessage != nil { jiraRecovery = true }
                    }
                    .disabled(intro.isVisible || delegate.updates.presentsDetails || jiraRecovery)
                }
                if delegate.updates.enabled {
                    Button("Check for Updates…") { delegate.updates.check(manual: true) }
                        .disabled(intro.isVisible || !delegate.updates.canShowDetails)
                }
            }
            CommandGroup(replacing: .help) {
                Button(WorkspaceCommand.guide.title) { delegate.keyboardCommands.perform(.guide) }
                    .workspaceShortcut(WorkspaceCommand.guide.shortcuts.first)
                    .disabled(intro.isVisible)
            }
            CommandMenu("Themes") {
                ThemePicker(selection: $theme)
                    .disabled(intro.isVisible)
            }
            CommandGroup(replacing: .pasteboard) {
                Button("Cut") { delegate.edit(#selector(NSText.cut(_:)), in: NSApp.keyWindow) }
                    .workspaceShortcut(ContextShortcut.cut)
                    .disabled(intro.isVisible)
                Button("Copy") { delegate.edit(#selector(NSText.copy(_:)), in: NSApp.keyWindow) }
                    .workspaceShortcut(ContextShortcut.copy)
                    .disabled(intro.isVisible)
                Button("Paste") { delegate.edit(#selector(NSText.paste(_:)), in: NSApp.keyWindow) }
                    .workspaceShortcut(ContextShortcut.paste)
                    .disabled(intro.isVisible)
                Button("Select All") { delegate.edit(#selector(NSText.selectAll(_:)), in: NSApp.keyWindow) }
                    .workspaceShortcut(ContextShortcut.selectAll)
                    .disabled(intro.isVisible)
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
    let verification = VerificationController()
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
        guard terminationPending || workflows.pending || verification.hasActiveRuns else {
            return updates.finishQuit(approved: true) ? .terminateNow : .terminateCancel
        }
        updates.quitWillWaitForSave()
        if terminationPending { return .terminateLater }
        terminationPending = true
        Task {
            let savedWorkflow = await workflows.flush()
            let approved: Bool
            if savedWorkflow && !workflows.pending {
                approved = true
            } else {
                let alert = NSAlert()
                alert.messageText = "Some local edits haven't been saved."
                alert.informativeText = workflows.saveProblem ?? "Keep supermega3000 open to preserve your changes."
                alert.addButton(withTitle: "Keep Editing")
                alert.addButton(withTitle: "Quit Without Saving")
                approved = alert.runModal() == .alertSecondButtonReturn
            }
            if approved { await verification.stopForQuit() }
            let shouldTerminate = updates.finishQuit(approved: approved)
            if !shouldTerminate { verification.resumeAfterCancelledQuit() }
            terminationPending = false
            sender.reply(toApplicationShouldTerminate: shouldTerminate)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        keepAwake.select(.off)
        terminal.detachAll()
    }
}
