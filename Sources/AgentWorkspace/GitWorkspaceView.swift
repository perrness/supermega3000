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

struct SessionWorktreeButton: View {
    let terminal: TerminalController
    let project: JiraProject?
    @ViewState private var showing = false
    @ViewState private var inspection = WorktreeInspection()

    var body: some View {
        Button("Manage Worktree…", systemImage: "slider.horizontal.3") { showing = true }
            .labelStyle(.iconOnly)
            .help("Manage worktree and Jira mappings")
            .sheet(isPresented: $showing) {
                GitWorkspacePanel(terminal: terminal, task: terminal.task, project: project, inspection: inspection)
                    .task(id: terminal.workspace) {
                        await inspection.refresh(terminal.workspace, using: terminal.manager)
                    }
            }
    }
}

struct GitWorkspaceBar: View {
    @Bindable var terminal: TerminalController
    let project: JiraProject?
    let suggestedName: String
    let width: CGFloat
    @FocusState private var naming: Bool
    @ViewState private var showing = false
    @ViewState private var showingPreview = false
    @ViewState private var inspection = WorktreeInspection()
    @Environment(\.scenePhase) private var scenePhase

    private var configuring: Bool { terminal.repository != nil }
    private var compact: Bool { width < 430 }
    private var shared: Bool {
        guard configuring, terminal.launchWorkspace == nil, let repository = terminal.repository else { return false }
        return terminal.sessions.contains { $0.directory.path == repository.path }
    }
    private var summary: String {
        if let error = terminal.catalogError { return error }
        if let tree = terminal.launchWorkspace {
            if let error = inspection.error { return error }
            guard let state = inspection.state, state.workspace == tree else { return "Checking \(tree.branch)..." }
            let detail = state.problem ?? "\(state.changeSummary)  ·  \(state.integrationSummary)"
            return "\(state.actualBranch ?? "Detached HEAD")  ·  \(detail)"
        }
        if configuring {
            if let error = terminal.checkoutError { return error }
            guard let checkout = terminal.checkout else { return "Reading branches..." }
            return [checkout.headLabel, terminal.gitNotice].compactMap { $0 }.joined(separator: "  ·  ")
        }
        if let project { return terminal.catalog.suggestion(for: project).description }
        return "Select a repository in the sidebar to use Git."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: compact ? 5 : 8) {
                if configuring { modes }
                branchStatus
                if configuring, let checkout = terminal.checkout, checkout.originID != nil, checkout.main != nil {
                    latestMain(checkout)
                }
                ViewThatFits(in: .horizontal) {
                    buttons
                    buttons.labelStyle(.titleOnly)
                    buttons.labelStyle(.iconOnly)
                    Menu("Git actions", systemImage: "ellipsis.circle") {
                        actions
                        refresh
                    }
                    .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
                    .help("Git actions and workspace settings")
                }
                .layoutPriority(1)
            }
            if configuring, terminal.launchMode != .current, terminal.launchWorkspace == nil,
                let checkout = terminal.checkout
            {
                branchOptions(checkout)
            }
        }
        .font(.callout).controlSize(.small)
        .padding(.horizontal, compact ? 8 : 16).padding(.vertical, 6)
        .task(id: terminal.workspace) { await inspection.refresh(terminal.workspace, using: terminal.manager) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && !showing {
                Task { await inspection.refresh(terminal.workspace, using: terminal.manager) }
            }
        }
        .onChange(of: project) { showing = false }
        .onChange(of: terminal.repository) { showing = false }
        .onChange(of: terminal.launchMode) { _, mode in
            showingPreview = false
            naming = mode == .branch || (mode == .worktree && terminal.launchWorkspace == nil)
        }
        .sheet(isPresented: $showing) {
            GitWorkspacePanel(terminal: terminal, task: terminal.task, project: project, inspection: inspection)
        }
    }

    private var modes: some View {
        ViewThatFits(in: .horizontal) {
            modePicker().pickerStyle(.segmented)
            modePicker(short: true).pickerStyle(.segmented)
            modePicker().pickerStyle(.menu)
        }
        .layoutPriority(2)
        .help("Use the current branch, switch branches, create a branch or use a worktree")
    }

    private func modePicker(short: Bool = false) -> some View {
        Picker("Start in", selection: $terminal.launchMode) {
            Text("Current").tag(TerminalController.LaunchMode.current)
            Text(short ? "Switch" : "Switch branch").tag(TerminalController.LaunchMode.switchBranch)
            Text(short ? "New" : "New branch").tag(TerminalController.LaunchMode.branch)
            Text(short ? "Worktree" : "Use worktree").tag(TerminalController.LaunchMode.worktree)
        }
        .labelsHidden().fixedSize()
    }

    private var branchStatus: some View {
        let text = summary
        let isShared = shared
        let detail = isShared ? "\(text)\nSwitches and updates affect all sessions in this checkout." : text
        return HStack(spacing: 5) {
            if isShared {
                Image(systemName: "person.2.fill")
                if !compact { Text("Shared").fixedSize() }
            } else if !compact {
                Image(systemName: "arrow.triangle.branch")
            }
            Text(verbatim: text).lineLimit(1).truncationMode(.middle)
                .frame(minWidth: compact ? 40 : 70, maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(.secondary)
        .accessibilityElement().accessibilityLabel(detail).help(detail)
    }

    private func latestMain(_ checkout: RepositorySnapshot) -> some View {
        let creating = terminal.launchMode == .branch || (terminal.launchMode == .worktree && terminal.workspace == nil)
        let title = creating ? "Use latest main" : "New from latest main"
        return Button {
            terminal.useLatestMain()
            naming = true
        } label: {
            HStack(spacing: 4) {
                Image(systemName: creating ? "arrow.down.to.line" : "plus")
                if width >= 390 { Text(width < 470 ? "Latest main" : title) }
            }
        }
        .fixedSize()
        .accessibilityLabel(title)
        .workspaceShortcut(ContextShortcut.latestMain)
        .help("Fetch origin/main when opening the terminal and create a new branch without moving local main (⌘⇧N)")
        .disabled(creating && terminal.selectedBase == checkout.main && terminal.latestFromOrigin)
    }

    private var buttons: some View {
        HStack(spacing: 6) {
            actions
            refresh.labelStyle(.iconOnly).buttonStyle(.borderless)
        }
        .fixedSize()
    }

    private var refresh: some View {
        Button("Refresh Workspace", systemImage: "arrow.clockwise") {
            Task {
                await terminal.reloadWorkspaces()
                await inspection.refresh(terminal.workspace, using: terminal.manager)
            }
        }
        .help("Refresh local branches and worktree status")
    }

    @ViewBuilder private var actions: some View {
        if configuring, let checkout = terminal.checkout { checkoutActions(checkout) }
        if terminal.workspace != nil || project != nil || !terminal.catalog.mappings.isEmpty {
            Button("Manage...", systemImage: "slider.horizontal.3") { showing = true }
                .help("Manage this worktree and Jira mappings")
        }
    }

    @ViewBuilder private func checkoutActions(_ checkout: RepositorySnapshot) -> some View {
        if terminal.launchMode == .current, let main = checkout.main, main != checkout.current {
            Button("Use main", systemImage: "arrow.turn.up.left") {
                terminal.launchMode = .switchBranch
                terminal.launchBase = main
            }
            .help("Select main for the next session")
        }
        if checkout.originID != nil {
            Button("Fetch origin", systemImage: "arrow.down.circle") {
                Task {
                    await terminal.fetchOrigin(checkout)
                    await inspection.refresh(terminal.workspace, using: terminal.manager)
                }
            }
            .help("Fetch branches from origin now without changing the checkout")
            if terminal.launchMode == .current, let current = checkout.current,
                let update = try? checkout.change(to: current, latest: true)
            {
                Button("Get latest", systemImage: "arrow.down.to.line") {
                    Task { await terminal.switchNow(update) }
                }
                .help("Fetch origin/\(current.name) and fast-forward \(current.name) now for all sessions")
            }
        }
    }

    @ViewBuilder private func branchOptions(_ checkout: RepositorySnapshot) -> some View {
        let switching = terminal.launchMode == .switchBranch
        let plan = Result(catching: { try terminal.plan(suggestedName: suggestedName) })
        HStack(spacing: compact ? 5 : 8) {
            if !switching {
                if width >= 520 { Text("Name") }
                TextField(
                    "Task name",
                    text: Binding(
                        get: { terminal.launchName ?? suggestedName }, set: { terminal.launchName = $0 })
                )
                .textFieldStyle(.roundedBorder).disableAutocorrection(true).focused($naming)
                if terminal.launchName != nil {
                    Button("Reset Name", systemImage: "arrow.uturn.backward") { terminal.launchName = nil }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("Use suggested name")
                }
            }
            if width >= 380 { Text(switching ? "Switch to" : "From").fixedSize() }
            BranchPicker(checkout: checkout, switching: switching, selected: terminal.selectedBase) { branch in
                terminal.launchBase = branch
            }
            if checkout.originID != nil, let base = terminal.selectedBase, base.remote == nil {
                Toggle(width < 580 ? "Latest" : "Latest from origin", isOn: $terminal.latestFromOrigin)
                    .toggleStyle(.checkbox).fixedSize()
                    .accessibilityLabel("Latest from origin")
                    .help(
                        switching
                            ? "Fetch origin/\(base.name) and fast-forward only"
                            : "Fetch origin/\(base.name) when opening the terminal without moving the local branch")
            }
            if switching, case .success(.branch(let change)) = plan {
                Button("Switch now") { Task { await terminal.switchNow(change) } }
                    .fixedSize().help("Apply this switch without starting a session")
            }
            if switching { Spacer(minLength: 0) }
            switch plan {
            case .success(.worktree(let tree, let base)):
                let action = preview("create \(tree.branch)", from: base, fetch: tree.fetchOrigin != nil)
                details(
                    "→ \(tree.branch)",
                    "\(action) in \(tree.path).\n\nCommitted files only. The main checkout stays unchanged.")
            case .success(.branch(let change)):
                branchDetails(change)
            case .failure(let error):
                if terminal.selectedBase != nil {
                    details(error.localizedDescription, error.localizedDescription, warning: true)
                }
            default: EmptyView()
            }
        }
    }

    private func branchDetails(_ change: BranchChange) -> some View {
        let action: String
        if change.newName != nil {
            action = preview(
                "create and switch to \(change.branch)", from: change.base, fetch: change.fetchOrigin != nil)
        } else if change.base.remote != nil {
            action = "Open Terminal will fetch and track \(change.base.label) as \(change.branch)"
        } else if change.fetchOrigin != nil {
            action = "Open Terminal will switch to \(change.branch) and get the latest from origin (fast-forward only)"
        } else {
            action = "Open Terminal will switch to \(change.branch) at \(change.base.tip.prefix(8))"
        }
        let impact =
            change.base == change.current && change.fetchOrigin == nil
            ? "All sessions in this checkout switch branches. Local edits stay here."
            : "Requires a clean checkout. All sessions in it switch branches."
        return details("→ \(change.branch)", "\(action).\n\n\(impact)", warning: shared)
    }

    private func details(_ title: String, _ message: String, warning: Bool = false) -> some View {
        HStack(spacing: 5) {
            if width >= 520 {
                Text(verbatim: title).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary).textSelection(.enabled)
            }
            Button("Launch details", systemImage: warning ? "exclamationmark.triangle" : "info.circle") {
                showingPreview.toggle()
            }
            .buttonStyle(.borderless).labelStyle(.iconOnly).accessibilityHint(message)
            .popover(isPresented: $showingPreview) {
                Text(verbatim: message).font(.callout).textSelection(.enabled).padding(16).frame(width: 360)
            }
        }
        .help(message)
    }

    private func preview(_ action: String, from base: LocalBranch, fetch: Bool) -> String {
        fetch
            ? "Open Terminal will fetch origin/\(base.name), then \(action)"
            : "Open Terminal will \(action) from \(base.name) at \(base.tip.prefix(8))"
    }
}

