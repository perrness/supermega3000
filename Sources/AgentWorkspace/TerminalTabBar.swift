import SwiftUI

struct TerminalTabBar: View {
    let terminal: TerminalController
    let session: WorkspaceSession
    @Environment(\.workspacePalette) private var palette
    @ViewState private var closing: TerminalTab?

    private var tabs: [TerminalTab] { terminal.tabs[session.id] ?? [] }

    var body: some View {
        HStack(spacing: 4) {
            ScrollViewReader { scroll in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        if tabs.isEmpty {
                            Label("Terminal", systemImage: "terminal").padding(.horizontal, 9)
                        }
                        ForEach(tabs) { tab in
                            item(tab).id(tab.id)
                        }
                    }
                    .padding(.leading, 6)
                }
                .onChange(of: tabs.first(where: \.active)?.id, initial: true) { _, active in
                    if let active { scroll.scrollTo(active) }
                }
            }
            Button("New Tab", systemImage: "plus") {
                Task { await terminal.changeTab(.create, in: session) }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .help("Open a new terminal in this session (⌘T)")
            .frame(width: 26, height: 26)
        }
        .padding(.trailing, 6)
        .frame(height: 36)
        .font(.callout)
        .disabled(terminal.operation != nil)
        .background { WorkspaceBanner().opacity(0.72) }
        .background(palette.base)
        .confirmationDialog(
            "Close \(closing?.title ?? "this tab")?",
            isPresented: Binding(get: { closing != nil }, set: { if !$0 { closing = nil } }),
            titleVisibility: .visible, presenting: closing
        ) { tab in
            Button("Close Tab", role: .destructive) {
                Task { await terminal.changeTab(.close(tab.id), in: session) }
            }
        } message: { _ in
            Text("This ends the shell and its running commands for all clients. Other tabs stay open.")
        }
    }

    private func item(_ tab: TerminalTab) -> some View {
        let reading = terminal.reading(tab)
        let badge = reading.indicator.badge
        let label = badge.map { "\(tab.title) · \($0.title)" } ?? tab.title
        return HStack(spacing: 6) {
            Button {
                Task { await terminal.changeTab(.select(tab.id), in: session) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: badge?.symbol ?? "terminal")
                        .foregroundStyle(badge == nil ? palette.accent : reading.indicator.tint(in: palette))
                    Text(verbatim: tab.title).fontWeight(tab.active ? .semibold : .regular)
                        .lineLimit(1).fixedSize()
                }
                .frame(height: 26)
                .padding(.leading, 9).padding(.trailing, tabs.count > 1 ? 0 : 9)
                .contentShape(Rectangle())
            }
            .accessibilityAddTraits(tab.active ? .isSelected : [])
            .accessibilityLabel(label)
            .help(label)
            if tabs.count > 1 {
                Button("Close Tab", systemImage: "xmark") { closing = tab }
                    .font(.caption2.weight(.medium)).labelStyle(.iconOnly)
                    .foregroundStyle(.secondary).padding(.trailing, 8)
                    .help("Close \(tab.title)…")
            }
        }
        .buttonStyle(.plain)
        .background {
            let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
            shape.fill(palette.canvas.opacity(tab.active ? 1 : 0.25))
            if tab.active {
                shape.fill(palette.accent.opacity(0.14))
                if reading.indicator == .working {
                    WorkingOutline()
                } else {
                    shape.strokeBorder(palette.accent.opacity(0.8), lineWidth: 1)
                }
            }
        }
    }
}

struct TerminalCommands: Commands {
    let terminal: TerminalController
    @AppStorage("observeAgentCommands") private var observeAgentCommands = true

    private var session: WorkspaceSession? {
        guard let session = terminal.selected, session.program == .shell, terminal.phase == .attached,
            terminal.operation == nil, terminal.display?.isHidden != true
        else { return nil }
        return session
    }

    private func cycle(_ offset: Int) {
        guard let session, let tabs = terminal.tabs[session.id], tabs.count > 1,
            let current = tabs.firstIndex(where: \.active)
        else { return }
        let next = tabs[(current + offset + tabs.count) % tabs.count]
        Task { await terminal.changeTab(.select(next.id), in: session) }
    }

    var body: some Commands {
        CommandMenu("Terminal") {
            Button("New Tab") {
                if let session { Task { await terminal.changeTab(.create, in: session) } }
            }
            .keyboardShortcut("t")
            Button("Show Previous Tab") { cycle(-1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Button("Show Next Tab") { cycle(1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Divider()
            Toggle("Track Codex and Copilot in New Sessions", isOn: $observeAgentCommands)
                .help(AgentActivityView.privacy)
        }
    }
}
