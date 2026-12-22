import SwiftUI
import Testing

@testable import AgentWorkspace

@Test func terminalLayoutsKeepEachPaneInsideTheWindowWithoutOverlap() {
    for width: CGFloat in [270, 450, 620, 832, 1480] {
        let size = CGSize(width: width, height: 492)
        for count in 1...4 {
            for split: CGFloat in [0, 0.5, 1] {
                let layout = TerminalLayout(size: size, count: count, column: split, row: 1 - split)
                #expect(layout.frames.count == count)
                var area: CGFloat = 0
                for (index, frame) in layout.frames.enumerated() {
                    #expect(CGRect(origin: .zero, size: size).contains(frame))
                    #expect(frame.width >= min(200, (width - 1) / 2) && frame.height >= 110)
                    #expect(!layout.frames.prefix(index).contains(where: frame.intersects))
                    area += frame.width * frame.height
                }
                #expect(area >= (width - 1) * (size.height - 1))
                if count == 2 {
                    #expect((layout.rowDivider != nil) == (width < 620))
                }
            }
        }
    }
}

@MainActor
@Suite(.serialized, .enabled(if: PrivateTmux.available, "Requires tmux on PATH"))
struct TerminalGridTests {
    @Test func plainTerminalDragSelectsTextWhileOptionDragReportsToTmux() async throws {
        _ = NSApplication.shared
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let session = try await tmux.startLegacy(.explore)
        let input = tmux.folder.appendingPathComponent("mouse-input")
        let terminal = TerminalController(manager: tmux.manager)
        defer { terminal.detachAll() }
        await terminal.refresh()
        terminal.resume(session)
        let host = NSHostingView(
            rootView: TerminalGrid(terminal: terminal, reviewing: false, hidden: false) {
                EmptyView()
            })
        let window = KeyTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        try await waitUntil {
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            return terminal.phase == .attached && terminal.display?.attachedSurface?.isMouseCaptured == true
        }
        let display = try #require(terminal.display)
        let surface = try #require(display.attachedSurface)
        try tmux.command(
            session.socket,
            [
                "send-keys", "-t", "=workspace:",
                #"stty raw -echo; printf '\033[?1049h\033[2J\033[Halpha bravo charlie\033[?1002h\033[?1006h\033[?2004h'; exec /bin/cat > '\#(input.path)'"#,
                "Enter",
            ])
        try await waitUntil {
            surface.readScreenText()?.hasPrefix("alpha bravo charlie") == true
                && FileManager.default.fileExists(atPath: input.path)
        }
        #expect(surface.isMouseCaptured)
        let grid = try #require(terminal.size)
        let cellWidth =
            floor((display.bounds.width - 24) / CGFloat(grid.columns) * window.backingScaleFactor)
            / window.backingScaleFactor
        func mouseEvent(
            _ kind: NSEvent.EventType, _ column: Int,
            modifiers: NSEvent.ModifierFlags = [], clicks: Int = 1
        ) throws -> NSEvent {
            let fraction: CGFloat = kind == .leftMouseDown ? 0.25 : 0.75
            let point = NSPoint(x: 12 + (CGFloat(column) + fraction) * cellWidth, y: display.bounds.height - 16)
            return try #require(
                NSEvent.mouseEvent(
                    with: kind, location: display.convert(point, to: nil), modifierFlags: modifiers,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: clicks, pressure: 1))
        }
        func drag(
            from start: Int, to end: Int, down: NSEvent.ModifierFlags = [],
            continuation: NSEvent.ModifierFlags = []
        ) throws {
            display.mouseDown(with: try mouseEvent(.leftMouseDown, start, modifiers: down))
            display.mouseDragged(with: try mouseEvent(.leftMouseDragged, end, modifiers: continuation))
            display.mouseUp(with: try mouseEvent(.leftMouseUp, end, modifiers: continuation))
        }

