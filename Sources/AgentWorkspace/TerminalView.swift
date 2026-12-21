import GhosttyTerminal
import SwiftUI

enum Assets {
    static let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
    static let tmux = bundle.url(forResource: "tmux", withExtension: "conf")
}

private extension WorkspaceTheme.TerminalColors {
    var configuration: TerminalConfiguration {
        func hex(_ value: UInt32) -> String { String(format: "%06x", value) }
        return TerminalConfiguration { builder in
            builder.withBackground(hex(background))
            builder.withForeground(hex(foreground))
            builder.withCursorColor(hex(cursor))
            builder.withCursorText(hex(background))
            builder.withSelectionBackground(hex(selection))
            builder.withMinimumContrast(4.5)
            for (index, color) in ansi.enumerated() {
                builder.withPalette(index, color: hex(color))
            }
        }
    }
}

extension WorkspaceTheme {
    var terminalTheme: TerminalTheme {
        TerminalTheme(
            light: palette(for: .light).terminal.configuration,
            dark: palette(for: .dark).terminal.configuration)
    }
}

// Ghostty owns the grid, rendering, keyboard/IME and mouse. The app still
// owns the PTY so reconnecting a view can only attach to the requested tmux.
@MainActor
final class TerminalDisplay: AppTerminalView, TerminalSurfaceLifecycleDelegate {
    private struct LeftGesture {
        let sessionID: UUID
        let tabID: UInt32?
        let selectsLocally: Bool
        let modifiers: NSEvent.ModifierFlags
        var lastEvent: NSEvent

        func adjustedEvent(_ event: NSEvent) -> NSEvent? {
            guard event.modifierFlags != modifiers else { return event }
            return NSEvent.mouseEvent(
                with: event.type, location: event.locationInWindow, modifierFlags: modifiers,
                timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
                eventNumber: event.eventNumber, clickCount: event.clickCount, pressure: event.pressure)
        }
    }