private struct BranchPicker: View {
    let checkout: RepositorySnapshot
    let switching: Bool
    let selected: LocalBranch?
    let select: (LocalBranch) -> Void
    @ViewState private var showing = false
    @ViewState private var query = ""
    @FocusState private var searching: Bool

    private var matches: [LocalBranch] {
        var pinned = [LocalBranch]()
        if let main = checkout.main { pinned.append(main) }
        if let current = checkout.current, !pinned.contains(current) { pinned.append(current) }
        let branches = pinned + checkout.choices.filter { !pinned.contains($0) }
        return query.isEmpty ? branches : branches.filter { $0.label.localizedStandardContains(query) }
    }

    var body: some View {
        Button {
            query = ""
            showing = true
        } label: {
            HStack {
                Text(verbatim: selected?.label ?? "Choose branch").lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down").font(.caption)
            }
            .frame(maxWidth: 200)
        }
        .accessibilityLabel(switching ? "Switch to" : "Base branch")
        .accessibilityValue(selected?.label ?? "Choose branch")
        .help(selected?.label ?? "Choose a branch")
        .popover(isPresented: $showing) {
            let branches = matches
            VStack(alignment: .leading, spacing: 8) {
                TextField("Search branches", text: $query)
                    .textFieldStyle(.roundedBorder).disableAutocorrection(true)
                    .focused($searching).onAppear { searching = true }
                    .onSubmit {
                        if let branch = branches.first(where: { !unavailable($0) }) { choose(branch) }
                    }
                if branches.isEmpty { Text("No matching branches").foregroundStyle(.secondary) }
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(branches, id: \.self) { branch in
                            Button {
                                choose(branch)
                            } label: {
                                HStack {
                                    Image(systemName: "checkmark").opacity(branch == selected ? 1 : 0)
                                    Text(verbatim: branch.label).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    if branch == checkout.current {
                                        Text("Current")
                                    } else if unavailable(branch) {
                                        Text("In another worktree")
                                    } else {
                                        Text(verbatim: String(branch.tip.prefix(8))).monospaced()
                                    }
                                }
                                .padding(5).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).disabled(unavailable(branch)).help(branch.label)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
            .padding(12).frame(width: 360)
        }
    }

    private func unavailable(_ branch: LocalBranch) -> Bool {
        switching && (branch == checkout.current || checkout.otherCheckout(of: branch) != nil)
    }

    private func choose(_ branch: LocalBranch) {
        select(branch)
        showing = false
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
                    \(tree.branch) at \(state.tip.prefix(12)) is reachable from \(tree.base.label).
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
        path("Base", "\(tree.base.label)  (created from \(tree.base.tip.prefix(12)))")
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
