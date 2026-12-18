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

@Test func specialistPanelAdaptsAndReservesNoSpaceWithoutEvidence() {
    for width: CGFloat in [180, 539, 540, 1200] {
        for height: CGFloat in [40, 88, 620] {
            let size = CGSize(width: width, height: height)
            let absent = SpecialistTerminalLayout(showsPanel: false, collapsed: false).frames(in: size)
            #expect(absent.terminal.size == size && absent.panel.isEmpty)
            let open = SpecialistTerminalLayout(showsPanel: true, collapsed: false).frames(in: size)
            #expect(!open.terminal.intersects(open.panel))
            #expect(CGRect(origin: .zero, size: size).contains(open.panel))
            if width < 540 || height < 120 {
                #expect(open.terminal.height > height / 2 && open.panel.minY == open.terminal.maxY)
            } else {
                #expect(open.terminal.height == height && open.panel.minX == open.terminal.maxX)
            }
            let closed = SpecialistTerminalLayout(showsPanel: true, collapsed: true).frames(in: size)
            #expect(closed.terminal.width == width && closed.panel.height <= 28)
        }
    }
}

@Test func shortestSpecialistPanesUseCompactDisclosure() {
    let size = CGSize(width: 224, height: 42)
    for collapsed in [false, true] {
        let layout = SpecialistTerminalLayout(showsPanel: true, collapsed: collapsed).frames(in: size)
        #expect(layout.panel.height >= 18)
        #expect(layout.terminal.height > 0)
        #expect(SpecialistTerminalLayout.compactDisclosure(height: layout.panel.height, collapsed: collapsed))
    }
    let wideShort = SpecialistTerminalLayout(showsPanel: true, collapsed: false)
        .frames(in: CGSize(width: 650, height: 110))
    #expect(wideShort.terminal.width == 650 && wideShort.panel.height == 28)
    #expect(!SpecialistTerminalLayout.compactDisclosure(height: 28, collapsed: true))
    #expect(!SpecialistTerminalLayout.compactDisclosure(height: 120, collapsed: false))
}

@MainActor
@Suite(.serialized, .enabled(if: PrivateTmux.available, "Requires tmux on PATH"))
struct TerminalGridTests {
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
            try tmux.command(session.socket, [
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
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600),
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
                let event = try #require(NSEvent.mouseEvent(
                    with: kind, location: position, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                if kind == .leftMouseDown { hit.mouseDown(with: event) } else { hit.mouseUp(with: event) }
            }
            #expect(terminal.activeIndex == index && display.hasKeyboardFocus)
            let (key, code) = keys[index]
            for kind in [NSEvent.EventType.keyDown, .keyUp] {
                let event = try #require(NSEvent.keyEvent(
                    with: kind, location: position, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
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

    @Test func tabChangesKeepLaterEditorFocusAndClosingABackgroundTabKeepsTheActivePane() async throws {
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
        let host = NSHostingView(rootView: TerminalGrid(terminal: terminal, reviewing: false, hidden: false) {
            EmptyView()
        })
        let window = KeyTestWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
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

        let oldInput = tmux.folder.appendingPathComponent("tab-input")
        try tmux.command(session.socket, [
            "send-keys", "-t", "@\(secondTab.id)", "stty raw -echo; exec /bin/cat > '\(oldInput.path)'", "Enter",
        ])
        try await waitUntil { FileManager.default.fileExists(atPath: oldInput.path) }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("old tab paste", forType: .string)
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        try await changeWhileManagerIsBlocked(.select(firstTab.id)) {
            #expect(display.hasKeyboardFocus)
            display.keyDown(with: key)
            display.pasteText(from: pasteboard)
            try await Task.sleep(for: .milliseconds(100))
            #expect(try Data(contentsOf: oldInput).isEmpty)
        }
        #expect(try Data(contentsOf: oldInput).isEmpty)
        #expect(terminal.activeTab(in: session)?.id == firstTab.id)
        otherEditor.selectText(nil)
        terminal.focus(other, keyboard: false)
        await terminal.changeTab(.close(secondTab.id), in: session)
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
                return text.contains("pane\(index)-\(pids[order[index]])") && text.contains("\(20 + index) \(80 + index)")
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
        #expect(try await tmux.manager.discover().map(\.id) == [other.id])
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
