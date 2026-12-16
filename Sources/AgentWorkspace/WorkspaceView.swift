import SwiftUI

// Select the property wrapper on SDKs whose Command Line Tools omit the @State macro plugin.
typealias ViewState<Value> = SwiftUI.State<Value>

struct WorkspaceView: View {
    private enum Selection: Hashable {
        case task(WorkspaceTask)
        case session(UUID)
    }
    private struct Confirmation {
        let session: WorkspaceSession
        let restart: Bool
        var verb: String { restart ? "Restart" : "Stop" }
    }

    @Bindable var terminal: TerminalController
    let jira: JiraController
    let workflows: WorkflowController
    let reviews: ReviewController
    @Binding var theme: WorkspaceTheme
    @Environment(\.scenePhase) private var scenePhase
    @ViewState private var confirmation: Confirmation?
    @ViewState private var showIssue = false
    @ViewState private var showWorkflow = false
    @ViewState private var workflowFiles: [Selection: WorkflowMarkdown] = [:]
    @ViewState private var reviewing = false
    @ViewState private var reviewArea = ReviewArea.changes
    @ViewState private var columns = NavigationSplitViewVisibility.automatic
    @ViewState private var reviewColumns = NavigationSplitViewVisibility.all
    @ViewState private var observe = false
    @ViewState private var github = GitHubIssues()
    @ViewState private var allJira = false
    @ViewState private var allGitHub = false

    private var issue: JiraIssue? {
        jira.issue?.id == terminal.task.source ? jira.issue : nil
    }

    private var githubIssues: [GitHubIssue] {
        github.repository == terminal.repository ? github.visible : []
    }

    private var githubIssue: GitHubIssue? {
        githubIssues.first { $0.id == terminal.task.source }
    }

    private var suggestedName: String {
        terminal.task.suggestedName(key: issue?.key ?? githubIssue?.key, title: issue?.summary ?? githubIssue?.title)
    }

    @ViewBuilder private var issueDetails: some View {
        if let githubIssue { GitHubIssueView(issue: githubIssue) } else if issue != nil { JiraIssueView(jira: jira) }
    }

