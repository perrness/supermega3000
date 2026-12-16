import GhosttyTerminal
import SwiftUI

enum Assets {
    static let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
    static let tmux = bundle.url(forResource: "tmux", withExtension: "conf")
}

extension WorkspaceTheme {
    fileprivate var terminalTheme: TerminalTheme {
        let light = TerminalConfiguration.alabaster.background("ffffff").foreground("202328")
            .cursorColor("202328").selectionBackground("b9d9fc")
        let dark = TerminalConfiguration.afterglow.background("1c1d20").foreground("e6e7eb")
            .cursorColor("e6e7eb").selectionBackground("365777")
        let colors: TerminalConfiguration
        switch self {
        case .system: return TerminalTheme(light: light, dark: dark)
        case .light: colors = light
        case .dark: colors = dark
        case .christmas:
            colors = dark.background("0a1f1a").foreground("fff5dd").cursorColor("ffcc66")
                .selectionBackground("713747")
                .palette(1, color: "ff7785").palette(2, color: "76e5a6")
                .palette(3, color: "ffcc66").palette(4, color: "95caff")
                .palette(5, color: "f5a2d0").palette(6, color: "86e3d4")
        case .gta6:
            colors = dark.background("1a0f2e").foreground("fff1ff").cursorColor("59f0e8")
                .selectionBackground("633276")
                .palette(1, color: "ff776d").palette(2, color: "51efb1")
                .palette(3, color: "ffb477").palette(4, color: "94aaff")
                .palette(5, color: "ff72d4").palette(6, color: "59f0e8")
        }
        return TerminalTheme(light: colors, dark: colors)
    }
}

// Ghostty owns the grid, rendering, keyboard/IME and mouse. The app still
// owns the PTY so reconnecting a view can only attach to the requested tmux.
@MainActor
final class TerminalDisplay: AppTerminalView {
    private weak var terminal: TerminalController?
    private let connectionID: UUID
    private var attaching = false
    private var viewport: TerminalSize?
    let transport: InMemoryTerminalSession
    var theme: WorkspaceTheme {
        didSet {
            if oldValue != theme { _ = controller?.setTheme(theme.terminalTheme) }
        }
    }

    init(terminal: TerminalController, connectionID: UUID, theme: WorkspaceTheme) {
        self.terminal = terminal
        self.connectionID = connectionID
        self.theme = theme
        transport = InMemoryTerminalSession(
            write: { [weak terminal] bytes in
                DispatchQueue.main.async { terminal?.send(bytes, for: connectionID) }
            },
            resize: { [weak terminal] grid in
                guard let size = TerminalSize(columns: Int(grid.columns), rows: Int(grid.rows)) else { return }
                DispatchQueue.main.async {
                    guard let display = terminal?.pane(for: connectionID)?.display else { return }
                    display.viewport = size
                    display.applyViewport()
                }
            }, suppressesPixelOnlyResizes: true)
        super.init(frame: .zero)
        configuration = TerminalSurfaceOptions(backend: .inMemory(transport))
        let config = TerminalConfiguration.default.fontSize(13).windowPaddingX(12).windowPaddingY(12)
            .custom("clipboard-read", "deny").custom("clipboard-write", "deny")
            .custom("mouse-shift-capture", "never").custom("keybind", "clear")
        controller = GhosttyTerminal.TerminalController(configuration: config, theme: theme.terminalTheme)
        setAccessibilityLabel("Terminal")
    }

    private func applyViewport() {
        guard let terminal, let pane = terminal.pane(for: connectionID), pane.display === self,
            let size = viewport
        else { return }
        if !isHidden { pane.resize(to: size) }
        guard pane.phase == .connecting, !attaching else { return }
        attaching = true
        Task { [weak self] in
            guard let self, pane.display === self else { return }
            await terminal.connect(connectionID, size: size) { [weak self] data in
                guard let self else { throw LaunchError.resources }
                try await self.render(data)
            }
            if pane === terminal.activePane && pane.phase == .attached {
                focusTerminal(automatically: true)
            }
        }
    }