        try drag(from: 0, to: 4, continuation: .option)
        try #require(surface.readSelection() == "alpha")
        try drag(from: 6, to: 10)
        #expect(surface.readSelection() == "bravo")

        try drag(from: 0, to: 4, down: .option)
        let reports = Data("\u{1b}[<0;1;1M\u{1b}[<32;5;1M\u{1b}[<0;5;1m".utf8)
        try await waitUntil { (try? Data(contentsOf: input)) == reports }
        let wheel = try #require(
            CGEvent(
                scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                wheel1: 1, wheel2: 0, wheel3: 0))
        display.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))

        try drag(from: 0, to: 4)
        #expect(surface.readSelection() == "alpha")

        for clicks in 1...2 {
            display.mouseDown(with: try mouseEvent(.leftMouseDown, 13, clicks: clicks))
            display.mouseUp(with: try mouseEvent(.leftMouseUp, 13, clicks: clicks))
        }
        #expect(surface.readSelection() == "charlie")

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("résumé", forType: .string)
        display.pasteText(from: pasteboard)
        let controls: [(String, String, UInt16)] = [("v", "\u{16}", 9), ("c", "\u{3}", 8)]
        for (key, character, code) in controls {
            let event = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: .control,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: character, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }
        let pasteAndControls = Data("\u{1b}[200~résumé\u{1b}[201~\u{16}\u{3}".utf8)
        try await waitUntil {
            (try? Data(contentsOf: input).suffix(pasteAndControls.count)) == pasteAndControls
        }
        let received = try Data(contentsOf: input)
        #expect(received.starts(with: reports))
        let wheelReports = String(
            decoding: received.dropFirst(reports.count).dropLast(pasteAndControls.count),
            as: UTF8.self)
        #expect(!wheelReports.isEmpty)
        let validWheelReports = wheelReports.components(separatedBy: "\u{1b}[<64;5;1M").allSatisfy(\.isEmpty)
        #expect(validWheelReports, "Unexpected reports: \(String(reflecting: wheelReports))")

        display.mouseDown(with: try mouseEvent(.leftMouseDown, 0, modifiers: .option))
        display.mouseDragged(with: try mouseEvent(.leftMouseDragged, 4, modifiers: .option))
        let editor = NSTextField(frame: NSRect(x: 20, y: 20, width: 100, height: 30))
        host.addSubview(editor)
        editor.selectText(nil)
        #expect(editor.currentEditor() === window.firstResponder)
        display.mouseUp(with: try mouseEvent(.leftMouseUp, 10))
        let marker = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        display.keyDown(with: marker)
        try await waitUntil { (try? Data(contentsOf: input).last) == Character("a").asciiValue }
        #expect(try Data(contentsOf: input) == received + reports + Data("a".utf8))
    }

    @Test func clicksRouteKeystrokesAndPreserveTerminalViewsAcrossLayoutsAndReview() async throws {
        _ = NSApplication.shared
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        for task in WorkspaceTask.local + [.explore] { _ = try await tmux.startLegacy(task) }
        let terminal = TerminalController(manager: tmux.manager)
        defer { terminal.detachAll() }
        await terminal.refresh()
        try #require(terminal.sessions.count == 4)
        var inputs = [URL]()
        for (index, session) in terminal.sessions.enumerated() {
            let path = tmux.folder.appendingPathComponent("input-\(index)")
            inputs.append(path)
            try tmux.command(
                session.socket,
                [
                    "send-keys", "-t", "=workspace:", "stty raw -echo; exec /bin/cat > '\(path.path)'", "Enter",
                ])
        }
        terminal.resume(terminal.sessions[0])
        func grid(reviewing: Bool = false, hidden: Bool = false, theme: WorkspaceTheme = .christmas) -> some View {
            TerminalGrid(terminal: terminal, reviewing: reviewing, hidden: hidden) { Text("Launch") }
                .overlay { WorkspaceEffects() }
                .environment(\.workspaceTheme, theme)
                .environment(\.scenePhase, .active)
        }
        let host = NSHostingView(rootView: grid())
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600),
            styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        func layout() {
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
        }
        layout()
        try await waitUntil { terminal.phase == .attached }
        let original = try #require(terminal.display)
        terminal.toggleSplit()
        try await waitUntil {
            layout()
            return terminal.panes.allSatisfy { $0.phase == .attached && $0.display != nil }
        }
        let displays = terminal.panes.compactMap(\.display)
        try #require(displays.count == 4 && displays[0] === original)
        for index in [3, 1, 2, 0] { terminal.resume(terminal.sessions[index]) }
        #expect(terminal.display === original && original.hasKeyboardFocus)
        let keys: [(String, UInt16)] = [("a", 0), ("b", 11), ("c", 8), ("d", 2)]
        for index in [1, 3, 0, 2] {
            let theme: WorkspaceTheme = index.isMultiple(of: 2) ? .gta6 : .christmas
            host.rootView = grid(theme: theme)
            layout()
            try await waitUntil { displays.allSatisfy { $0.theme == theme } }
            let display = displays[index]
            let center = NSPoint(x: display.bounds.midX, y: display.bounds.midY)
            let hit = try #require(host.hitTest(display.convert(center, to: host.superview)))
            try #require(hit === display)
            let position = display.convert(center, to: nil)
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(
                    NSEvent.mouseEvent(
                        with: kind, location: position, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                if kind == .leftMouseDown { hit.mouseDown(with: event) } else { hit.mouseUp(with: event) }
            }
            #expect(terminal.activeIndex == index && display.hasKeyboardFocus)
            let (key, code) = keys[index]
            for kind in [NSEvent.EventType.keyDown, .keyUp] {
                let event = try #require(
                    NSEvent.keyEvent(
                        with: kind, location: position, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, characters: key,
                        charactersIgnoringModifiers: key,
                        isARepeat: false, keyCode: code))
                window.sendEvent(event)
            }
            try await waitUntil { (try? Data(contentsOf: inputs[index])) == Data(key.utf8) }
        }
        for (index, file) in inputs.enumerated() {
            #expect(try Data(contentsOf: file) == Data(keys[index].0.utf8))
        }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString(" reply", forType: .string)
        terminal.display?.pasteText(from: pasteboard)
        try await waitUntil { (try? Data(contentsOf: inputs[2])) == Data("c reply".utf8) }
        let hiddenSize = try #require(terminal.panes[0].size)
        terminal.toggleSplit()
        try await waitUntil {
            layout()
            return displays[2].frame.width == 1000 && displays[0].isHidden
        }
        #expect(terminal.panes[0].size == hiddenSize)
        terminal.toggleSplit()
        terminal.resume(terminal.sessions[2], in: terminal.panes[0])
        try await waitUntil {
            layout()
            return displays[2].frame.width == 500 && !displays[0].isHidden
        }
        #expect(terminal.display === displays[2] && terminal.panes[2].display === original)
        host.rootView = grid(reviewing: true)
        layout()
        try await waitUntil { displays[2].frame.width == 1000 && displays[1].isHidden }
        host.rootView = grid(reviewing: true, hidden: true)
        layout()
        try await waitUntil { displays.allSatisfy(\.isHidden) }
        host.rootView = grid()
        layout()
        try await waitUntil { displays.allSatisfy { !$0.isHidden && $0.frame.width <= 500 } }
        #expect(terminal.panes.allSatisfy { $0.phase == .attached })
        terminal.focus(terminal.panes[1])
        try #require(displays[1].hasKeyboardFocus)
        terminal.select(.investigate, in: terminal.panes[3])
        #expect(terminal.selected == nil && !displays[1].hasKeyboardFocus)
        #expect(terminal.panes[1].phase == .attached)
    }

    @Test func discoveryWorkersLeaveTabChangesAndInputAvailable() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let first = try await tmux.startLegacy(.explore)
        let second = try await tmux.startLegacy(.investigate)
        let healthy = try await tmux.startLegacy(.change)
        let gate = DiscoveryProbeGate()
        let manager = await SessionManager(
            environment: tmux.environment, store: tmux.manager.store, discoveryDidProbe: gate.didProbe)
        let terminal = TerminalController(manager: manager)
        defer { terminal.detachAll() }
        await terminal.refresh()
        terminal.resume(healthy, keyboard: false)
        let connection = terminal.connectionID
        await terminal.connect(connection, size: tmux.size) { _ in }
        try #require(terminal.phase == .attached)
        await terminal.refreshActivity()
        let before = try #require(terminal.activeTab(in: healthy))

        gate.arm([first.socket, second.socket])
        let old = Task { await terminal.refresh() }
        defer { gate.releaseAll() }
        try await waitUntil { gate.holding == [first.socket, second.socket] }
        try #require(terminal.refreshing)

        await terminal.changeTab(.create, in: healthy)
        try #require(gate.holding == [first.socket, second.socket])
        let after = try #require(terminal.activeTab(in: healthy))
        #expect(after.id != before.id)
        #expect(terminal.allowsInteractiveInput(in: connection))
        #expect(terminal.operation == nil)

        try #require(try tmux.command(healthy.socket, healthy.nameArguments("Newer refresh")) == "updated")
        let new = Task { await terminal.refresh() }
        gate.release(first.socket)
        await new.value
        try #require(gate.holding == [second.socket])
        #expect(gate.maximumActive == 2)
        #expect(gate.usedSingleTwoWorkerQueue)
        #expect(terminal.selected?.displayName == "Newer refresh")

        gate.releaseAll()
        await old.value
        #expect(terminal.selected?.displayName == "Newer refresh")
        #expect(terminal.activeTab(in: healthy)?.id == after.id)
        #expect(terminal.allowsInteractiveInput(in: connection))
    }

    @Test(arguments: [false, true])
    func discoveryKeepsClientsAttachedWhenTmuxUpdatesSocketMode(attachDuringRetry: Bool) async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let session = try await tmux.startLegacy(.explore)
        let second = attachDuringRetry ? try await tmux.startLegacy(.change) : nil
        let gate = DiscoveryProbeGate()
        let manager = await SessionManager(
            environment: tmux.environment, store: tmux.manager.store, discoveryDidProbe: gate.didProbe)
        let terminal = TerminalController(manager: manager)
        defer { terminal.detachAll() }
        await terminal.refresh()
        if second != nil { terminal.setPaneCount(2) }

        func attach(_ session: WorkspaceSession) async throws -> UUID {
            let socket = tmux.folder.appendingPathComponent("tmux-\(getuid())").appendingPathComponent(session.socket)
            let before = try #require(SocketFingerprint.read(socket.path))
            terminal.resume(session, keyboard: false)
            let connection = terminal.connectionID
            await terminal.connect(connection, size: tmux.size) { _ in }
            try #require(terminal.phase == .attached)
            try await waitUntil {
                guard let after = SocketFingerprint.read(socket.path), after.identity == before.identity else {
                    return false
                }
                return after != before
            }
            return connection
        }

        gate.arm([session.socket])
        let refresh = Task { await terminal.refresh() }
        defer { gate.releaseAll() }
        try await waitUntil { gate.holding(session.socket, forVisit: 1) }
        let firstConnection = try await attach(session)

        if let second {
            gate.arm([session.socket])
            gate.release(session.socket)
            try await waitUntil { gate.holding(session.socket, forVisit: 2) }
            let secondConnection = try await attach(second)
            gate.releaseAll()
            await refresh.value
            #expect(terminal.pane(for: secondConnection)?.phase == .attached)
            #expect(terminal.session(in: terminal.activePane)?.id == second.id)
        } else {
            gate.releaseAll()
            await refresh.value
            #expect(terminal.selected?.clients == 1)
        }
        #expect(terminal.pane(for: firstConnection)?.phase == .attached)
        #expect(terminal.pane(for: firstConnection)?.sessionID == session.id)
    }

    @Test func tabChangesEndMouseGesturesAndPreserveLaterEditorFocus() async throws {
        _ = NSApplication.shared
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        _ = try await tmux.startLegacy(.explore)
        _ = try await tmux.startLegacy(.change)
        let terminal = TerminalController(manager: tmux.manager)
        defer { terminal.detachAll() }
        await terminal.refresh()
        terminal.resume(try #require(terminal.sessions.first))
        terminal.setPaneCount(2)
        let host = NSHostingView(
            rootView: TerminalGrid(terminal: terminal, reviewing: false, hidden: false) {
                EmptyView()
            })
        let window = KeyTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
            styleMask: [.titled], backing: .buffered, defer: true)
        let container = NSView(frame: window.contentLayoutRect)
        host.frame = container.bounds
        container.addSubview(host)
        let editor = NSTextField(frame: CGRect(x: 10, y: 10, width: 100, height: 30))
        let otherEditor = NSTextField(frame: CGRect(x: 120, y: 10, width: 100, height: 30))
        container.addSubview(editor)
        container.addSubview(otherEditor)
        window.contentView = container
        defer { window.contentView = nil }
        try await waitUntil {
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            return terminal.panes.allSatisfy { $0.phase == .attached }
        }
        await terminal.refreshActivity()
        let firstPane = terminal.activePane
        let session = try #require(terminal.selected)
        let firstTab = try #require(terminal.activeTab(in: session))
        let display = try #require(firstPane.display)
        let other = try #require(terminal.panes.last)
        editor.selectText(nil)
        let fieldEditor = try #require(editor.currentEditor())
        #expect(window.firstResponder === fieldEditor)

        func changeWhileManagerIsBlocked(_ action: TabAction, during: () async throws -> Void) async throws {
            let ready = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let held = Task { await tmux.manager.holdTabCommand(ready: ready, release: release) }
            defer { release.signal() }
            try await waitUntil { ready.wait(timeout: .now()) == .success }
            let change = Task { await terminal.changeTab(action, in: session) }
            do {
                defer { release.signal() }
                try await waitUntil { terminal.operation == .tab }
                try await during()
            } catch {
                await held.value
                await change.value
                throw error
            }
            await held.value
            await change.value
        }

        try await changeWhileManagerIsBlocked(.create) {
            #expect(window.firstResponder === fieldEditor)
            #expect(editor.currentEditor() === fieldEditor)
            #expect(!terminal.allowsInteractiveInput(in: firstPane.id))
            #expect(terminal.allowsInteractiveInput(in: other.id))
            otherEditor.selectText(nil)
            // AppKit reuses the same field editor for a different owner.
            #expect(otherEditor.currentEditor() === fieldEditor)
        }
        #expect(otherEditor.currentEditor() === window.firstResponder)
        let secondTab = try #require(terminal.activeTab(in: session))
        try #require(secondTab.id != firstTab.id)

        // A verified change transfers focus when the original editor still owns it.
        await terminal.changeTab(.select(secondTab.id), in: session)
        #expect(display.hasKeyboardFocus)

        func recordInput(in tab: TerminalTab) async throws -> URL {
            let input = tmux.folder.appendingPathComponent("tab-\(tab.id)-input")
            try tmux.command(
                session.socket,
                [
                    "send-keys", "-t", "@\(tab.id)",
                    #"stty raw -echo; printf '\033[?1002h\033[?1006h'; exec /bin/cat > '\#(input.path)'"#, "Enter",
                ])
            try await waitUntil { FileManager.default.fileExists(atPath: input.path) }
            return input
        }
        let oldInput = try await recordInput(in: secondTab)
        let newInput = try await recordInput(in: firstTab)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("old tab paste", forType: .string)
        let key = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        func mouse(_ kind: NSEvent.EventType, x: Int) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: kind,
                    location: display.convert(NSPoint(x: x, y: 100), to: nil), modifierFlags: .option,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        display.mouseDown(with: try mouse(.leftMouseDown, x: 100))
        try await waitUntil { (try? Data(contentsOf: oldInput).last) == Character("M").asciiValue }
        let press = try Data(contentsOf: oldInput)
        try await changeWhileManagerIsBlocked(.select(firstTab.id)) {
            #expect(display.hasKeyboardFocus)
            #expect(!terminal.allowsInteractiveInput(in: firstPane.id))
            display.keyDown(with: key)
            display.pasteText(from: pasteboard)
            display.mouseDragged(with: try mouse(.leftMouseDragged, x: 150))
            display.mouseUp(with: try mouse(.leftMouseUp, x: 150))
        }
        #expect(terminal.activeTab(in: session)?.id == firstTab.id)
        display.mouseDragged(with: try mouse(.leftMouseDragged, x: 150))
        display.mouseUp(with: try mouse(.leftMouseUp, x: 150))
        display.keyDown(with: key)
        try await waitUntil { (try? Data(contentsOf: newInput).last) == Character("a").asciiValue }
        #expect(try Data(contentsOf: newInput) == Data("a".utf8))
        #expect(try Data(contentsOf: oldInput) == press)

        // A snapshot notices an external switch after the server has moved to the other app.
        display.mouseDown(with: try mouse(.leftMouseDown, x: 100))
        try await waitUntil { (try? Data(contentsOf: newInput).last) == Character("M").asciiValue }
        try tmux.command(session.socket, ["select-window", "-t", "@\(secondTab.id)"])
        await terminal.refreshActivity()
        try #require(terminal.activeTab(in: session)?.id == secondTab.id)
        display.mouseDragged(with: try mouse(.leftMouseDragged, x: 150))
        display.mouseUp(with: try mouse(.leftMouseUp, x: 150))
        display.keyDown(with: key)
        try await waitUntil { (try? Data(contentsOf: oldInput).last) == Character("a").asciiValue }
        #expect(try Data(contentsOf: oldInput) == press + Data("a".utf8))

        otherEditor.selectText(nil)
        terminal.focus(other, keyboard: false)
        try tmux.command(session.socket, ["new-window", "-d", "-t", "=workspace:"])
        await terminal.refreshActivity()
        let inactive = try #require(terminal.tabs[session.id]?.first { $0.id != firstTab.id && $0.id != secondTab.id })
        try await changeWhileManagerIsBlocked(.close(inactive.id)) {
            #expect(terminal.allowsInteractiveInput(in: firstPane.id))
            #expect(terminal.activePane === other && otherEditor.currentEditor() === window.firstResponder)
        }
        #expect(terminal.tabs[session.id]?.contains(where: { $0.id == inactive.id }) == false)
        try await changeWhileManagerIsBlocked(.close(secondTab.id)) {
            #expect(!terminal.allowsInteractiveInput(in: firstPane.id))
            #expect(terminal.allowsInteractiveInput(in: other.id))
            #expect(terminal.activePane === other && otherEditor.currentEditor() === window.firstResponder)
        }
        #expect(terminal.activePane === other && otherEditor.currentEditor() === window.firstResponder)
        #expect(terminal.tabs[session.id]?.map(\.id) == [firstTab.id])
        await terminal.changeTab(.close(firstTab.id), in: session)
        #expect(terminal.tabs[session.id]?.map(\.id) == [firstTab.id])
    }

    private final class KeyTestWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    @Test func fourIndependentClientsCanMoveAndBeReplacedWithoutBroadcastingInput() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        for task in WorkspaceTask.local + [.explore, .change] { _ = try await tmux.startLegacy(task) }
        let terminal = TerminalController(manager: tmux.manager)
        defer { terminal.detachAll() }
        await terminal.refresh()
        let sessions = terminal.sessions
        try #require(sessions.count == 5)
        let pids = try sessions.map(tmux.pid)
        terminal.resume(sessions[2])
        let original = terminal.activePane
        terminal.toggleSplit()
        terminal.setPaneCount(5)
        let panes = terminal.panes
        try #require(terminal.isSplit && panes.count == 4 && panes[0] === original)
        let order = [2, 0, 1, 3]
        #expect(panes.compactMap(\.sessionID) == order.map { sessions[$0].id })
        var output: [UUID: Data] = [:]
        for (index, pane) in panes.enumerated() {
            let size = try #require(TerminalSize(columns: 80 + index, rows: 20 + index))
            await terminal.connect(pane.id, size: size) { output[pane.id, default: Data()].append($0) }
        }
        try await waitUntil { output.count == 4 }
        for (index, pane) in panes.enumerated() {
            terminal.send(Data("echo pane\(index)-$$; stty size\r".utf8), for: pane.id)
        }
        for (index, pane) in panes.enumerated() {
            try await waitUntil {
                let text = String(decoding: output[pane.id] ?? Data(), as: UTF8.self)
                return text.contains("pane\(index)-\(pids[order[index]])")
                    && text.contains("\(20 + index) \(80 + index)")
            }
            #expect(terminal.session(in: pane)?.clients == 1)
        }

        terminal.resume(sessions[3])
        #expect(terminal.activePane === panes[3] && terminal.task == sessions[3].task)
        terminal.resume(sessions[0], in: panes[3])
        #expect(terminal.panes[1] === panes[3] && terminal.panes[3] === panes[1])
        #expect(terminal.activePane === panes[1] && terminal.selectedID == sessions[0].id)
        terminal.toggleSplit()
        #expect(!terminal.isSplit && terminal.connectionID == panes[1].id)
        terminal.toggleSplit()
        #expect(terminal.panes.allSatisfy { $0.phase == .attached })
        #expect(terminal.panes.map(\.id) == [panes[0], panes[3], panes[2], panes[1]].map(\.id))
        terminal.resume(sessions[4], in: panes[2])
        let replacement = terminal.activePane
        #expect(terminal.activeIndex == 2 && replacement.sessionID == sessions[4].id)
        #expect(terminal.pane(for: panes[2].id) == nil)
        await terminal.connect(replacement.id, size: tmux.size) { output[replacement.id, default: Data()].append($0) }
        terminal.send(Data("echo wrong-pane\r".utf8), for: panes[2].id)
        terminal.rendererFailed(for: panes[2].id)
        terminal.clientExited(.success(1), for: panes[2].id)
        #expect(terminal.phase == .attached && !terminal.needsReload)
        for (index, pane) in panes.enumerated() {
            let text = String(decoding: output[pane.id] ?? Data(), as: UTF8.self)
            for other in order.indices where other != index { #expect(!text.contains("pane\(other)-")) }
        }
        terminal.setPaneCount(3)
        terminal.setPaneCount(2)
        #expect(terminal.panes.count == 2 && terminal.activePane === replacement)
        terminal.closePane(replacement)
        #expect(!terminal.isSplit && terminal.activePane === original && terminal.phase == .attached)
        #expect(try sessions.map(tmux.pid) == pids)
        terminal.detachAll()
        #expect(terminal.phase == .idle && terminal.selected == nil)
        #expect(try await tmux.manager.discover().count == 5)
    }

    @Test func exitsFailuresAndStopsAffectOnlyTheirOwnPane() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        for task in WorkspaceTask.local { _ = try await tmux.startLegacy(task) }
        let terminal = TerminalController(manager: tmux.manager)
        defer { terminal.detachAll() }
        await terminal.refresh()
        terminal.toggleSplit()
        let sessions = terminal.sessions
        let panes = terminal.panes
        try #require(panes.count == 3)
        for pane in panes { await terminal.connect(pane.id, size: tmux.size) { _ in } }
        let selected = try #require(terminal.selected)
        let other = try #require(terminal.session(in: panes[1]))
        await terminal.stop(other)
        #expect(terminal.panes.allSatisfy { $0.phase == .attached })
        terminal.rendererFailed(for: panes[1].id)
        #expect(terminal.panes[1].needsReload && terminal.panes[1].sessionID == other.id)
        #expect(terminal.activePane === panes[0] && !terminal.needsReload && terminal.phase == .attached)
        terminal.reload(terminal.panes[1])
        let newID = terminal.panes[1].id
        await terminal.connect(newID, size: tmux.size) { _ in }
        #expect(terminal.panes[1].phase == .attached && terminal.selectedID == selected.id)
        try await tmux.manager.stop(sessions[2])
        try await waitUntil { terminal.panes[2].sessionID == nil }
        #expect(terminal.panes[1].id == newID && terminal.activePane === panes[0])
        await terminal.stop(selected)
        #expect(terminal.panes[0].sessionID == nil && terminal.panes[1].phase == .attached)
        // Inspect the same servers without superseding the controller's client-exit refresh.
        let inspector = SessionManager(environment: tmux.environment)
        #expect(try await inspector.discover().map(\.id) == [other.id])
    }

    @Test func newSessionsUseEmptyPanesAndFollowTheirOwnRepositoryThroughRestart() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let a = try GitFixture()
        let b = try GitFixture()
        let terminal = TerminalController(manager: a.manager(environment: tmux.environment))
        defer { terminal.detachAll() }
        await terminal.selectRepository(at: a.repository)
        terminal.resize(to: tmux.size, for: terminal.connectionID)
        await terminal.start(terminal.launchRequest())
        let first = try #require(terminal.selected)
        let original = terminal.activePane
        await terminal.connect(original.id, size: tmux.size) { _ in }
        terminal.toggleSplit()
        try #require(terminal.panes.count == 2 && terminal.panes[1].sessionID == nil)
        await terminal.selectRepository(at: b.repository)
        #expect(terminal.activeIndex == 1 && terminal.selected == nil)
        terminal.resize(to: tmux.size, for: terminal.connectionID)
        // The queued focus runs when the main actor yields to the tmux manager.
        let duringLaunch = Task { @MainActor in
            #expect(terminal.operation == .starting)
            terminal.focus(original)
        }
        await terminal.start(terminal.launchRequest())
        await duringLaunch.value
        let second = try #require(terminal.session(in: terminal.panes[1]))
        #expect(second.directory.path == b.repository.path && original.phase == .attached)
        #expect(terminal.reviewContext.checkout?.path == a.repository.path && terminal.selectedID == first.id)
        terminal.resume(second)
        #expect(terminal.reviewContext.checkout?.path == b.repository.path && terminal.selectedID == second.id)
        await terminal.connect(terminal.connectionID, size: tmux.size) { _ in }
        let duringRestart = Task { @MainActor in
            #expect(terminal.operation == .restarting)
            terminal.focus(original)
        }
        await terminal.restart(second)
        await duringRestart.value
        let replacement = try #require(terminal.session(in: terminal.panes[1]))
        #expect(replacement.id != second.id && replacement.directory.path == b.repository.path)
        #expect(terminal.activePane === original && original.phase == .attached)
        terminal.newSession(in: terminal.panes[1])
        #expect(terminal.directory?.path == b.repository.path && terminal.activeIndex == 1)
        terminal.resume(replacement)
        let duringStop = Task { @MainActor in
            #expect(terminal.operation == .stopping)
            terminal.focus(original)
        }
        await terminal.stop(replacement)
        await duringStop.value
        #expect(terminal.activePane === original && terminal.phase == .attached)
        #expect(terminal.panes[1].sessionID == nil && terminal.sessions.map(\.id) == [first.id])
    }
}

private extension SessionManager {
    func holdTabCommand(ready: DispatchSemaphore, release: DispatchSemaphore) {
        ready.signal()
        _ = release.wait(timeout: .now() + .seconds(5))
    }
}
