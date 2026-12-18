import SwiftUI

// Keep one flat collection of Ghostty views. Nesting split views by row or
// column would recreate a live terminal whenever it moved between them.
struct TerminalGrid<Launch: View>: View {
    let terminal: TerminalController
    let reviewing: Bool
    let hidden: Bool
    var requestCloseTab: (WorkspaceSession, TerminalTab) -> Void = { _, _ in }
    @ViewBuilder let launch: () -> Launch
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var column: CGFloat = 0.5
    @ViewState private var row: CGFloat = 0.5

    var body: some View {
        GeometryReader { space in
            let split = terminal.isSplit && !reviewing
            let layout = TerminalLayout(size: space.size, count: terminal.panes.count, column: column, row: row)
            ZStack(alignment: .topLeading) {
                ForEach(Array(terminal.panes.enumerated()), id: \.element.id) { index, pane in
                    let active = pane === terminal.activePane
                    let concealed = hidden || (!split && !active)
                    let session = terminal.session(in: pane)
                    let working = pane.phase == .attached && !concealed
                        && session.map { terminal.paneActivity($0).reading.indicator == .working } == true
                    let activity = pane.phase == .attached && !concealed
                        ? session.flatMap(terminal.specialistActivity) : nil
                    let showsPanel = activity?.visible == true
                    let frame = !split && active ? CGRect(origin: .zero, size: space.size) : layout.frames[index]
                    VStack(spacing: 0) {
                        if split {
                            PaneHeader(terminal: terminal, pane: pane, index: index)
                            Divider()
                        }
                        if let session, session.program == .shell, pane.phase == .attached {
                            TerminalTabBar(terminal: terminal, session: session, requestClose: requestCloseTab)
                            Divider()
                        }
                        SpecialistTerminalLayout(showsPanel: showsPanel, collapsed: activity?.collapsed == true) {
                            ZStack {
                                if !pane.needsReload && (active || pane.sessionID != nil) {
                                    TerminalView(terminal: terminal, connectionID: pane.id, hidden: concealed)
                                        .allowsHitTesting(pane.phase == .attached)
                                }
                                if pane.phase != .attached {
                                    if active && pane.sessionID == nil && !pane.needsReload {
                                        launch()
                                    } else {
                                        PanePlaceholder(terminal: terminal, pane: pane)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .overlay(alignment: .bottom) {
                                if working && showsPanel { WorkingBar().transition(.opacity) }
                            }
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: working)
                            .clipped()

                            if let activity, activity.visible, let session {
                                SpecialistActivityView(activity: activity) {
                                    terminal.toggleSpecialists(in: session)
                                }
                                .id(activity.snapshot?.id)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                    }
                    .frame(width: frame.width, height: frame.height)
                    .clipped()
                    .overlay {
                        if !concealed {
                            TerminalFrame(selected: split && active, working: working, showsWorkingBar: !showsPanel)
                        }
                    }
                    .position(x: frame.midX, y: frame.midY)
                    .opacity(concealed ? 0 : 1)
                    .allowsHitTesting(!concealed)
                    .accessibilityHidden(concealed)
                }
                if split {
                    if let line = layout.columnDivider {
                        PaneDivider(line: line, vertical: true, length: space.size.width, fraction: $column)
                    }
                    if let line = layout.rowDivider {
                        PaneDivider(line: line, vertical: false, length: space.size.height, fraction: $row)
                    }
                }
            }
        }
    }
}

struct TerminalLayout {
    let frames: [CGRect]
    var columnDivider: CGRect?
    var rowDivider: CGRect?

    init(size: CGSize, count: Int, column: CGFloat = 0.5, row: CGFloat = 0.5) {
        let width = size.width, height = size.height
        let x = Self.split(width, fraction: column, minimum: 200)
        let y = Self.split(height, fraction: row, minimum: 110)
        let right = max(0, width - x - 1), bottom = max(0, height - y - 1)
        let leftPane = CGRect(x: 0, y: 0, width: x, height: height)
        let topRight = CGRect(x: x + 1, y: 0, width: right, height: y)
        let bottomRight = CGRect(x: x + 1, y: y + 1, width: right, height: bottom)
        let vertical = CGRect(x: x, y: 0, width: 1, height: height)
        let horizontal = CGRect(x: 0, y: y, width: width, height: 1)
        switch count {
        case 2 where width < 620:
            rowDivider = horizontal
            frames = [CGRect(x: 0, y: 0, width: width, height: y),
                CGRect(x: 0, y: y + 1, width: width, height: bottom)]
        case 2:
            columnDivider = vertical
            frames = [leftPane, CGRect(x: x + 1, y: 0, width: right, height: height)]
        case 3:
            columnDivider = vertical
            rowDivider = CGRect(x: x + 1, y: y, width: right, height: 1)
            frames = [leftPane, topRight, bottomRight]
        case 4:
            columnDivider = vertical
            rowDivider = horizontal
            frames = [CGRect(x: 0, y: 0, width: x, height: y), topRight,
                CGRect(x: 0, y: y + 1, width: x, height: bottom), bottomRight]
        default:
            frames = [CGRect(origin: .zero, size: size)]
        }
    }

    private static func split(_ length: CGFloat, fraction: CGFloat, minimum: CGFloat) -> CGFloat {
        let available = max(0, length - 1)
        let limit = min(available / 2, minimum)
        return min(available - limit, max(limit, (available * fraction).rounded()))
    }
}

private struct PaneDivider: View {
    let line: CGRect
    let vertical: Bool
    let length: CGFloat
    @Binding var fraction: CGFloat
    @Environment(\.workspacePalette) private var palette
    @ViewState private var start: CGFloat?
    @ViewState private var hovering = false

    var body: some View {
        Rectangle()
            .fill(hovering || start != nil ? palette.accent : Color(nsColor: .separatorColor))
            .frame(width: line.width, height: line.height)
            .frame(width: vertical ? 9 : line.width, height: vertical ? line.height : 9)
            .contentShape(Rectangle())
            .onHover { over in
                hovering = over
                if over { (vertical ? NSCursor.resizeLeftRight : .resizeUpDown).push() } else { NSCursor.pop() }
            }
            .onTapGesture(count: 2) { fraction = 0.5 }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag in
                    let position = vertical ? line.midX : line.midY
                    if start == nil { start = position }
                    let delta = vertical ? drag.translation.width : drag.translation.height
                    fraction = min(1, max(0, ((start ?? position) + delta) / max(1, length)))
                }
                .onEnded { _ in start = nil })
            .position(x: line.midX, y: line.midY)
    }
}

private struct PaneHeader: View {
    let terminal: TerminalController
    let pane: TerminalPane
    let index: Int
    @Environment(\.workspacePalette) private var palette

    var body: some View {
        let session = terminal.session(in: pane)
        let active = pane === terminal.activePane
        let indicator = session.map { terminal.reading($0).indicator } ?? .quiet
        let accent = palette.accent
        HStack(spacing: 8) {
            Button { terminal.focus(pane) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "\(index + 1).square\(active ? ".fill" : "")")
                        .font(.system(size: 16)).foregroundStyle(active ? accent : .secondary)
                    if let session {
                        Text(verbatim: session.displayName).fontWeight(.semibold)
                            .truncationMode(.middle).layoutPriority(1)
                        ViewThatFits(in: .horizontal) {
                            Text(verbatim: session.directory.lastPathComponent + " · " + session.id.uuidString.prefix(6))
                            Text(verbatim: String(session.id.uuidString.prefix(6)))
                            Color.clear.frame(width: 0, height: 0)
                        }
                        .foregroundStyle(.secondary).font(.caption)
                        if let badge = indicator.badge {
                            Image(systemName: badge.symbol)
                                .foregroundStyle(indicator.tint(in: palette))
                                .help(badge.title)
                        }
                    } else {
                        Text(active ? "New Session" : "Empty Pane").foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(terminal.operation != nil && pane.phase != .attached)
            .help((session.map { "\($0.nameAndProgram) · \($0.directory.path)" } ?? "Select this pane")
                + " (\(WorkspaceCommand.numbered(.pane, index + 1).hint))")
            .accessibilityLabel("Pane \(index + 1), \(session?.nameAndProgram ?? "Empty")")
            .accessibilityValue(indicator.badge?.title ?? "")
            .accessibilityAddTraits(active ? .isSelected : [])
            Menu("Change Session", systemImage: "arrow.left.arrow.right") {
                PaneChoices(terminal: terminal, pane: pane)
            }
            .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
            .help("Change session or swap with another pane")
            .disabled(terminal.operation != nil)
            Button("Close Pane", systemImage: "xmark") { terminal.closePane(pane) }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
                .help("Close this pane and leave its session running")
                .disabled(terminal.operation != nil)
        }
        .font(.callout).lineLimit(1).controlSize(.small)
        .padding(.horizontal, 10).frame(height: 30)
        .background { palette.spectrum.opacity(active ? 0.16 : 0.035) }
        .background(palette.base)
    }
}

private struct PaneChoices: View {
    let terminal: TerminalController
    let pane: TerminalPane

    var body: some View {
        ForEach(terminal.sessions) { session in
            let name = "\(session.displayName) · \(session.directory.lastPathComponent) · \(session.id.uuidString.prefix(6))"
            Button { terminal.resume(session, in: pane) } label: {
                if pane.sessionID == session.id {
                    Label(name, systemImage: "checkmark")
                } else if let index = terminal.panes.firstIndex(where: { $0.sessionID == session.id }) {
                    Label("Swap with Pane \(index + 1) · \(name)", systemImage: "arrow.left.arrow.right")
                } else {
                    Text(verbatim: name)
                }
            }
        }
        Divider()
        Button("New Session", systemImage: "plus") { Task { await terminal.startRepository(in: pane) } }
    }
}

private struct PanePlaceholder: View {
    let terminal: TerminalController
    let pane: TerminalPane

    var body: some View {
        Group {
            if pane.needsReload {
                terminalStatus {
                    Text("Terminal display unavailable")
                    Button("Reload Terminal") { terminal.reload(pane) }
                }
            } else if let operation = terminal.operation(in: pane) {
                terminalStatus {
                    ProgressView().controlSize(.small)
                    Text("\(operation.rawValue)…")
                }
            } else if pane.phase == .connecting {
                terminalStatus {
                    ProgressView().controlSize(.small)
                    Text("Connecting…")
                }
            } else if let session = terminal.session(in: pane) {
                terminalStatus {
                    Text(pane.failure ?? "\(session.nameAndProgram) · Detached").foregroundStyle(.secondary)
                    Button("Resume") { terminal.resume(session) }
                }
            } else {
                EmptyTerminalArtwork(content: .sessionControl) {
                    if terminal.sessions.contains(where: { terminal.pane(showing: $0) == nil }) {
                        Menu("Choose Session") { PaneChoices(terminal: terminal, pane: pane) }
                            .fixedSize()
                    } else {
                        Button("New Session", systemImage: "plus") { Task { await terminal.startRepository(in: pane) } }
                    }
                }
            }
        }
        .disabled(terminal.operation != nil)
    }

    private func terminalStatus<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 8, content: content)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { WorkspaceCanvas() }
    }
}