    func render(_ data: Data) async throws {
        let transport = self.transport
        transport.receive(data)
        // Let Ghostty parse on its serial queue, keeping at most one PTY chunk in flight.
        let parsed = await Task.detached { transport.waitForPendingOutput() }.value
        guard parsed else { throw LaunchError.resources }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard !isHidden, window?.attachedSheet == nil, let terminal,
            let pane = terminal.pane(for: connectionID), pane.phase == .attached
        else { return }
        terminal.focus(pane)
        if terminal.activePane === pane { super.mouseDown(with: event) }
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.shift, .command, .control, .option])
        if event.keyCode == 36, modifiers == .shift, !hasMarkedText(),
            let terminal, let pane = terminal.pane(for: connectionID),
            let session = terminal.session(in: pane),
            session.program != .shell || terminal.activeTab(in: session)?.agent?.isForeground == true
        {
            terminal.send(Data([10]), for: connectionID)
            return
        }
        super.keyDown(with: event)
    }

    var hasKeyboardFocus: Bool { window?.firstResponder === self }

    func releaseKeyboard() {
        if hasKeyboardFocus { window?.makeFirstResponder(nil) }
    }

    func show(_ visible: Bool) {
        guard isHidden == visible else { return }
        if !visible { releaseKeyboard() }
        isHidden = !visible
        setSurfaceVisible(visible)
        if visible {
            fitToSize()
            DispatchQueue.main.async { [weak self] in self?.applyViewport() }
        }
    }

    func focusTerminal(automatically: Bool = false) {
        guard !isHidden, let window, window.attachedSheet == nil,
            !automatically || !(window.firstResponder is NSText)
        else { return }
        acquireProgrammaticFocus()
    }

    func pasteText(from pasteboard: NSPasteboard = .general) {
        guard let text = pasteboard.string(forType: .string), acquireProgrammaticFocus() else { return }
        pasteWithProtection(text: text)
    }

    func insertReviewReference(_ text: String) -> Bool {
        guard !isHidden, window?.attachedSheet == nil, acquireProgrammaticFocus() else { return false }
        return paste(text: text)
    }
}

// Capture the attachment the button was shown for. A delayed click must never reach a
// different pane, a reconnected client or a shell. Only a single printable reference is pasted.
@MainActor
struct ReviewChat {
    let sessionID: UUID
    let insert: (String) async throws -> Bool
}

extension TerminalController {
    var reviewChat: ReviewChat? {
        guard let session = selected, phase == .attached, operation == nil, reviewContext.checkout != nil
        else { return nil }
        let tab = activeTab(in: session)
        guard session.program != .shell || tab?.agent != nil else { return nil }
        return ReviewChat(sessionID: session.id) { [weak self, connectionID, reviewContext] text in
            guard let self, !text.isEmpty, text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
            else { return false }
            // The sidebar may be up to one poll behind the actual foreground job.
            // Check tmux even if the user switched tabs from an external client.
            if let tab {
                guard let live = try await self.manager.terminalSnapshot(session),
                    live.tabs.first(where: \.active) == tab, tab.agent?.isForeground == true
                else { return false }
            }
            guard self.connectionID == connectionID, self.reviewContext == reviewContext,
                self.selected?.matches(session) == true, self.phase == .attached, self.operation == nil,
                self.activeTab(in: session) == tab, let display = self.display
            else { return false }
            return display.insertReviewReference("[\(text)] ")
        }
    }
}

struct TerminalView: NSViewRepresentable {
    let terminal: TerminalController
    let connectionID: UUID
    let hidden: Bool
    @Environment(\.workspaceTheme) private var theme

    func makeNSView(context: Context) -> TerminalDisplay {
        let display = TerminalDisplay(terminal: terminal, connectionID: connectionID, theme: theme)
        terminal.pane(for: connectionID)?.display = display
        return display
    }

    func updateNSView(_ view: TerminalDisplay, context: Context) {
        view.theme = theme
        guard view.isHidden != hidden else { return }
        view.show(!hidden)
        if !hidden, connectionID == terminal.connectionID, terminal.phase == .attached {
            view.focusTerminal(automatically: true)
        }
    }

    static func dismantleNSView(_ view: TerminalDisplay, coordinator: ()) {
        view.releaseKeyboard()
        view.controller = nil
    }
}
