import SwiftUI

struct WorkspaceShortcut {
    let key: KeyEquivalent
    let modifiers: EventModifiers
    let label: String

    init(_ key: KeyEquivalent, _ modifiers: EventModifiers = .command, label: String? = nil) {
        self.key = key
        self.modifiers = modifiers
        self.label =
            (modifiers.contains(.control) ? "⌃" : "")
            + (modifiers.contains(.option) ? "⌥" : "")
            + (modifiers.contains(.shift) ? "⇧" : "")
            + (modifiers.contains(.command) ? "⌘" : "")
            + (label ?? String(key.character).uppercased())
    }

    var appKitKey: String {
        guard modifiers.contains(.shift) else { return String(key.character) }
        // AppKit compares the shifted character carried by the key event.
        switch key.character {
        case "[": return "{"
        case "]": return "}"
        default: return String(key.character).uppercased()
        }
    }

    var appKitModifiers: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers.contains(.control) { flags.insert(.control) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.command) { flags.insert(.command) }
        return flags
    }
}

enum WorkspaceCommand: Hashable {
    enum Direction: Hashable {
        case previous, next

        var title: String { self == .previous ? "Previous" : "Next" }

        func item<T>(in items: [T], current: Int?) -> T? {
            guard !items.isEmpty else { return nil }
            guard let current, items.indices.contains(current) else {
                return self == .previous ? items.last : items.first
            }
            return items[(current + (self == .previous ? -1 : 1) + items.count) % items.count]
        }
    }

    enum Kind: String, CaseIterable {
        case tab = "Tab", session = "Session", pane = "Pane"

        var numbers: ClosedRange<Int> { self == .pane ? 1...4 : 1...9 }
        var modifiers: EventModifiers {
            switch self {
            case .tab: .command
            case .session: [.option, .command]
            case .pane: [.control, .command]
            }
        }
    }

    case palette, guide, openRepository, newSession, launch, resume, refresh, detach, stop, restart
    case gitOptions, issueDetails, rename, copyAttach, ghostty
    case focus, newTab, closeTab, split, closePane, paneCount(Int), review, reviewPanel, library, runSkill,
        analyzeProject, verification
    case keepAwake(KeepAwakeController.Choice)
    case numbered(Kind, Int), cycle(Kind, Direction)

    var title: String {
        switch self {
        case .palette: "Command Menu"
        case .guide: "Keyboard Shortcuts"
        case .openRepository: "Open Repository…"
        case .newSession: "New Repository Session"
        case .launch: "Open Terminal"
        case .resume: "Resume Session"
        case .refresh: "Refresh Sessions"
        case .detach: "Detach Session"
        case .stop: "Stop Session…"
        case .restart: "Restart Session…"
        case .gitOptions: "Show Git Options"
        case .issueDetails: "Show Issue Details"
        case .rename: "Rename Session…"
        case .copyAttach: "Copy Attach Command"
        case .ghostty: "Open in Ghostty.app"
        case .focus: "Focus Active Terminal"
        case .newTab: "New Tab"
        case .closeTab: "Close Tab…"
        case .split: "Toggle Split Panes"
        case .closePane: "Close Active Pane"
        case .paneCount(let count): "Show \(count) Panes"
        case .review: "Toggle Review"
        case .reviewPanel: "Toggle Review Session Panel"
        case .library: "Toggle Library"
        case .runSkill: "Run Skill"
        case .analyzeProject: "Analyze Project"
        case .verification: "Open Verification"
        case .keepAwake(let choice): "Keep Awake · \(choice.title)"
        case .numbered(let kind, let number): "Show \(kind.rawValue) \(number)"
        case .cycle(let kind, let direction): "Show \(direction.title) \(kind.rawValue)"
        }
    }

    var shortcuts: [WorkspaceShortcut] {
        switch self {
        case .palette: [WorkspaceShortcut("k")]
        case .guide: [WorkspaceShortcut("k", [.control, .command])]
        case .openRepository: [WorkspaceShortcut("o")]
        case .newSession: [WorkspaceShortcut("n")]
        case .launch, .resume: [WorkspaceShortcut(.return, label: "↩")]
        case .refresh: [WorkspaceShortcut("r")]
        case .focus: [WorkspaceShortcut("0")]
        case .newTab: [WorkspaceShortcut("t")]
        case .split: [WorkspaceShortcut("d")]
        case .review: [WorkspaceShortcut("r", [.shift, .command])]
        case .library: [WorkspaceShortcut("i", [.shift, .command])]
        case .numbered(let kind, let number):
            [WorkspaceShortcut(KeyEquivalent(Character(String(number))), kind.modifiers)]
        case .cycle(.tab, let direction):
            [
                WorkspaceShortcut(direction == .previous ? "[" : "]", [.shift, .command]),
                WorkspaceShortcut(
                    direction == .previous ? .leftArrow : .rightArrow, [.option, .command],
                    label: direction == .previous ? "←" : "→"),
            ]
        case .cycle(.session, let direction):
            [
                WorkspaceShortcut(
                    direction == .previous ? .upArrow : .downArrow, [.control, .command],
                    label: direction == .previous ? "↑" : "↓")
            ]
        case .cycle(.pane, let direction):
            [
                WorkspaceShortcut(
                    direction == .previous ? .leftArrow : .rightArrow, [.control, .command],
                    label: direction == .previous ? "←" : "→")
            ]
        default: []
        }
    }