    private weak var terminal: TerminalController?
    private let connectionID: UUID
    private var attaching = false
    private var viewport: TerminalSize?
    private(set) weak var attachedSurface: TerminalSurface?
    private var leftGesture: LeftGesture?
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
        delegate = self
        configuration = TerminalSurfaceOptions(backend: .inMemory(transport))
        let config = TerminalConfiguration.default.fontSize(13).windowPaddingX(12).windowPaddingY(12)
            .custom("clipboard-read", "deny").custom("clipboard-write", "deny")
            .custom("mouse-reporting", "true").custom("copy-on-select", "none")
            .custom("mouse-shift-capture", "never").custom("keybind", "clear")
        controller = GhosttyTerminal.TerminalController(configuration: config, theme: theme.terminalTheme)
        setAccessibilityLabel("Terminal")
    }

    func terminalDidAttachSurface(_ surface: TerminalSurface) {
        attachedSurface = surface
    }

    func terminalDidDetachSurface() {
        leftGesture = nil
        attachedSurface = nil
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
            terminal.focusWhenReady(self, in: pane)
        }
    }

    func render(_ data: Data) async throws {
        let transport = self.transport
        transport.receive(data)
        // Let Ghostty parse on its serial queue, keeping at most one PTY chunk in flight.
        let parsed = await Task.detached { transport.waitForPendingOutput() }.value
        guard parsed else { throw LaunchError.resources }
    }

    // Gate input at the AppKit boundary. The transport must still forward
    // Ghostty's protocol replies while tmux changes the active window.
    private var acceptsInteractiveInput: Bool {
        terminal?.allowsInteractiveInput(in: connectionID) == true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var interactiveMousePane: TerminalPane? {
        guard acceptsInteractiveInput, !isHidden, let window, window.attachedSheet == nil,
            let pane = terminal?.pane(for: connectionID), pane.display === self, pane.phase == .attached,
            attachedSurface != nil
        else { return nil }
        return pane
    }

    private func tabID(in pane: TerminalPane) -> UInt32? {
        guard let terminal, let session = terminal.session(in: pane) else { return nil }
        return terminal.activeTab(in: session)?.id
    }

    private func gestureMatches(_ gesture: LeftGesture, in pane: TerminalPane?) -> Bool {
        guard let pane, pane.sessionID == gesture.sessionID, terminal?.session(in: pane) != nil else { return false }
        return gesture.tabID == tabID(in: pane)
    }

    private func dispatchMouseEvent(locally: Bool, _ dispatch: () -> Void) {
        guard locally, let surface = attachedSurface, surface.isMouseCaptured else {
            dispatch()
            return
        }
        // Keep Ghostty's native selection and restore reporting before any other input.
        guard surface.performBindingAction("toggle_mouse_reporting") else { return }
        defer { surface.performBindingAction("toggle_mouse_reporting") }
        dispatch()
    }

    func finishLeftGesture() {
        endLeftGesture(discard: false)
    }

    func discardLeftGesture() {
        endLeftGesture(discard: true)
    }

    private func endLeftGesture(discard: Bool) {
        guard let gesture = leftGesture else { return }
        leftGesture = nil
        // Pane focus may already have moved. Release through the original connection
        // while it still shows the gesture's tab, or only reset Ghostty's held button.
        let locally = discard || gesture.selectsLocally || !gestureMatches(gesture, in: interactiveMousePane)
        dispatchMouseEvent(locally: locally) { super.mouseUp(with: gesture.lastEvent) }
    }

    override func mouseDown(with event: NSEvent) {
        finishLeftGesture()
        guard let terminal, let pane = interactiveMousePane, let sessionID = pane.sessionID else { return }
        terminal.focus(pane)
        guard terminal.activePane === pane else { return }
        let flags = event.modifierFlags
        let modifiers = flags.intersection([.shift, .command, .control, .option])
        var gesture = LeftGesture(
            sessionID: sessionID, tabID: tabID(in: pane), selectsLocally: modifiers.isEmpty,
            modifiers: modifiers == .option ? flags.subtracting(.option) : flags, lastEvent: event)
        guard let adjusted = gesture.adjustedEvent(event) else { return }
        gesture.lastEvent = adjusted
        leftGesture = gesture
        dispatchMouseEvent(locally: gesture.selectsLocally) { super.mouseDown(with: adjusted) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let gesture = leftGesture else { return }
        guard gestureMatches(gesture, in: interactiveMousePane), terminal?.activePane.id == connectionID,
            let adjusted = gesture.adjustedEvent(event)
        else {
            finishLeftGesture()
            return
        }
        leftGesture?.lastEvent = adjusted
        dispatchMouseEvent(locally: gesture.selectsLocally) { super.mouseDragged(with: adjusted) }
    }

    override func mouseUp(with event: NSEvent) {
        guard let gesture = leftGesture else { return }
        guard gestureMatches(gesture, in: interactiveMousePane), terminal?.activePane.id == connectionID,
            let adjusted = gesture.adjustedEvent(event)
        else {
            finishLeftGesture()
            return
        }
        leftGesture = nil
        dispatchMouseEvent(locally: gesture.selectsLocally) { super.mouseUp(with: adjusted) }
    }

    override func mouseMoved(with event: NSEvent) {
        if event.type == .mouseMoved { finishLeftGesture() }
        super.mouseMoved(with: event)
    }

    override func resignFirstResponder() -> Bool {
        finishLeftGesture()
        return super.resignFirstResponder()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow { finishLeftGesture() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func keyDown(with event: NSEvent) {
        guard acceptsInteractiveInput else { return }
        let modifiers = event.modifierFlags.intersection([.shift, .command, .control, .option])
        // Release before tmux can consume its prefix and select another window.
        if modifiers == .control, event.characters == "\u{2}" || event.charactersIgnoringModifiers == "b" {
            finishLeftGesture()
        }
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

    override func keyUp(with event: NSEvent) {
        if acceptsInteractiveInput { super.keyUp(with: event) }
    }

    override func flagsChanged(with event: NSEvent) {
        if acceptsInteractiveInput { super.flagsChanged(with: event) }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        if acceptsInteractiveInput {
            super.insertText(string, replacementRange: replacementRange)
        } else {
            unmarkText()
        }
    }

    override func paste(_ sender: Any?) {
        if acceptsInteractiveInput { super.paste(sender) }
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        acceptsInteractiveInput && super.performDragOperation(sender)
    }

    var hasKeyboardFocus: Bool { window?.firstResponder === self }

    func releaseKeyboard() {
        finishLeftGesture()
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
        guard acceptsInteractiveInput, !isHidden, let window, window.attachedSheet == nil,
            !automatically || !(window.firstResponder is NSText)
        else { return }
        acquireProgrammaticFocus()
    }

    func pasteText(from pasteboard: NSPasteboard = .general) {
        guard acceptsInteractiveInput, let text = pasteboard.string(forType: .string), acquireProgrammaticFocus()
        else { return }
        pasteWithProtection(text: text)
    }

    func insertReviewReference(_ text: String) -> Bool {
        guard acceptsInteractiveInput, !isHidden, window?.attachedSheet == nil, acquireProgrammaticFocus()
        else { return false }
        return paste(text: text)
    }
}

// Keep the intended attachment throughout prompt editing and verify it again before pasting.
@MainActor
struct ReviewChat {
    let sessionID: UUID
    let provider: Program?
    let isAvailable: () async throws -> Bool
    private let paste: (String, @MainActor () -> Bool) async throws -> Bool

    init(
        sessionID: UUID, provider: Program? = nil, isAvailable: @escaping () async throws -> Bool,
        paste: @escaping (String, @MainActor () -> Bool) async throws -> Bool
    ) {
        self.sessionID = sessionID
        self.provider = provider
        self.isAvailable = isAvailable
        self.paste = paste
    }

    func insert(_ text: String, asPrompt: Bool = false, isCurrent: @MainActor () -> Bool = { true }) async throws
        -> Bool
    {
        guard asPrompt ? ReviewPrompt.accepts(text) : ReviewPrompt.isPrintable(text) else { return false }
        return try await paste(asPrompt ? text : "[\(text)] ", isCurrent)
    }
}

extension TerminalController {
    var reviewChat: ReviewChat? { capturedChat(verifyCheckout: false) }
    var skillChat: ReviewChat? { capturedChat(verifyCheckout: true) }

    private func capturedChat(verifyCheckout: Bool) -> ReviewChat? {
        guard let session = selected, phase == .attached, operation == nil, let checkout = reviewContext.checkout
        else { return nil }
        let tab = activeTab(in: session)
        let directAgent = activePane.directReviewAgent
        guard tab?.agent?.isForeground == true || directAgent != nil else { return nil }
        let provider = tab?.agent?.program ?? session.program
        weak let originalDisplay = display
        func skillProcess() -> TerminalProcessScanner.Identity? {
            if let agent = tab?.agent, let helper = TerminalProcessScanner.Identity(agent.pid) {
                return TerminalProcessScanner.foregroundChild(of: helper)
            }
            return directAgent.flatMap { TerminalProcessScanner.Identity($0.pid) }
        }
        let originalAgent = verifyCheckout ? skillProcess() : nil
        if verifyCheckout && originalAgent == nil { return nil }

        @MainActor func destination(
            _ controller: TerminalController, connection: UUID, context: ReviewContext
        ) -> TerminalDisplay? {
            guard !Task.isCancelled, controller.connectionID == connection, controller.reviewContext == context,
                controller.selected?.matches(session) == true, controller.phase == .attached,
                controller.operation == nil,
                controller.activeTab(in: session) == tab, let display = controller.display, !display.isHidden
            else { return nil }
            if verifyCheckout {
                guard display === originalDisplay, let originalAgent, let agent = skillProcess(),
                    originalAgent.sameProcess(as: agent), agent.foreground,
                    TerminalProcessScanner.isInsideCheckout(checkout.path, process: agent)
                else { return nil }
            }
            return display
        }

        @MainActor func foreground(in controller: TerminalController) async throws -> Bool {
            if let tab {
                let tabs = try await controller.manager.sessionTabs(session)
                return tabs?.first(where: \.active) == tab && tab.agent?.isForeground == true
            }
            guard let directAgent else { return false }
            let live = try await controller.manager.directReviewAgent(in: session)
            return directAgent.sameProcess(as: live) && live?.foreground == true
        }

        return ReviewChat(
            sessionID: session.id, provider: provider,
            isAvailable: { [weak self, connectionID, reviewContext] in
                guard let self, destination(self, connection: connectionID, context: reviewContext) != nil,
                    try await foreground(in: self)
                else { return false }
                return destination(self, connection: connectionID, context: reviewContext) != nil
            },
            paste: { [weak self, connectionID, reviewContext] text, isCurrent in
                guard let self, destination(self, connection: connectionID, context: reviewContext) != nil,
                    try await foreground(in: self),
                    let display = destination(self, connection: connectionID, context: reviewContext), isCurrent()
                else { return false }
                return display.insertReviewReference(text)
            })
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
        if !hidden, let pane = terminal.pane(for: connectionID) {
            terminal.focusWhenReady(view, in: pane)
        }
    }

    static func dismantleNSView(_ view: TerminalDisplay, coordinator: ()) {
        view.releaseKeyboard()
        view.controller = nil
    }
}
