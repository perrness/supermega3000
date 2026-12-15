import SwiftUI

@MainActor
@Observable
private final class WorktreeInspection {
    private(set) var state: WorktreeStatus?
    private(set) var error: String?
    private var request: UUID?

    func refresh(_ tree: ManagedWorktree?, using manager: SessionManager) async {
        state = nil
        error = nil
        let token = UUID()
        request = token
        guard let tree else { return }
        do {
            let result = try await manager.inspect(tree)
            if request == token && !Task.isCancelled { state = result }
        } catch {
            if request == token && !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

struct GitWorkspaceBar: View {
    let terminal: TerminalController
    let project: JiraProject?
    @ViewState private var showing = false
    @ViewState private var inspection = WorktreeInspection()
    @Environment(\.scenePhase) private var scenePhase

    private var summary: String {
        if let error = terminal.catalogError { return error }
        if let tree = terminal.workspace {
            if let error = inspection.error { return error }
            guard let state = inspection.state, state.workspace == tree else { return "Checking \(tree.branch)..." }
            let detail = state.problem ?? "\(state.changeSummary)  ·  \(state.integrationSummary)"
            return "\(state.actualBranch ?? "Detached HEAD")  ·  \(detail)"
        }
        guard let project else {
            return terminal.task.isJira
                ? "No project mapping available. Choose a repository." : "Optional isolated Git worktree"
        }
        return terminal.catalog.suggestion(for: project).description
    }

    var body: some View {
        HStack {
            Button("Git Workspace...", systemImage: "arrow.triangle.branch") { showing = true }
            Text(verbatim: summary).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(.secondary).help(summary)
            Spacer(minLength: 0)
            if terminal.selected == nil, terminal.launchWorkspace == nil, let tree = terminal.workspace {
                Button("Use Workspace") { terminal.useWorkspace(tree) }
            }
            if terminal.workspace != nil || terminal.catalogError != nil {
                Button("Refresh Workspace", systemImage: "arrow.clockwise") {
                    Task {
                        await terminal.reloadWorkspaces()
                        await inspection.refresh(terminal.workspace, using: terminal.manager)
                    }
                }
                .labelStyle(.iconOnly).help("Refresh workspace status")
            }
        }
        .font(.callout).controlSize(.small)
        .padding(.horizontal, 16).padding(.vertical, 6)
        .task(id: terminal.workspace) { await inspection.refresh(terminal.workspace, using: terminal.manager) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && !showing {
                Task { await inspection.refresh(terminal.workspace, using: terminal.manager) }
            }
        }
        .onChange(of: project) { showing = false }
        .sheet(isPresented: $showing) {
            GitWorkspacePanel(terminal: terminal, task: terminal.task, project: project, inspection: inspection)
        }
    }
}

private struct GitWorkspacePanel: View {
    private enum Confirmation {
        case remove(WorktreeStatus)
        case forget(ManagedWorktree)

        var title: String {
            switch self {
            case .remove: "Remove Worktree"
            case .forget: "Forget Association"
            }
        }
        var message: String {
            switch self {
            case .remove(let state):
                let tree = state.workspace
                return """
                    Remove \(tree.path) from \(tree.repository.path)?
                    \(tree.branch) at \(state.tip.prefix(12)) is reachable from \(tree.base.name).
                    Close external editors and processes first. The branch will be kept.
                    """
            case .forget(let tree):
                return """
                    Forget the saved link to \(tree.path) on \(tree.branch)?
                    No files, branches or sessions will be removed. Manage any remaining checkout manually.
                    """
            }
        }
    }

    let terminal: TerminalController
    let task: WorkspaceTask
    let project: JiraProject?
    let inspection: WorktreeInspection
    @Environment(\.dismiss) private var dismiss
    @ViewState private var preview: WorkspacePreview?
    @ViewState private var base: LocalBranch?
    @ViewState private var component: UInt64?
    @ViewState private var mappingChoice: LocalRepository?
    @ViewState private var confirmation: Confirmation?
    @ViewState private var busy = false
    @ViewState private var error: String?

    private var tree: ManagedWorktree? { terminal.catalog.workspace(for: task) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Git Workspace").font(.title2.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let tree { existing(tree) } else { creation }
                    if let project { mapping(project) }
                    if !terminal.catalog.mappings.isEmpty {
                        DisclosureGroup("All Saved Mappings") {
                            ForEach(terminal.catalog.mappings, id: \.key) { item in
                                savedMapping(item)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .disabled(busy || !terminal.catalogLoaded)
            }
            if let message = error ?? terminal.catalogError {
                Label(message, systemImage: "exclamationmark.triangle").textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if busy { ProgressView("Checking workspace...").controlSize(.small) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                if tree == nil, let preview, let base {
                    Button("Create Worktree") {
                        perform {
                            let catalog = try await terminal.manager.create(preview, from: base)
                            terminal.applyCatalog(catalog)
                            if let saved = catalog.workspace(for: task) { terminal.useWorkspace(saved) }
                            dismiss()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!terminal.catalogLoaded)
                }
            }
            .disabled(busy)
        }
        .padding(22).frame(width: 610, height: project == nil ? 430 : 560)
        .interactiveDismissDisabled(busy)
        .confirmationDialog(
            "\(confirmation?.title ?? "Change Workspace")?",
            isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
            titleVisibility: .visible, presenting: confirmation
        ) { action in
            Button(action.title, role: .destructive) {
                perform {
                    switch action {
                    case .remove(let state): terminal.applyCatalog(try await terminal.manager.remove(state))
                    case .forget(let saved): terminal.applyCatalog(try await terminal.manager.forget(saved))
                    }
                    dismiss()
                }
            }
        } message: { action in
            Text(verbatim: action.message)
        }
    }

    @ViewBuilder private var creation: some View {
        Text("Choose a trusted main checkout. Git will use a committed local base, not uncommitted changes.")
        if let project {
            let suggestion = terminal.catalog.suggestion(for: project)
            Text(verbatim: suggestion.description).textSelection(.enabled)
        }
        HStack {
            Button("Choose Repository...") { chooseRepository() }
            if let project, let suggested = terminal.catalog.suggestion(for: project).repository {
                Button("Inspect Suggestion") { inspect(suggested) }
            }
        }
        if let preview {
            path("Repository", preview.repository.path)
            Picker("Local base", selection: $base) {
                Text("Select a branch").tag(LocalBranch?.none)
                ForEach(preview.bases, id: \.self) { branch in
                    Text(verbatim: "\(branch.name)  \(branch.tip.prefix(12))").tag(Optional(branch))
                }
            }
            if preview.branch != task.workspaceBranch {
                Text("The original branch name is taken. Git will create a new numbered branch.")
                    .foregroundStyle(.secondary)
            }
            path("New branch", preview.branch)
            path("Destination", preview.path)
            Text("Creation does not start a session.").font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func existing(_ tree: ManagedWorktree) -> some View {
        path("Repository", tree.repository.path)
        path("Worktree", tree.path)
        path("Local base", "\(tree.base.name)  (created from \(tree.base.tip.prefix(12)))")
        if let state = inspection.state, state.workspace == tree {
            path("Branch", "\(state.actualBranch ?? "Detached HEAD")  \(state.tip.prefix(12))")
            Text(verbatim: "\(state.changeSummary)  ·  \(state.integrationSummary)").font(.headline)
            if let reason = state.removalBlock { Text(verbatim: reason).foregroundStyle(.secondary) }
        } else {
            path("Saved branch", tree.branch)
            if let error = inspection.error { Text(verbatim: error) } else { ProgressView().controlSize(.small) }
        }
        HStack {
            Button("Refresh Status") {
                perform { await inspection.refresh(tree, using: terminal.manager) }
            }
            Spacer()
            if inspection.error != nil || inspection.state?.problem != nil {
                Button("Forget Association...") { confirmation = .forget(tree) }
            }
            if let state = inspection.state, state.workspace == tree {
                Button("Remove Worktree...", role: .destructive) { confirmation = .remove(state) }
                    .disabled(state.removalBlock != nil)
            }
        }
    }

    private func mapping(_ project: JiraProject) -> some View {
        let key = project.key(componentID: component)
        let saved = terminal.catalog.mappings.first { $0.key == key }?.repository
        let target = mappingChoice ?? preview?.repository ?? tree?.repository
        return GroupBox("Jira mapping") {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Scope", selection: $component) {
                    Text(verbatim: "Project: \(project.project.name) (\(project.project.id))").tag(UInt64?.none)
                    ForEach(project.components) { item in
                        Text(verbatim: "Component: \(item.name) (\(item.id))").tag(Optional(item.id))
                    }
                }
                path("Saved", saved?.path ?? "None")
                if let target { path("Map to", target.path) }
                HStack {
                    if let saved {
                        Button("Forget Mapping") { save(key, nil) }
                        if tree == nil { Button("Inspect Saved") { inspect(saved) } }
                    }
                    Spacer()
                    if tree != nil { Button("Choose Repository...") { chooseRepository() } }
                    Button(saved == nil ? "Save Mapping" : "Replace Mapping") { save(key, target) }
                        .disabled(target == nil || target == saved)
                }
            }
            .padding(8)
        }
    }

    private func savedMapping(_ item: RepositoryMapping) -> some View {
        let key = item.key
        let suffix = key.componentID.map { ", component \($0)" } ?? ""
        return HStack {
            VStack(alignment: .leading) {
                Text(verbatim: "Cloud \(key.cloudID) · project \(key.projectID)\(suffix)").font(.caption)
                Text(verbatim: item.repository.path).textSelection(.enabled)
            }
            Spacer()
            Button("Forget") { save(key, nil) }
        }
        .padding(.vertical, 4)
    }

    private func path(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Text(verbatim: value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func save(_ key: MappingKey, _ repository: LocalRepository?) {
        perform { terminal.applyCatalog(try await terminal.manager.setMapping(key, to: repository)) }
    }

    private func inspect(_ saved: LocalRepository) {
        select(URL(fileURLWithPath: saved.path, isDirectory: true), expecting: saved)
    }

    private func chooseRepository() {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = "Inspect Repository"
        panel.beginSheetModal(for: window) { result in
            if result == .OK, let url = panel.url, terminal.task == task { select(url) }
        }
    }

    private func select(_ url: URL, expecting saved: LocalRepository? = nil) {
        preview = nil
        base = nil
        mappingChoice = nil
        perform {
            if tree == nil {
                preview = try await terminal.manager.preview(task: task, at: url, expecting: saved)
            } else {
                mappingChoice = try await terminal.manager.repository(at: url)
            }
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy, terminal.task == task else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                try await action()
            } catch {
                self.error = error.localizedDescription
                await terminal.reloadWorkspaces()
                if let tree { await inspection.refresh(tree, using: terminal.manager) }
            }
        }
    }
}