    var searchAlias: String { self == .library ? "workflow" : "" }

    var hint: String { shortcuts.map(\.label).joined(separator: " or ") }

    static let actions: [Self] =
        [
            .focus, .newTab, .closeTab, .openRepository, .newSession, .launch, .resume, .refresh, .detach, .stop,
            .restart, .gitOptions, .issueDetails, .rename, .copyAttach, .ghostty, .split, .paneCount(2), .paneCount(3),
            .paneCount(4), .closePane, .review, .reviewPanel,
            .library, .runSkill, .analyzeProject, .verification, .guide,
        ] + KeepAwakeController.Choice.allCases.map { .keepAwake($0) }

    static func navigation(_ kind: Kind) -> [Self] {
        [.cycle(kind, .previous), .cycle(kind, .next)] + kind.numbers.map { .numbered(kind, $0) }
    }
}

@MainActor
final class WorkspaceCommandRouter: NSObject, NSMenuItemValidation {
    struct Availability: Equatable {
        var commands: Set<WorkspaceCommand> = []
        var titles: [WorkspaceCommand: String] = [:]
    }

    private struct MenuAction {
        let command: WorkspaceCommand
        let fixedTitle: String?
    }

    private weak var source: WorkspaceCommandConnection.WindowView?
    private var items: [NSMenuItem] = []
    private var workspaceMenu: NSMenuItem?
    private var terminalMenu: NSMenuItem?
    private var afterSheet: (() -> Void)?

    func connect(_ view: WorkspaceCommandConnection.WindowView) {
        source = view
        updateAvailability()
    }

    func disconnect(_ view: WorkspaceCommandConnection.WindowView) {
        if source === view {
            source = nil
            afterSheet = nil
            updateAvailability()
        }
    }

    func updateAvailability() {
        installMenus()
        for item in items { item.isEnabled = validateMenuItem(item) }
        scheduleSheetAction()
    }

    func runAfterSheet(_ action: @escaping () -> Void) {
        afterSheet = action
        scheduleSheetAction()
    }

    private func scheduleSheetAction() {
        guard activeConnection != nil, afterSheet != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, activeConnection != nil, let action = afterSheet else { return }
            afterSheet = nil
            action()
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if let action = item.representedObject as? MenuAction {
            let availability = activeConnection?.commands
            item.title = action.fixedTitle ?? availability?.titles[action.command] ?? action.command.title
            return availability?.commands.contains(action.command) == true
        }
        item.state = tracking ? .on : .off
        return true
    }

    @objc private func performCommand(_ item: NSMenuItem) {
        guard let action = item.representedObject as? MenuAction else { return }
        perform(action.command)
    }

    func perform(_ command: WorkspaceCommand) {
        guard let connection = activeConnection, connection.commands.commands.contains(command) else { return }
        connection.dispatch(command)
    }

    private var tracking: Bool {
        UserDefaults.standard.object(forKey: "observeAgentCommands") as? Bool ?? true
    }

    @objc private func toggleTracking(_ item: NSMenuItem) {
        UserDefaults.standard.set(!tracking, forKey: "observeAgentCommands")
        item.state = tracking ? .on : .off
    }

    private func installMenus() {
        guard let mainMenu = NSApp.mainMenu else { return }
        if workspaceMenu == nil { buildMenus() }
        guard let workspaceMenu, let terminalMenu else { return }
        let windowMenu = NSApp.windowsMenu
        if workspaceMenu.menu !== mainMenu {
            workspaceMenu.menu?.removeItem(workspaceMenu)
            let insertion = mainMenu.items.firstIndex { $0.submenu === windowMenu && windowMenu != nil }
            mainMenu.insertItem(workspaceMenu, at: insertion ?? mainMenu.items.count)
        }
        if terminalMenu.menu !== mainMenu {
            terminalMenu.menu?.removeItem(terminalMenu)
            mainMenu.insertItem(terminalMenu, at: mainMenu.index(of: workspaceMenu) + 1)
        }
    }

