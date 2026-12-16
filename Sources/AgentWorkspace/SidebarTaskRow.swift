import SwiftUI

struct SidebarTaskRow: View {
    let row: SidebarTasks.Row
    let worktree: ManagedWorktree?
    let hide: () -> Void
    let deleteSavedTask: (() -> Void)?
    @Environment(\.backgroundProminence) private var prominence
    @ViewState private var hovering = false

    @ViewBuilder private var actions: some View {
        Button("Hide from Sidebar", systemImage: "eye.slash", action: hide)
        if let deleteSavedTask {
            Divider()
            Button("Delete Saved Task...", systemImage: "trash", role: .destructive, action: deleteSavedTask)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text(verbatim: row.key).monospacedDigit().fontWeight(.semibold).layoutPriority(1)
                if let worktree {
                    Image(systemName: "arrow.triangle.branch").help(worktree.path)
                }
                Spacer(minLength: 0)
                if let status = row.status {
                    IssueStatus(status: status, github: row.task.isGitHub)
                }
                Group {
                    if deleteSavedTask != nil {
                        Menu("Task Actions", systemImage: "ellipsis.circle") { actions }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden)
                            .help("Hide from Sidebar or delete the saved workflow")
                    } else {
                        Button("Hide from Sidebar", systemImage: "eye.slash", action: hide)
                            .buttonStyle(.borderless).help("Hide from Sidebar")
                    }
                }
                .labelStyle(.iconOnly).fixedSize()
                .opacity(hovering || prominence == .increased ? 1 : 0)
            }
            .lineLimit(1).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: row.title).lineLimit(2).help(row.title)
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu { actions }
        .accessibilityActions { actions }
    }
}

struct HiddenTasksButton: View {
    let rows: [SidebarTasks.Row]
    let restore: (WorkspaceTask) -> Void
    @ViewState private var showing = false
    @ViewState private var query = ""

    private var matches: [SidebarTasks.Row] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return rows }
        return rows.filter { $0.key.localizedStandardContains(text) || $0.title.localizedStandardContains(text) }
    }

    var body: some View {
        Button {
            query = ""
            showing.toggle()
        } label: {
            HStack {
                Label("Hidden items", systemImage: "eye.slash")
                Text("\(rows.count)").monospacedDigit()
                    .padding(.horizontal, 5).background(.quaternary, in: Capsule())
                Spacer()
                Image(systemName: "chevron.right").imageScale(.small)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Restore hidden issues and tasks")
        .padding(.horizontal, 14).padding(.vertical, 10)
        .popover(isPresented: $showing, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Hidden items").font(.headline)
                if rows.count > 6 || !query.isEmpty {
                    TextField("Search hidden items", text: $query)
                        .textFieldStyle(.roundedBorder).disableAutocorrection(true)
                }
                Divider()
                let filtered = matches
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if filtered.isEmpty {
                            Text("No matching items").foregroundStyle(.secondary)
                            Button("Clear Search") { query = "" }.buttonStyle(.borderless)
                        }
                        ForEach(filtered) { row in
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: row.key).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    Text(verbatim: row.title).lineLimit(2).help(row.title)
                                }
                                Spacer()
                                Button("Restore") {
                                    if filtered.count == 1 { showing = false }
                                    restore(row.task)
                                }
                                .controlSize(.small).accessibilityLabel("Restore \(row.key)")
                            }
                            .frame(minHeight: 60)
                        }
                    }
                }
                .frame(height: CGFloat(min(rows.count, 6)) * 60)
            }
            .padding(14).frame(width: 340)
        }
    }
}