    private var selection: Binding<Selection?> {
        Binding {
            terminal.selectedID.map(Selection.session) ?? .task(terminal.task)
        } set: { selection in
            switch selection {
            case .task(let task):
                terminal.select(task)
            case .session(let id):
                if let session = terminal.sessions.first(where: { $0.id == id }) { terminal.resume(session) }
            case nil:
                break
            }
        }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: reviewing ? $reviewColumns : $columns) {
            Group {
                if reviewing, reviews.context == terminal.reviewContext, !reviews.comparisons.isEmpty {
                    ReviewFileSidebar(controller: reviews, catalog: terminal.catalog, area: $reviewArea)
                        .navigationTitle("Review")
                } else {
                    sessionSidebar
                        .navigationTitle("Agent Workspace")
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 280, max: 380)
            .scrollContentBackground(theme.palette == nil ? .automatic : .hidden)
            .background { theme.palette?.base }
            .toolbar {
                if !reviewing {
                    Button("Refresh Sessions", systemImage: "arrow.clockwise") { Task { await terminal.refresh() } }
                        .keyboardShortcut("r")
                        .disabled(terminal.refreshing || terminal.operation != nil)
                }
            }
        } detail: {
            WorkspaceSplitView(selection: showWorkflow ? selection.wrappedValue : nil, terminal: terminalPane) {
                context in
                WorkflowInspector(
                    controller: workflows, terminal: terminal, task: terminal.task, sessionID: terminal.selectedID,
                    file: $workflowFiles[context]
                ) {
                    if let githubIssue { return IssueLink(github: githubIssue) }
                    return issue == nil ? nil : jira.issueLink
                }
                .id(context)
                .background { theme.palette?.base }
            }
            // Keep the WebKit display and PTY alive at their existing size behind Review.
            .opacity(reviewing ? 0 : 1)
            .allowsHitTesting(!reviewing)
            .accessibilityHidden(reviewing)
            .disabled(reviewing)
            .overlay {
                if reviewing {
                    ReviewView(controller: reviews, context: terminal.reviewContext, area: $reviewArea)
                }
            }
            .navigationTitle(issue?.key ?? githubIssue?.key ?? taskTitle)
            .toolbar {
                if reviewing {
                    Button("Back to Terminal", systemImage: "terminal") { reviewing = false }
                        .labelStyle(.titleAndIcon)
                } else {
                    Button("Workflow", systemImage: "sidebar.right") { showWorkflow.toggle() }
                        .labelStyle(.titleAndIcon).help("Browse prompts, mark a stage or read Markdown")
                    Button("Review", systemImage: "doc.text.magnifyingglass") { reviewing = true }
                        .labelStyle(.titleAndIcon).help("Review the current checkout against local main")
                }
                Menu {
                    ThemePicker(selection: $theme)
                } label: {
                    Label("Themes", systemImage: "paintpalette").labelStyle(.iconOnly)
                }
                .help("Theme: \(theme.title)")
                .accessibilityValue(theme.title)
            }
        }
        .environment(\.workspaceTheme, theme)
        .preferredColorScheme(theme.colorScheme)
        .tint(theme.palette?.accent)
        .task { await terminal.refresh() }
        .task(id: terminal.observedSessions) {
            guard !terminal.observedSessions.isEmpty else { return }
            while !Task.isCancelled {
                await terminal.refreshActivity()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        .task { await terminal.reloadWorkspaces() }
        .task(id: terminal.repository) {
            allGitHub = false
            await github.refresh(terminal.repository)
        }
        .task { await jira.restore() }
        .task { await workflows.refreshTasks() }
        .task { await reviews.refreshTasks() }
        .onChange(of: terminal.program) { observe = false }
        .onChange(of: terminal.selectedID) { observe = false }
        .onChange(of: terminal.sessions.map(\.id)) { previous, current in
            for id in previous where !current.contains(id) { workflowFiles[.session(id)] = nil }
            if let id = terminal.selectedID, !previous.contains(id),
                let file = workflowFiles.removeValue(forKey: .task(terminal.task))
            {
                workflowFiles[.session(id)] = file
            }
        }
        .onChange(of: terminal.task, initial: true) { _, task in
            observe = false
            showIssue = false
            jira.select(task)
            workflows.select(task)
            if let current = reviews.task, current != task { reviews.leave() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                if !terminal.refreshing { Task { await terminal.refresh() } }
                Task { await terminal.reloadWorkspaces() }
                Task { await workflows.refreshTasks() }
                Task { await reviews.refreshTasks() }
            }
        }
        .confirmationDialog(
            "\(confirmation?.verb ?? "End") this session?",
            isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
            titleVisibility: .visible, presenting: confirmation
        ) { action in
            let agentRestart = action.restart && action.session.program != .shell
            Button(agentRestart ? "Restart Without Hooks" : "\(action.verb) Session", role: .destructive) {
                Task {
                    if action.restart {
                        await terminal.restart(action.session)
                    } else {
                        await terminal.stop(action.session)
                    }
                }
            }
            if agentRestart {
                Button("Restart with Activity Hooks", role: .destructive) {
                    Task { await terminal.restart(action.session, observe: true) }
                }
            }
        } message: { action in
            let session = action.session
            let label = taskLabel(session.task)
            let target = "\(session.program.rawValue) \(session.id.uuidString.prefix(6)) (\(label))"
            let impact = "This ends \(target) for every client, including Ghostty."
            if action.restart {
                let setup =
                    session.program == .shell
                    ? "" : "\n\nWith hooks: \(session.program.hookSetup) \(AgentActivityView.privacy)"
                Text("\(impact) A fresh process starts in the original folder, not a resumed conversation.\(setup)")
            } else {
                Text("\(impact) Detach instead to leave it running.")
            }
        }
    }

    private var sessionSidebar: some View {
        VStack(spacing: 0) {
            RepositorySelector(terminal: terminal, project: issue?.project)
            Divider()
            ScrollViewReader { sidebar in
                tasks
                    .disabled(terminal.operation != nil)
                    .onChange(of: terminal.sessions.map(\.id)) { previous, current in
                        guard let id = terminal.selectedID ?? current.first, !previous.contains(id) else { return }
                        // Reveal the new session and as much of the section above it as fits.
                        sidebar.scrollTo(id, anchor: .bottom)
                    }
            }
        }
    }

    private func terminalPane(width: CGFloat) -> some View {
        let narrow = width < 450
        let compact = width < 560
        let header =
            narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 14))
        return VStack(spacing: 0) {
            header {
                if let selected = terminal.selected {
                    HStack {
                        Text(selected.program.rawValue).font(.headline).fixedSize()
                        Label(selected.directory.path, systemImage: "folder")
                            .lineLimit(1).truncationMode(.middle).help(selected.directory.path)
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: compact ? 8 : 14) { sessionControls(selected) }
                        .controlSize(compact ? .small : .regular).fixedSize()
                } else {
                    let request = terminal.launchRequest(suggestedName: suggestedName)
                    HStack {
                        launchFolder(request)
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 14) {
                        launchControls(request, compact: compact)
                    }
                    .fixedSize()
                }
            }
            .disabled(terminal.operation != nil)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background { theme.palette?.banner }
            Divider()
            if let session = terminal.selected, session.program != .shell {
                AgentActivityView(session: session, reading: terminal.reading(session))
                    .id(session.id)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                Divider()
            } else if terminal.selected == nil && terminal.program != .shell {
                header {
                    Toggle("Observe activity", isOn: $observe).toggleStyle(.checkbox).fixedSize()
                        .help(AgentActivityView.privacy)
                        .accessibilityHint(AgentActivityView.privacy)
                    Text(terminal.program.hookSetup).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.callout).disabled(terminal.operation != nil)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                Divider()
            }
            if (terminal.selected == nil
                && (terminal.repository != nil || terminal.workspace != nil
                    || terminal.catalogError != nil || issue?.project != nil || !terminal.catalog.mappings.isEmpty))
                || (terminal.workspace != nil && terminal.selected?.worktreeID == terminal.workspace?.id)
            {
                GitWorkspaceBar(
                    terminal: terminal, project: issue?.project, suggestedName: suggestedName, width: width
                )
                .id(terminal.task)
                .disabled(terminal.operation != nil)
                Divider()
            }
            if let key = issue?.key ?? githubIssue?.key, terminal.selected != nil {
                HStack {
                    Text(verbatim: key).bold().lineLimit(1)
                    Text(verbatim: issue?.summary ?? githubIssue?.title ?? "").lineLimit(1)
                    Spacer()
                    Button("Issue Details") { showIssue.toggle() }
                        .fixedSize()
                        .popover(isPresented: $showIssue) {
                            issueDetails.frame(width: 540, height: 460)
                        }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                Divider()
            }
            if let error = terminal.errorMessage { errorBar(error) }
            if terminal.needsReload {
                emptyTerminal
            } else {
                TerminalView(terminal: terminal, connectionID: terminal.connectionID, reviewing: reviewing)
                    .id(terminal.connectionID)
                    .overlay {
                        if issue != nil || githubIssue != nil, terminal.selected == nil, terminal.operation == nil {
                            issueDetails
                        } else if terminal.phase != .attached {
                            emptyTerminal
                        }
                    }
            }
            Divider()
            statusBar(narrow: narrow)
        }
        .background { theme.palette?.base }
    }

    private var taskTitle: String {
        if terminal.task == terminal.repositoryTask, let repository = terminal.repository { return repository.name }
        if terminal.repository == nil && terminal.task == .explore && !localTasks.contains(.explore) {
            return "Agent Workspace"
        }
        return terminal.task.title
    }

    private var localTasks: [WorkspaceTask] {
        // Keep legacy work accessible without preselecting a placeholder on first launch.
        guard terminal.repository == nil else { return WorkspaceTask.local }
        return WorkspaceTask.local.filter { task in
            terminal.sessions.contains { $0.task == task }
                || workflows.savedTasks.contains(task) || reviews.savedTasks.contains(task)
        }
    }

    private func taskLabel(_ task: WorkspaceTask) -> String {
        if task.isRepository { return "Repository" }
        if task.isJira, let issue = jira.visibleIssues.first(where: { $0.id == task.source }) { return issue.key }
        if task.isGitHub, let issue = githubIssues.first(where: { $0.id == task.source }) {
            return "GitHub \(issue.key)"
        }
        return task.shortLabel
    }

    private func issueRows<I: Identifiable>(_ issues: [I], showAll: Bool) -> [I] where I.ID == WorkspaceTask {
        if showAll || issues.count <= 3 { return issues }
        let pinned = issues.prefix(3)
        if let current = issues.dropFirst(3).first(where: { $0.id == terminal.task.source }) {
            return Array(pinned) + [current]
        }
        return Array(pinned)
    }

    private var tasks: some View {
        let matches = githubIssues
        let issues = issueRows(matches, showAll: allGitHub || !github.query.isEmpty)
        let assignments = issueRows(jira.visibleIssues, showAll: allJira || !jira.query.isEmpty)
        let local = localTasks
        let sources = assignments.map(\.id) + issues.map(\.id) + local
        var visible = Set(sources.map(terminal.contextualTask))
        if let task = terminal.repositoryTask { visible.insert(task) }
        let saved = terminal.catalog.worktrees.filter { tree in
            guard tree.repository == terminal.repository else { return false }
            return !visible.contains(terminal.contextualTask(tree.task))
        }
        let savedTasks = Set(saved.map { terminal.contextualTask($0.task) })
        let runs = workflows.savedTasks.filter {
            $0.repositoryID == terminal.repositoryTask?.id && !visible.contains($0) && !savedTasks.contains($0)
        }
        let drafts = reviews.savedTasks.filter {
            $0.repositoryID == terminal.repositoryTask?.id && !visible.contains($0) && !savedTasks.contains($0)
                && !runs.contains($0)
        }
        return List(selection: selection) {
            if !terminal.sessions.isEmpty {
                Section("Running sessions") {
                    ForEach(terminal.sessions) { session in
                        sessionRow(session).tag(Selection.session(session.id))
                    }
                }
            }
            Section(jira.connection == .connected ? "Jira · Assigned to me" : "Jira") {
                JiraSidebar(jira: jira).selectionDisabled()
                ForEach(assignments) { issue in
                    taskRow(
                        terminal.contextualTask(issue.id), key: issue.key, title: issue.summary, status: issue.status)
                }
                if jira.query.isEmpty && jira.visibleIssues.count > 3 {
                    Button(allJira ? "Show Fewer" : "Show All \(jira.visibleIssues.count) Assignments") {
                        allJira.toggle()
                    }
                    .buttonStyle(.borderless)
                }
            }
            if let repository = terminal.repository, github.repository == repository {
                Section("GitHub issues") {
                    GitHubIssueControls(github: github, repository: repository)
                    ForEach(issues) { issue in
                        taskRow(terminal.contextualTask(issue.id), key: issue.key, title: issue.title, status: "Open")
                    }
                    if github.query.isEmpty && matches.count > 3 {
                        Button(allGitHub ? "Show Fewer" : "Show \(matches.count) Issues") { allGitHub.toggle() }
                            .buttonStyle(.borderless)
                    }
                    if github.page?.more == true && issues.count == matches.count {
                        Button("Load More Issues") { Task { await github.refresh(repository, more: true) } }
                            .disabled(github.loading)
                    }
                }
            }
            if !local.isEmpty {
                Section("Local tasks") {
                    if let task = terminal.repositoryTask, let repository = terminal.repository,
                        terminal.sessions.contains(where: { $0.task == task })
                            || terminal.catalog.workspace(for: task, in: repository) != nil
                    {
                        taskRow(task, key: "Repository", title: repository.name)
                    }
                    ForEach(local) { source in
                        taskRow(terminal.contextualTask(source), key: source.id, title: source.title)
                    }
                }
            }
            if !saved.isEmpty {
                Section("Other worktrees") {
                    ForEach(saved) { tree in
                        taskRow(
                            terminal.contextualTask(tree.task), key: taskLabel(tree.task),
                            title: tree.url.lastPathComponent)
                    }
                }
            }
            if !runs.isEmpty || !drafts.isEmpty {
                Section("Saved tasks") {
                    ForEach(runs) { task in
                        taskRow(task, key: taskLabel(task), title: "Saved workflow")
                    }
                    ForEach(drafts) { task in
                        taskRow(task, key: taskLabel(task), title: "Saved review")
                    }
                }
            }
        }
    }

    private func taskRow(
        _ task: WorkspaceTask, key: String, title: String, status: String? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: key).monospacedDigit().fontWeight(.semibold).layoutPriority(1)
                if let repository = terminal.repository,
                    let tree = terminal.catalog.workspace(for: task, in: repository)
                {
                    Image(systemName: "arrow.triangle.branch").help(tree.path)
                }
                if let status {
                    Spacer()
                    IssueStatus(status: status, github: task.isGitHub)
                }
            }
            .lineLimit(1).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: title).lineLimit(2).help(title)
        }
        .padding(.vertical, 5)
        .tag(Selection.task(task))
        .help(terminal.repository == nil ? "Open this task" : "Select this task to start a new session")
    }

    private func sessionRow(_ session: WorkspaceSession) -> some View {
        let here = session.id == terminal.selectedID && terminal.phase == .attached
        return HStack {
            Image(systemName: here ? "terminal.fill" : "terminal")
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(session.program.rawValue)
                    if let step = session.workflowStep {
                        Spacer(minLength: 0)
                        Label(step.title, systemImage: "pin.fill")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                            .fixedSize()
                            .accessibilityLabel("Workflow: \(step.title)")
                    }
                }
                Text(verbatim: "\(taskLabel(session.task)) · \(session.directory.lastPathComponent)")
                    .font(.caption).lineLimit(1).truncationMode(.middle)
                Text("\(session.id.uuidString.prefix(6)) - \(connectionStatus(session))")
                    .font(.caption).foregroundStyle(.secondary)
                if session.program != .shell {
                    AgentActivityView(session: session, reading: terminal.reading(session), compact: true)
                }
            }
        }
        .padding(.vertical, 3)
        .help(session.directory.path)
    }

    private func connectionStatus(_ session: WorkspaceSession) -> String {
        if terminal.selectedID == session.id {
            if terminal.phase == .connecting { return "Connecting..." }
            if terminal.phase == .attached {
                return session.clients > 1 ? "Attached here + \(session.clients - 1)" : "Attached here"
            }
        }
        if session.clients == 0 { return "Detached" }
        return session.clients == 1 ? "1 other client" : "\(session.clients) other clients"
    }

    @ViewBuilder private func launchFolder(_ request: TerminalController.LaunchRequest?) -> some View {
        if let path = request?.plan.directory.path ?? terminal.directory?.path, terminal.repository != nil {
            Label(path, systemImage: terminal.launchMode == .worktree ? "arrow.triangle.branch" : "folder")
                .lineLimit(1).truncationMode(.middle).help(path)
        } else {
            Label("Choose a repository in the sidebar", systemImage: "folder")
                .lineLimit(1).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func launchControls(_ request: TerminalController.LaunchRequest?, compact: Bool) -> some View {
        let programPicker = Picker("Program", selection: $terminal.program) {
            ForEach(Program.allCases, id: \.self) { program in
                Text(program.rawValue).tag(program)
            }
        }
        .labelsHidden()
        if compact {
            programPicker.pickerStyle(.menu)
        } else {
            programPicker.pickerStyle(.segmented)
        }
        Button("Start", systemImage: "play.fill") {
            let requested = observe
            observe = false
            Task { await terminal.start(request, observe: requested) }
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(!terminal.canStart || request == nil)
    }

    @ViewBuilder private func sessionControls(_ session: WorkspaceSession) -> some View {
        if terminal.phase == .attached {
            Button("Detach", systemImage: "eject") { terminal.detach() }
        } else {
            Button("Resume", systemImage: "play.fill") { terminal.resume(session) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(terminal.needsReload || terminal.phase == .connecting)
        }
        Button("Restart", systemImage: "arrow.counterclockwise") {
            confirmation = Confirmation(session: session, restart: true)
        }
        .disabled(!terminal.canLaunch)
        Button("Stop", systemImage: "stop.fill", role: .destructive) {
            confirmation = Confirmation(session: session, restart: false)
        }
    }

    private var emptyTerminal: some View {
        VStack(spacing: 10) {
            if terminal.needsReload {
                Text("Terminal display unavailable")
                Button("Reload Terminal") { terminal.reload() }
            } else if terminal.operation != nil || terminal.phase == .connecting {
                ProgressView().controlSize(.small)
                Text("\(terminal.operation?.rawValue ?? "Connecting")...")
            } else if let selected = terminal.selected {
                Text("\(selected.program.rawValue) - \(connectionStatus(selected))").font(.headline)
                Text("Resume to reconnect to this session.").foregroundStyle(.secondary)
            } else if terminal.repository == nil {
                ContentUnavailableView(
                    "Choose a repository", systemImage: "folder",
                    description: Text("Press Command-O to open a main checkout, or resume a session in the sidebar."))
            } else if let tree = terminal.launchWorkspace {
                Image(systemName: "arrow.triangle.branch").font(.system(size: 32, weight: .light))
                Text(verbatim: "Saved workspace: \(tree.branch)").font(.headline).textSelection(.enabled)
                Text("Start a new session here, or select an existing session in the sidebar.")
                    .foregroundStyle(.secondary)
            } else if terminal.task.isIssue {
                Text("This issue is outside the current list.").font(.headline)
                Text("Start in the selected repository, open Workflow or resume an existing session.")
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "terminal").font(.system(size: 32, weight: .light))
                Text("New \(terminal.program.rawValue) session for \(taskTitle)").font(.headline)
                Text("Press Command-Return to start, or select an issue in the sidebar.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { WorkspaceCanvas() }
    }

    private func statusBar(narrow: Bool) -> some View {
        HStack(spacing: 12) {
            if let operation = terminal.operation {
                Text("\(operation.rawValue)...")
            } else if terminal.needsReload {
                Text("Display disconnected")
            } else if let selected = terminal.selected {
                Text(connectionStatus(selected))
                if terminal.phase == .attached && !narrow {
                    ViewThatFits(in: .horizontal) {
                        Text("Option-drag to select. Closing detaches.")
                        Text("Closing detaches")
                        Color.clear.frame(width: 0, height: 0)
                    }
                }
            } else if terminal.refreshing {
                Text("Checking sessions...")
            } else {
                Text(terminal.size == nil ? "Loading terminal..." : "Ready")
            }
            Spacer()
            if let session = terminal.selected {
                if narrow {
                    Menu("Session Actions", systemImage: "ellipsis.circle") { sessionActions(session) }
                        .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
                        .help("Open in Ghostty or copy the attach command")
                } else {
                    sessionActions(session).buttonStyle(.borderless).fixedSize()
                }
            }
            if let size = terminal.size, terminal.phase == .attached {
                Text("\(size.columns) x \(size.rows)").monospacedDigit()
            }
        }
        .font(.caption)
        .lineLimit(1)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .frame(height: 30)
    }

    @ViewBuilder private func sessionActions(_ session: WorkspaceSession) -> some View {
        Button("Open in Ghostty") { Task { await terminal.openInGhostty(session) } }
            .disabled(terminal.operation != nil)
        Button("Copy Attach Command") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(session.attachCommand, forType: .string)
        }
        .help("Use in another terminal while the tmux session exists")
    }

    private func errorBar(_ message: String) -> some View {
        HStack {
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.primary)
            Spacer()
            Button("Dismiss", systemImage: "xmark") { terminal.errorMessage = nil }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
        }
        .padding(12)
        .background(.orange.opacity(0.12))
    }
}