    private func buildMenus() {
        let workspace = addMenu("Workspace")
        if let menu = workspace.submenu {
            menu.addItem(makeItem(.palette))
            menu.addItem(.separator())
            menu.addItem(makeItem(.newSession))
            menu.addItem(makeItem(.openRepository))
            menu.addItem(.separator())
            menu.addItem(makeItem(.review))
            menu.addItem(makeItem(.reviewPanel))
            menu.addItem(makeItem(.library))
            menu.addItem(makeItem(.runSkill))
            menu.addItem(makeItem(.analyzeProject))
            menu.addItem(makeItem(.verification))
            menu.addItem(.separator())
            addNavigation(.session, to: menu)
        }
        workspaceMenu = workspace

        let terminal = addMenu("Terminal")
        if let menu = terminal.submenu {
            menu.addItem(makeItem(.focus))
            menu.addItem(makeItem(.newTab))
            menu.addItem(makeItem(.closeTab))
            addNavigation(.tab, to: menu)
            menu.addItem(.separator())
            menu.addItem(makeItem(.split))
            menu.addItem(makeItem(.closePane))
            for count in 2...4 { menu.addItem(makeItem(.paneCount(count))) }
            addNavigation(.pane, to: menu)
            menu.addItem(.separator())
            let toggle = NSMenuItem(
                title: "Track Codex and Copilot in New Sessions",
                action: #selector(toggleTracking(_:)), keyEquivalent: "")
            toggle.target = self
            toggle.toolTip = AgentActivityView.privacy
            menu.addItem(toggle)
            items.append(toggle)
        }
        terminalMenu = terminal
    }

    private func addNavigation(_ kind: WorkspaceCommand.Kind, to menu: NSMenu) {
        menu.addItem(makeItem(.cycle(kind, .previous)))
        menu.addItem(makeItem(.cycle(kind, .next)))
        if kind == .tab {
            menu.addItem(makeItem(.cycle(.tab, .previous), shortcutIndex: 1, title: "Previous Tab with Arrow Key"))
            menu.addItem(makeItem(.cycle(.tab, .next), shortcutIndex: 1, title: "Next Tab with Arrow Key"))
        }
        let item = addMenu(kind == .pane ? "Focus Pane" : "Go to \(kind.rawValue)")
        for number in kind.numbers { item.submenu?.addItem(makeItem(.numbered(kind, number))) }
        menu.addItem(item)
    }

    private func addMenu(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = NSMenu(title: title)
        return item
    }

    private func makeItem(_ command: WorkspaceCommand, shortcutIndex: Int = 0, title: String? = nil) -> NSMenuItem {
        let shortcuts = command.shortcuts
        let shortcut = shortcuts.indices.contains(shortcutIndex) ? shortcuts[shortcutIndex] : nil
        let item = NSMenuItem(
            title: title ?? command.title, action: #selector(performCommand(_:)),
            keyEquivalent: shortcut?.appKitKey ?? "")
        item.target = self
        item.representedObject = MenuAction(command: command, fixedTitle: title)
        if let shortcut { item.keyEquivalentModifierMask = shortcut.appKitModifiers }
        items.append(item)
        return item
    }

    private var activeConnection: WorkspaceCommandConnection? {
        guard let source, let window = source.window,
            NSApp.keyWindow === window, window.attachedSheet == nil
        else { return nil }
        return source.connection
    }
}

// AppKit owns the actual key window, including while Ghostty is the first responder.
struct WorkspaceCommandConnection: NSViewRepresentable {
    let router: WorkspaceCommandRouter
    let commands: WorkspaceCommandRouter.Availability
    let dispatch: (WorkspaceCommand) -> Void

    final class WindowView: NSView {
        var connection: WorkspaceCommandConnection?
        private var observers = [any NSObjectProtocol]()

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            clearObservers()
            if let window {
                let events = [
                    NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                    NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification,
                ]
                observers = events.map { event in
                    NotificationCenter.default.addObserver(forName: event, object: window, queue: .main) {
                        [weak self] _ in
                        DispatchQueue.main.async { [weak self] in self?.connection?.router.updateAvailability() }
                    }
                }
            }
            synchronize()
        }

        func synchronize() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let connection else { return }
                if window == nil {
                    connection.router.disconnect(self)
                } else {
                    connection.router.connect(self)
                }
            }
        }

        func clearObservers() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
        }
    }

    func makeNSView(context: Context) -> WindowView { WindowView() }

    func updateNSView(_ view: WindowView, context: Context) {
        view.connection = self
        view.synchronize()
    }

    static func dismantleNSView(_ view: WindowView, coordinator: ()) {
        view.clearObservers()
        if let router = view.connection?.router {
            DispatchQueue.main.async { router.disconnect(view) }
        }
    }
}
