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
    @Bindable var terminal: TerminalController
    let project: JiraProject?
    let suggestedName: String
    let narrow: Bool
    @ViewState private var showing = false
    @ViewState private var inspection = WorktreeInspection()
    @Environment(\.scenePhase) private var scenePhase

    private var configuring: Bool { terminal.repository != nil && terminal.selected == nil }
    private var summary: String {
        if let error = terminal.catalogError { return error }
        if let tree = terminal.workspace, !configuring || terminal.launchMode == .worktree {
            if let error = inspection.error { return error }
            guard let state = inspection.state, state.workspace == tree else { return "Checking \(tree.branch)..." }
            let detail = state.problem ?? "\(state.changeSummary)  ·  \(state.integrationSummary)"
            return "\(state.actualBranch ?? "Detached HEAD")  ·  \(detail)"
        }
        if configuring {
            return terminal.checkoutError ?? terminal.checkout?.headLabel ?? "Reading branches..."
        }
        if let project { return terminal.catalog.suggestion(for: project).description }
        return "Select a repository in the sidebar to use Git."
    }

    private func toggle(_ mode: TerminalController.LaunchMode) -> Binding<Bool> {
        Binding(
            get: { terminal.launchMode == mode },
            set: { terminal.launchMode = $0 ? mode : .current })
    }

    private var row: AnyLayout {
        narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 12))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            row {
                if configuring {
                    HStack(spacing: 12) {
                        Toggle("Use worktree", isOn: toggle(.worktree)).fixedSize()
                            .help("Open the saved checkout or create one beside this repository when you start")
                        Toggle("New branch", isOn: toggle(.branch)).fixedSize()
                            .help("Create and switch to a new branch in the main checkout when you start")
                    }
                }
                HStack(spacing: 12) {
                    Label {
                        Text(verbatim: summary).lineLimit(1).truncationMode(.middle)
                    } icon: {
                        Image(systemName: "arrow.triangle.branch")
                    }
                    .foregroundStyle(.secondary).help(summary)
                    Spacer(minLength: 0)
                    if terminal.workspace != nil || project != nil || !terminal.catalog.mappings.isEmpty {
                        Button("Manage...") { showing = true }.help("Manage this worktree and Jira mappings")
                    }
                    Button("Refresh Workspace", systemImage: "arrow.clockwise") {
                        Task {
                            await terminal.reloadWorkspaces()
                            await inspection.refresh(terminal.workspace, using: terminal.manager)
                        }
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Refresh branches and worktree status")
                }
            }
            .toggleStyle(.checkbox)
            if configuring, terminal.launchMode != .current, terminal.launchWorkspace == nil {
                creation
            }
        }
        .font(.callout).controlSize(.small)
        .padding(.horizontal, 16).padding(.vertical, 8)
        .task(id: terminal.workspace) { await inspection.refresh(terminal.workspace, using: terminal.manager) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && !showing {
                Task { await inspection.refresh(terminal.workspace, using: terminal.manager) }
            }
        }
        .onChange(of: project) { showing = false }
        .onChange(of: terminal.repository) { showing = false }
        .sheet(isPresented: $showing) {
            GitWorkspacePanel(terminal: terminal, task: terminal.task, project: project, inspection: inspection)
        }
    }

    @ViewBuilder private var creation: some View {
        row {
            HStack {
                Text("Name")
                TextField(
                    "Task name",
                    text: Binding(
                        get: { terminal.launchName ?? suggestedName }, set: { terminal.launchName = $0 })
                )
                .textFieldStyle(.roundedBorder).disableAutocorrection(true)
                if terminal.launchName != nil {
                    Button("Reset Name", systemImage: "arrow.uturn.backward") { terminal.launchName = nil }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("Use suggested name")
                }
            }
            if terminal.launchMode == .worktree, let checkout = terminal.checkout {
                Picker(
                    "Local base",
                    selection: Binding(
                        get: { terminal.launchBase ?? checkout.current }, set: { terminal.launchBase = $0 })
                ) {
                    Text("Select a branch").tag(LocalBranch?.none)
                    ForEach(checkout.branches, id: \.self) { branch in
                        Text(verbatim: "\(branch.name) · \(branch.tip.prefix(8))").tag(Optional(branch))
                    }
                }
                .frame(maxWidth: 260)
            }
        }
        if terminal.checkout != nil {
            switch Result(catching: { try terminal.plan(suggestedName: suggestedName) }) {
            case .success(.worktree(let tree, _)):
                Text(verbatim: "Create \(tree.branch) in \(tree.path)")
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Text("Uses committed files only. The main checkout stays on its current branch.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            case .success(.branch(_, let base, _, let branch)):
                Text(verbatim: "Switch from \(base.name) to \(branch) at \(base.tip.prefix(8))")
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Text("This switches the main checkout for all sessions and keeps local edits.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            case .failure(let error):
                Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
            default: EmptyView()
            }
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
    @ViewState private var component: UInt64?
    @ViewState private var confirmation: Confirmation?
    @ViewState private var busy = false
    @ViewState private var error: String?

    private var tree: ManagedWorktree? { terminal.workspace }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Git Workspace").font(.title2.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let tree { existing(tree) }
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
        let target = tree?.repository ?? terminal.repository
        return GroupBox("Jira mapping") {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Scope", selection: $component) {
                    Text(verbatim: "Project: \(project.project.name) (\(project.project.id))").tag(UInt64?.none)
                    ForEach(project.components) { item in
                        Text(verbatim: "Component: \(item.name) (\(item.id))").tag(Optional(item.id))
                    }
                }
                path("Saved", saved?.path ?? "None")
                if let target {
                    path("Map to", target.path)
                } else {
                    Text("Select a repository in the sidebar to save a mapping.").foregroundStyle(.secondary)
                }
                HStack {
                    if saved != nil {
                        Button("Forget Mapping") { save(key, nil) }
                    }
                    Spacer()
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
