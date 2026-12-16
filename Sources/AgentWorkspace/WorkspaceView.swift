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
    @Environment(\.colorScheme) private var appearance
    @Environment(\.animateWorkspace) private var animate
    private var palette: WorkspaceTheme.Palette { theme.palette(for: appearance) }
    @ViewState private var confirmation: Confirmation?
    @ViewState private var showIssue = false
    @ViewState private var narrowToolbar = false
    @ViewState private var showWorkflow = false
    @ViewState private var workflowFiles: [Selection: WorkflowMarkdown] = [:]
    @ViewState private var reviewing = false
    @ViewState private var showReviewSession = true
    @ViewState private var columns = NavigationSplitViewVisibility.automatic
    @ViewState private var reviewColumns = NavigationSplitViewVisibility.all
    @ViewState private var observe = false
    @ViewState private var github = GitHubIssues()
    @ViewState private var allJira = false
    @ViewState private var allGitHub = false
    @ViewState var hiddenTasks = HiddenTasks()
    @ViewState private var restoredTask: WorkspaceTask?
    @ViewState private var deletion: WorkflowStore.Deletion?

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
                if reviewing, terminal.reviewContext.checkout != nil {
                    ReviewFileSidebar(controller: reviews, catalog: terminal.catalog)
                        .navigationTitle("Review")
                } else {
                    sessionSidebar
                        .navigationTitle("Agent Workspace")
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: reviewing ? 250 : 280, max: 380)
            .scrollContentBackground(.hidden)
            .background { WorkspaceCanvas(surface: .sidebar) }
            .toolbar {
                if !reviewing {
                    Button("Refresh Sessions", systemImage: "arrow.clockwise") { Task { await terminal.refresh() } }
                        .keyboardShortcut("r")
                        .disabled(terminal.refreshing || terminal.operation != nil)
                }
            }
        } detail: {
            WorkspaceSplitView(selection: showWorkflow ? selection.wrappedValue : nil, hideInspector: reviewing) { _ in
                ReviewSplitView(
                    reviewing: reviewing, showSession: showReviewSession && terminal.selected != nil,
                    terminal: terminalPane
                ) {
                    ReviewView(
                        controller: reviews, context: terminal.reviewContext,
                        chat: showReviewSession ? terminal.reviewChat : nil)
                }
            } inspector: { context in
                WorkflowInspector(
                    controller: workflows, terminal: terminal, task: terminal.task, sessionID: terminal.selectedID,
                    file: $workflowFiles[context]
                ) {
                    if let githubIssue { return IssueLink(github: githubIssue) }
                    return issue == nil ? nil : jira.issueLink
                }
                .id(context)
                .background { WorkspaceCanvas(surface: .sidebar) }
            }
            .navigationTitle(navigationTitle)
            .onGeometryChange(for: Bool.self) { space in
                space.size.width < 770
            } action: { narrow in
                narrowToolbar = narrow
            }
            .toolbar {
                ToolbarItemGroup {
                    if !reviewing, let session = terminal.selected { sessionControls(session) }
                    Spacer()
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    workspaceControls
                }
            }
        }
        .background { palette.base.ignoresSafeArea() }
        .toolbarBackground(palette.banner, for: .windowToolbar)
        .toolbarBackground(.visible, for: .windowToolbar)
        .overlay { WorkspaceEffects().ignoresSafeArea() }
        .environment(\.workspaceTheme, theme)
        .preferredColorScheme(theme.colorScheme)
        .tint(palette.accent)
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
        .onChange(of: terminal.program) { observe = false }
        .onChange(of: terminal.selectedID) {
            observe = false
            showIssue = false
        }
        .onChange(of: terminal.sessions.map(\.id)) { previous, current in
            for id in previous where !current.contains(id) { workflowFiles[.session(id)] = nil }
            for session in terminal.sessions
            where !previous.contains(session.id) && terminal.pane(showing: session) != nil
            {
                if let file = workflowFiles.removeValue(forKey: .task(session.task)) {
                    workflowFiles[.session(session.id)] = file
                }
            }
        }
        .onChange(of: terminal.task, initial: true) { _, task in
            observe = false
            showIssue = false
            jira.select(task)
            workflows.select(task)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                if !terminal.refreshing { Task { await terminal.refresh() } }
                Task { await terminal.reloadWorkspaces() }
                Task { await workflows.refreshTasks() }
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
            let target = "\(session.nameAndProgram) \(session.id.uuidString.prefix(6)) (\(label))"
            let impact = "This ends \(target) for every client, including Ghostty."
            if action.restart {
                let setup =
                    session.program == .shell
                    ? "" : "\n\nWith hooks: \(session.program.hookSetup) \(AgentActivityView.privacy)"
                Text("\(impact) A fresh process starts in the original folder, not a resumed conversation.\(setup)")
            } else {
                Text("\(impact) Choose Cancel to leave it running.")
            }
        }
    }

    private var sidebarTasks: SidebarTasks {
        SidebarTasks(
            terminal: terminal, jira: jira, github: github, savedTasks: workflows.savedTasks,
            hiddenTasks: hiddenTasks, allJira: allJira, allGitHub: allGitHub)
    }

    private var sessionSidebar: some View {
        let queue = sidebarTasks
        return VStack(spacing: 0) {
            RepositorySelector(terminal: terminal, project: issue?.project)
            Divider()
            ScrollViewReader { sidebar in
                tasks(queue)
                    .disabled(terminal.operation != nil)
                    .onChange(of: restoredTask) {
                        if let restoredTask { sidebar.scrollTo(restoredTask) }
                        restoredTask = nil
                    }
                    .onChange(of: terminal.sessions.map(\.id)) { previous, current in
                        guard let id = terminal.selectedID ?? current.first, !previous.contains(id) else { return }
                        // Reveal the new session and as much of the section above it as fits.
                        sidebar.scrollTo(id, anchor: .bottom)
                    }
            }
            if !queue.hidden.isEmpty {
                Divider()
                HiddenTasksButton(rows: queue.hidden, restore: restore)
                    .disabled(terminal.operation != nil)
            }
        }
        .confirmationDialog(
            "Delete saved task for \(deletion.map { taskLabel($0.task) } ?? "")?",
            isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
            titleVisibility: .visible, presenting: deletion
        ) { target in
            Button("Move to Trash", role: .destructive) {
                Task {
                    do {
                        try await workflows.delete(target)
                        if terminal.selectedID == nil, terminal.task == target.task,
                            queue.saved.contains(where: { $0.task == target.task })
                        {
                            terminal.newSession()
                        }
                    } catch {
                        terminal.errorMessage = error.localizedDescription
                    }
                }
            }
        } message: { target in
            let runs = target.runCount == 1 ? "1 saved run" : "\(target.runCount) saved runs"
            Text(
                "This moves the local workflow folder (\(target.workflow), \(runs)) to the Trash, including drafts and results. Jira and GitHub issues, worktrees and sessions stay unchanged."
            )
        }
    }

    private func terminalPane(width: CGFloat, hidden: Bool) -> some View {
        VStack(spacing: 0) {
            if reviewing, let session = terminal.selected {
                reviewSessionHeader(session)
                Divider()
            } else if !reviewing, terminal.selected == nil {
                launchHeader(width: width)
            }
            if let error = terminal.errorMessage { errorBar(error) }
            TerminalGrid(terminal: terminal, reviewing: reviewing, hidden: hidden) {
                if issue != nil || githubIssue != nil, terminal.operation == nil {
                    issueDetails
                } else {
                    emptyTerminal
                }
            }
            if !reviewing {
                Divider()
                statusBar(width: width)
            }
        }
        .background { palette.base }
    }

    @ViewBuilder private func launchHeader(width: CGFloat) -> some View {
        let narrow = width < 450
        let header =
            narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 14))
        let request = terminal.launchRequest(suggestedName: suggestedName)
        header {
            HStack {
                ThemeEmblem(size: narrow ? 20 : 34)
                launchFolder(request)
                Spacer(minLength: 0)
            }
            HStack(spacing: 14) {
                launchControls(request, compact: width < 560)
            }
            .fixedSize()
        }
        .disabled(terminal.operation != nil)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background { WorkspaceBanner() }
        Divider()
        if terminal.program != .shell {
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
        if terminal.repository != nil || terminal.workspace != nil || terminal.catalogError != nil
            || issue?.project != nil || !terminal.catalog.mappings.isEmpty
        {
            GitWorkspaceBar(terminal: terminal, project: issue?.project, suggestedName: suggestedName, width: width)
                .id(terminal.task)
                .disabled(terminal.operation != nil)
            Divider()
        }
    }

    private func reviewSessionHeader(_ session: WorkspaceSession) -> some View {
        HStack(spacing: 8) {
            Image(systemName: session.program == .shell ? "terminal" : "bubble.left.and.bubble.right")
                .foregroundStyle(.tint)
            Text(verbatim: session.nameAndProgram).font(.headline)
                .lineLimit(1).truncationMode(.middle)
                .help(session.directory.path)
            Spacer(minLength: 0)
            if terminal.phase == .attached {
                let reading = terminal.reading(session)
                if reading.indicator != .quiet {
                    AgentActivityView(session: session, reading: reading)
                } else {
                    Circle().fill(.green).frame(width: 7, height: 7)
                    Text("Live").font(.caption).foregroundStyle(.secondary)
                }
            } else if showsResume {
                Button("Resume") { terminal.resume(session) }
                    .controlSize(.small).disabled(terminal.operation != nil)
            }
        }
        .padding(.horizontal, 12).frame(height: 44)
        .background { WorkspaceBanner() }
        .background(.bar)
    }

    private var navigationTitle: String {
        if !reviewing, let session = terminal.selected { return session.directory.lastPathComponent }
        return issue?.key ?? githubIssue?.key ?? taskTitle
    }

    private var taskTitle: String {
        if terminal.task == terminal.repositoryTask, let repository = terminal.repository { return repository.name }
        if terminal.repository == nil, terminal.task == .explore, terminal.selectedID == nil,
            !sidebarTasks.local.contains(where: { $0.id == .explore })
        {
            return "Agent Workspace"
        }
        return terminal.task.title
    }

    private func taskLabel(_ task: WorkspaceTask) -> String {
        task.sidebarLabel(jira: jira.visibleIssues, github: githubIssues)
    }

    private func hide(_ task: WorkspaceTask) {
        hiddenTasks.hide(task)
        if terminal.selectedID == nil, terminal.task == task { terminal.newSession() }
    }

    private func restore(_ task: WorkspaceTask) {
        hiddenTasks.restore(task)
        let source = task.source
        if let assignment = jira.assignedIssues.first(where: { $0.id == source }) {
            if let status = jira.status, status != assignment.status { jira.status = nil }
            if !jira.visibleIssues.contains(where: { $0.id == assignment.id }) { jira.query = "" }
            if !sidebarTasks.assignments.rows.contains(where: { $0.id == source }) { allJira = true }
        } else if github.repository == terminal.repository,
            github.page?.issues.contains(where: { $0.id == source }) == true
        {
            if !githubIssues.contains(where: { $0.id == source }) { github.query = "" }
            if !sidebarTasks.issues.rows.contains(where: { $0.id == source }) { allGitHub = true }
        }
        restoredTask = source
    }

    private func sectionHeading(_ title: String, symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).foregroundStyle(palette.accent).accessibilityHidden(true)
            Text(verbatim: title).foregroundStyle(Color.primary.opacity(0.78))
        }
        .font(.caption.weight(.semibold))
    }

    private func tasks(_ queue: SidebarTasks) -> some View {
        List(selection: selection) {
            if !terminal.sessions.isEmpty { runningSessions }
            Section(header: sectionHeading(
                jira.connection == .connected ? "Jira · Assigned to me" : "Jira", symbol: "tray.full")) {
                JiraSidebar(jira: jira, queueEmpty: queue.assignments.count == 0).selectionDisabled()
                ForEach(queue.assignments.rows, content: taskRow)
                if jira.query.isEmpty && queue.assignments.count > 3 {
                    Button(allJira ? "Show Fewer" : "Show All \(queue.assignments.count) Assignments") {
                        allJira.toggle()
                    }
                    .buttonStyle(.borderless)
                }
            }
            if let repository = terminal.repository, github.repository == repository {
                Section(header: sectionHeading("GitHub issues", symbol: "circle.dotted")) {
                    GitHubIssueControls(github: github, repository: repository, queueEmpty: queue.issues.count == 0)
                    ForEach(queue.issues.rows, content: taskRow)
                    if github.query.isEmpty && queue.issues.count > 3 {
                        Button(allGitHub ? "Show Fewer" : "Show \(queue.issues.count) Issues") { allGitHub.toggle() }
                            .buttonStyle(.borderless)
                    }
                    if github.page?.more == true && queue.issues.rows.count == queue.issues.count {
                        Button("Load More Issues") { Task { await github.refresh(repository, more: true) } }
                            .disabled(github.loading)
                    }
                }
            }
            if !queue.local.isEmpty {
                Section(header: sectionHeading("Local tasks", symbol: "checklist")) {
                    ForEach(queue.local, content: taskRow)
                }
            }
            if !queue.worktrees.isEmpty {
                Section(header: sectionHeading("Other worktrees", symbol: "arrow.triangle.branch")) {
                    ForEach(queue.worktrees, content: taskRow)
                }
            }
            if !queue.saved.isEmpty {
                Section(header: sectionHeading("Saved tasks", symbol: "bookmark")) {
                    ForEach(queue.saved, content: taskRow)
                }
            }
        }
    }

    private func taskRow(_ row: SidebarTasks.Row) -> some View {
        let task = row.task
        let delete: () -> Void = {
            Task {
                do {
                    deletion = try await workflows.prepareDeletion(of: task)
                } catch {
                    terminal.errorMessage = error.localizedDescription
                }
            }
        }
        let tree = terminal.repository.flatMap { terminal.catalog.workspace(for: task, in: $0) }
        return SidebarTaskRow(
            row: row, worktree: tree, hide: { hide(task) },
            deleteSavedTask: workflows.savedTasks.contains(task) ? delete : nil
        )
        .tag(Selection.task(task))
        .help(terminal.repository == nil ? "Open this task" : "Select this task to start a new session")
    }

    private var runningSessions: some View {
        let attention = terminal.sessions.filter { terminal.reading($0).indicator == .attention }.count
        // Searching the task lists should not hide a known issue key on a running session.
        let loadedIssues = github.repository == terminal.repository ? github.page?.issues ?? [] : []
        return Section {
            ForEach(terminal.sessions) { session in
                let tree = terminal.catalog.workspace(for: session)
                RunningSessionRow(
                    session: session, reading: terminal.reading(session),
                    folder: tree?.repository.name ?? session.directory.lastPathComponent,
                    issueKey: session.task.issueKey(jira: jira.assignedIssues, github: loadedIssues),
                    branch: terminal.sessionBranches[session.id],
                    connection: connectionStatus(session),
                    attachedHere: terminal.pane(showing: session)?.phase == .attached
                ) { name in
                    Task { await terminal.rename(session, to: name) }
                } actions: {
                    if terminal.selectedID == session.id {
                        Divider()
                        if terminal.phase == .attached {
                            Button("Detach", systemImage: "eject") {
                                if terminal.selectedID == session.id { terminal.detach() }
                            }
                        }
                        Button("Restart…", systemImage: "arrow.counterclockwise") {
                            confirmation = Confirmation(session: session, restart: true)
                        }
                        .disabled(!terminal.canLaunch)
                    }
                }
                .listRowInsets(EdgeInsets(top: 2, leading: 1, bottom: 2, trailing: 1))
                .tag(Selection.session(session.id))
            }
        } header: {
            HStack(spacing: 5) {
                sectionHeading("Running sessions", symbol: "terminal")
                Text("\(terminal.sessions.count)").monospacedDigit()
                    .foregroundStyle(palette.accent)
                    .padding(.horizontal, 5).background(palette.accent.opacity(0.12), in: Capsule())
                if attention > 0 {
                    Spacer(minLength: 0)
                    Label("\(attention)", systemImage: "exclamationmark.bubble.fill")
                        .labelStyle(.titleAndIcon).foregroundStyle(palette.attention)
                        .padding(.trailing, 16)
                        .accessibilityLabel("Sessions needing attention")
                        .accessibilityValue("\(attention)")
                        .help("Check the highlighted sessions for questions, permissions or problems")
                }
            }
        }
    }

    private func connectionStatus(_ session: WorkspaceSession) -> String {
        if let index = terminal.panes.firstIndex(where: { $0.sessionID == session.id }) {
            let pane = terminal.panes[index]
            if pane.phase == .connecting { return "Connecting..." }
            if pane.phase == .attached {
                let location = terminal.isSplit ? "Pane \(index + 1)" : "Attached here"
                return session.clients > 1 ? "\(location) + \(session.clients - 1)" : location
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

    private struct ToolbarLabel: LabelStyle {
        let compact: Bool

        func makeBody(configuration: Configuration) -> some View {
            if compact {
                configuration.icon
            } else {
                Label(configuration).labelStyle(.titleAndIcon)
            }
        }
    }

    private var showsResume: Bool {
        terminal.selectedID != nil && terminal.phase == .idle && !terminal.needsReload
    }

    private var toolbarLabel: ToolbarLabel {
        // Leave room for the pane count or Resume before macOS moves actions into overflow.
        ToolbarLabel(compact: narrowToolbar && (terminal.isSplit || showsResume))
    }

    @ViewBuilder private var workspaceControls: some View {
        if reviewing {
            if let session = terminal.selected {
                let panel = session.program == .shell ? "Terminal" : "Chat"
                Button(showReviewSession ? "Hide \(panel)" : "Show \(panel)", systemImage: "sidebar.right") {
                    showReviewSession.toggle()
                }
                .labelStyle(.titleAndIcon)
            }
            Button("Back to Terminal", systemImage: "terminal") { reviewing = false }
                .labelStyle(.titleAndIcon)
        } else {
            Button(
                terminal.isSplit ? "Single" : "Split",
                systemImage: terminal.isSplit ? "rectangle" : "rectangle.split.2x1"
            ) {
                terminal.toggleSplit()
            }
            .keyboardShortcut("d")
            .labelStyle(.titleAndIcon)
            .help(terminal.isSplit ? "Show only the selected terminal (⌘D)" : "Show up to four sessions (⌘D)")
            .disabled(terminal.operation != nil)
            if terminal.isSplit {
                let count = Binding(get: { terminal.panes.count }, set: { terminal.setPaneCount($0) })
                Picker("Panes", selection: count) {
                    ForEach(2...4, id: \.self) { count in
                        Text("\(count)").tag(count).accessibilityLabel("\(count) panes")
                    }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .help("Number of terminal panes")
                .disabled(terminal.operation != nil)
            }
            Button("Workflow", systemImage: "sidebar.right") { showWorkflow.toggle() }
                .labelStyle(toolbarLabel).help("Browse prompts, mark a stage or read Markdown")
            Button("Review", systemImage: "doc.text.magnifyingglass") {
                showReviewSession = true
                reviewing = true
            }
            .labelStyle(toolbarLabel).help("Review uncommitted work in the current checkout")
        }
        Menu {
            ThemePicker(selection: $theme)
        } label: {
            Label("Themes", systemImage: "paintpalette").labelStyle(.iconOnly)
        }
        .help("Theme: \(theme.title)")
        .accessibilityValue(theme.title)
    }

    @ViewBuilder private func sessionControls(_ session: WorkspaceSession) -> some View {
        if let title = issue?.summary ?? githubIssue?.title {
            Button("Issue Details", systemImage: "doc.text") { showIssue.toggle() }
                .labelStyle(toolbarLabel)
                .help("Issue Details\n\(title)")
                .popover(isPresented: $showIssue) {
                    issueDetails.frame(width: 540, height: 460)
                }
        }
        if terminal.workspace != nil {
            SessionWorktreeButton(terminal: terminal, project: issue?.project)
                .id(session.id)
                .disabled(terminal.operation != nil)
        }
        if showsResume {
            Button("Resume", systemImage: "play.fill") { terminal.resume(session) }
                .labelStyle(.titleAndIcon)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(terminal.operation != nil)
        }
        Button("Stop", systemImage: "stop.fill", role: .destructive) {
            confirmation = Confirmation(session: session, restart: false)
        }
        .labelStyle(.iconOnly)
        .help("Stop \(session.nameAndProgram) for all clients")
        .disabled(terminal.operation != nil)
    }

    private var emptyTerminal: some View {
        GeometryReader { pane in
            let height = pane.size.width * 0.30
            let space = pane.size.height - height
            let scene = space >= 135 ? theme.landscape : nil
            VStack(spacing: 0) {
                launchMessage
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, scene == nil ? 0 : min(height * 0.45, max(0, space - 190)))
                if let scene {
                    scene.resizable().scaledToFit()
                        .frame(height: height)
                        .contentTransition(.opacity)
                        .animation(animate ? .easeInOut(duration: 0.32) : nil, value: theme)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        }
        .background { WorkspaceCanvas(surface: .launch) }
    }

    @ViewBuilder private var launchMessage: some View {
        if let operation = terminal.operation {
            ProgressView("\(operation.rawValue)…").controlSize(.small)
        } else if terminal.repository == nil {
            LaunchMessage(symbol: "folder.badge.plus", title: "Choose a repository",
                detail: "Press ⌘O to open a main checkout or resume a session in the sidebar.")
        } else if let tree = terminal.launchWorkspace {
            LaunchMessage(symbol: "arrow.triangle.branch", title: "Saved workspace: \(tree.branch)",
                detail: "Start a new session here or select an existing session in the sidebar.")
                .textSelection(.enabled)
        } else if terminal.task.isIssue {
            LaunchMessage(symbol: "tray", title: "This issue is outside the current list.",
                detail: "Start in the selected repository, open Workflow or resume an existing session.")
        } else {
            LaunchMessage(symbol: "terminal", title: "New \(terminal.program.rawValue) session for \(taskTitle)",
                detail: "Press ⌘Return to start or select an issue in the sidebar.")
        }
    }

    private func statusBar(width: CGFloat) -> some View {
        let narrow = width < 560
        return HStack(spacing: narrow ? 8 : 12) {
            if let operation = terminal.operation {
                Text("\(operation.rawValue)...")
            } else if terminal.needsReload {
                Text("Display disconnected")
            } else if let selected = terminal.selected {
                HStack(spacing: 6) {
                    ThemeEmblem(size: 23)
                    if terminal.phase == .attached {
                        Circle().fill(palette.accent).frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                    }
                    Text(connectionStatus(selected)).fontWeight(.medium)
                }
                .layoutPriority(1)
                if terminal.phase == .attached && width >= 340 {
                    let reading = terminal.reading(selected)
                    ViewThatFits(in: .horizontal) {
                        if reading.indicator != .quiet {
                            AgentActivityView(session: selected, reading: reading)
                        }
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
                Text("\(size.columns) x \(size.rows)").monospacedDigit().fixedSize()
            }
        }
        .font(.caption)
        .lineLimit(1)
        .foregroundStyle(Color.primary.opacity(0.82))
        .padding(.horizontal, 14)
        .frame(height: 30)
        .background {
            if terminal.selected != nil {
                WorkspaceBanner().opacity(0.65)
            } else {
                palette.spectrum.opacity(0.055)
            }
        }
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
