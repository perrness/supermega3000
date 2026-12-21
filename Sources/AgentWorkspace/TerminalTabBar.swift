import SwiftUI

struct TerminalTabBar: View {
    let terminal: TerminalController
    let session: WorkspaceSession
    @Environment(\.workspacePalette) private var palette
    let requestClose: (WorkspaceSession, TerminalTab) -> Void

    private var tabs: [TerminalTab] { terminal.tabs[session.id] ?? [] }

    var body: some View {
        HStack(spacing: 4) {
            ScrollViewReader { scroll in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        if tabs.isEmpty {
                            Label("Terminal", systemImage: "terminal").padding(.horizontal, 9)
                        }
                        ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                            item(tab, index: index).id(tab.id)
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
    }

    private func item(_ tab: TerminalTab, index: Int) -> some View {
        let reading = terminal.reading(tab)
        let badge = reading.indicator.badge
        let apps = terminal.sessionActivity[session.id]?.tabs.first { $0.id == tab.id }?.apps ?? []
        let status = badge.map { "\(tab.title) · \($0.title)" } ?? tab.title
        let summary = apps.prefix(2).map { app in
            let name = ReviewFile.display(app.name)
            let short = name.count > 40 ? String(name.prefix(40)) + "…" : name
            let ports = app.ports.prefix(2).map { ":\($0)" }
            return ([short] + ports).joined(separator: " ")
        }
        let label = ([status] + summary).joined(separator: " · ")
        return HStack(spacing: 6) {
            Button {
                Task { await terminal.changeTab(.select(tab.id), in: session) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: badge?.symbol ?? "terminal")
                        .foregroundStyle(badge == nil ? palette.accent : reading.indicator.tint(in: palette))
                    Text(verbatim: tab.title).fontWeight(tab.active ? .semibold : .regular)
                        .lineLimit(1).fixedSize()
                    if !apps.isEmpty {
                        Image(systemName: "server.rack").font(.caption2).foregroundStyle(palette.accent)
                            .accessibilityHidden(true)
                    }
                }
                .frame(height: 26)
                .padding(.leading, 9).padding(.trailing, tabs.count > 1 ? 0 : 9)
                .contentShape(Rectangle())
            }
            .accessibilityAddTraits(tab.active ? .isSelected : [])
            .accessibilityLabel(label)
            .help(
                index < 9 && terminal.selectedID == session.id
                    ? "\(label) (\(WorkspaceCommand.numbered(.tab, index + 1).hint))" : label)
            if tabs.count > 1 {
                Button("Close Tab", systemImage: "xmark") { requestClose(session, tab) }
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
