import SwiftUI

// Select the property wrapper on SDKs whose Command Line Tools omit the @State macro plugin.
typealias ViewState<Value> = SwiftUI.State<Value>

struct WorkspaceView: View {
    private enum Inspector { case workflow, review }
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
    @Environment(\.scenePhase) private var scenePhase
    @ViewState private var confirmation: Confirmation?
    @ViewState private var showIssue = false
    @ViewState private var inspector: Inspector?
    @ViewState private var observe = false

    private var issue: JiraIssue? {
        jira.issue?.id == terminal.task ? jira.issue : nil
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
        NavigationSplitView {
            VStack(spacing: 0) {
                JiraSidebar(jira: jira)
                Divider()
                tasks.disabled(terminal.operation != nil)
            }
            .navigationTitle("Agent Workspace")
            .navigationSplitViewColumnWidth(min: 220, ideal: 280, max: 380)
            .toolbar {
                Button("Refresh Sessions", systemImage: "arrow.clockwise") { Task { await terminal.refresh() } }
                    .keyboardShortcut("r")
                    .disabled(terminal.refreshing || terminal.operation != nil)
            }
        } detail: {
            VStack(spacing: 0) {
                HStack(spacing: 14) {
                    if let selected = terminal.selected { sessionControls(selected) } else { launchControls }
                }
                .disabled(terminal.operation != nil)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                Divider()
                if let session = terminal.selected, session.program != .shell {
                    AgentActivityView(session: session, reading: terminal.reading(session))
                        .id(session.id)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                    Divider()
                } else if terminal.selected == nil && terminal.program != .shell {
                    HStack {
                        Toggle("Observe activity", isOn: $observe).toggleStyle(.checkbox).fixedSize()
                            .help(AgentActivityView.privacy)
                            .accessibilityHint(AgentActivityView.privacy)
                        Text(terminal.program.hookSetup).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .font(.callout).disabled(terminal.operation != nil)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    Divider()
                }
                if terminal.selected == nil
                    || (terminal.workspace != nil && terminal.selected?.worktreeID == terminal.workspace?.id)
                {
                    GitWorkspaceBar(terminal: terminal, project: issue?.project)
                        .id(terminal.task)
                        .disabled(terminal.operation != nil)
                    Divider()
                }
                if let issue, terminal.selected != nil {
                    HStack {
                        Text(verbatim: issue.key).bold().lineLimit(1)
                        Text(verbatim: issue.summary).lineLimit(1)
                        Spacer()
                        Button("Issue Details") { showIssue.toggle() }
                            .popover(isPresented: $showIssue) {
                                JiraIssueView(jira: jira).frame(width: 480, height: 420)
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
                    TerminalView(terminal: terminal, connectionID: terminal.connectionID)
                        .id(terminal.connectionID)
                        .overlay {
                            if issue != nil, terminal.selected == nil, terminal.operation == nil {
                                JiraIssueView(jira: jira)
                            } else if terminal.phase != .attached {
                                emptyTerminal
                            }
                        }
                }
                Divider()
                statusBar
            }
            .navigationTitle(terminal.task.title)
            .frame(minWidth: 630, minHeight: 420)
            .toolbar {
                Button {
                    inspector = inspector == .workflow ? nil : .workflow
                } label: {
                    Label("Workflow", systemImage: "sidebar.right").labelStyle(.titleAndIcon)
                }
                .help("Show or hide workflows for this task")
                Button {
                    inspector = inspector == .review ? nil : .review
                } label: {
                    Label("Review", systemImage: "doc.text.magnifyingglass").labelStyle(.titleAndIcon)
                }
                .help("Review local changes and evidence, and prepare pull request text")
            }
        }
        .inspector(isPresented: Binding(get: { inspector != nil }, set: { if !$0 { inspector = nil } })) {
            if inspector == .workflow {
                // Also constrain the content so AppKit doesn't measure wrapped warnings at zero width.
                let minimum: CGFloat = 330
                WorkflowInspector(controller: workflows, terminal: terminal, jira: jira, task: terminal.task)
                    .frame(minWidth: minimum)
                    .inspectorColumnWidth(min: minimum, ideal: 370, max: 490)
            } else if inspector == .review {
                ReviewInspector(controller: reviews, task: terminal.task, managed: terminal.workspace)
                    .frame(minWidth: 360)
                    .inspectorColumnWidth(min: 360, ideal: 400, max: 520)
            }
        }
        .task { await terminal.refresh() }
        .task(id: terminal.observedSessions) {
            guard !terminal.observedSessions.isEmpty else { return }
            while !Task.isCancelled {
                await terminal.refreshActivity()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        .task { await terminal.reloadWorkspaces() }
        .task { await jira.restore() }
        .task { await workflows.refreshTasks() }
        .task { await reviews.refreshTasks() }
        .onChange(of: terminal.program) { observe = false }
        .onChange(of: terminal.selectedID) { observe = false }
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
            let label = session.task.isJira ? "Jira session" : session.task.id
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

    private var tasks: some View {
        let grouped = Dictionary(grouping: terminal.sessions, by: \.task)
        let visible = Set(jira.visibleIssues.map(\.id))
        let other = terminal.sessions.filter { $0.task.isJira && !visible.contains($0.task) }
        let saved = terminal.catalog.worktrees.filter { $0.task.isJira && !visible.contains($0.task) }
        let runs = workflows.savedTasks.filter {
            $0.isJira && !visible.contains($0) && terminal.catalog.workspace(for: $0) == nil
        }
        let drafts = reviews.savedTasks.filter {
            $0.isJira && !visible.contains($0) && terminal.catalog.workspace(for: $0) == nil && !runs.contains($0)
        }
        return List(selection: selection) {
            if !other.isEmpty {
                Section("Other Jira sessions") {
                    ForEach(other) { session in
                        sessionRow(session).tag(Selection.session(session.id))
                    }
                }
            }
            Section("Local tasks") {
                ForEach(WorkspaceTask.local) { task in
                    taskRow(task, key: task.id, title: task.title, sessions: grouped[task] ?? [])
                }
            }
            if !saved.isEmpty {
                Section("Other Jira workspaces") {
                    ForEach(saved) { tree in
                        taskRow(
                            tree.task, key: "Jira workspace \(tree.task.id.suffix(8))",
                            title: URL(fileURLWithPath: tree.repository.path, isDirectory: true).lastPathComponent,
                            sessions: [])
                    }
                }
            }
            if !runs.isEmpty {
                Section("Other Jira workflows") {
                    ForEach(runs) { task in
                        taskRow(task, key: "Jira task \(task.id.suffix(8))", title: "Saved workflow", sessions: [])
                    }
                }
            }
            if !drafts.isEmpty {
                Section("Other Jira reviews") {
                    ForEach(drafts) { task in
                        taskRow(task, key: "Jira task \(task.id.suffix(8))", title: "Saved review", sessions: [])
                    }
                }
            }
            if !jira.visibleIssues.isEmpty {
                Section("Assigned to me") {
                    ForEach(jira.visibleIssues) { issue in
                        taskRow(
                            issue.id, key: issue.key, title: issue.summary, status: issue.status,
                            sessions: grouped[issue.id] ?? [])
                    }
                }
            }
        }
    }

    @ViewBuilder private func taskRow(
        _ task: WorkspaceTask, key: String, title: String, status: String? = nil, sessions: [WorkspaceSession]
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: key).monospacedDigit()
                if let tree = terminal.catalog.workspace(for: task) {
                    Image(systemName: "arrow.triangle.branch").help(tree.path)
                }
                if let status {
                    Spacer()
                    Text(verbatim: status)
                }
            }
            .lineLimit(1).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: title).lineLimit(2)
        }
        .padding(.vertical, 5)
        .tag(Selection.task(task))
        .help("Select this task to start a new session")
        ForEach(sessions) { session in
            sessionRow(session).tag(Selection.session(session.id))
        }
    }

    private func sessionRow(_ session: WorkspaceSession) -> some View {
        let here = session.id == terminal.selectedID && terminal.phase == .attached
        return HStack {
            Image(systemName: here ? "terminal.fill" : "terminal")
            VStack(alignment: .leading, spacing: 3) {
                Text(session.program.rawValue)
                Text("\(session.id.uuidString.prefix(6)) - \(connectionStatus(session))")
                    .font(.caption).foregroundStyle(.secondary)
                if session.program != .shell {
                    AgentActivityView(session: session, reading: terminal.reading(session), compact: true)
                }
            }
        }
        .padding(.leading, 12)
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

    @ViewBuilder private var launchControls: some View {
        let needsFolder = terminal.task.isJira && issue == nil && terminal.workspace == nil && !terminal.hasManualFolder
        Button(action: chooseFolder) {
            Label(
                terminal.directory.path(percentEncoded: false),
                systemImage: terminal.launchWorkspace == nil ? "folder" : "arrow.triangle.branch"
            )
            .lineLimit(1).truncationMode(.middle)
        }
        .buttonStyle(.borderless)
        .keyboardShortcut("o")
        .help("Choose working directory")
        Spacer(minLength: 0)
        Picker("Program", selection: $terminal.program) {
            ForEach(Program.allCases, id: \.self) { program in
                Text(program.rawValue).tag(program)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .fixedSize()
        Button("Start", systemImage: "play.fill") {
            let requested = observe
            observe = false
            Task { await terminal.start(observe: requested) }
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(!terminal.canStart || needsFolder)
    }

    @ViewBuilder private func sessionControls(_ session: WorkspaceSession) -> some View {
        Text(session.program.rawValue).font(.headline)
        Label(session.directory.path, systemImage: "folder")
            .lineLimit(1).truncationMode(.middle).help(session.directory.path)
        Spacer(minLength: 0)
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
            } else if let tree = terminal.launchWorkspace {
                Image(systemName: "arrow.triangle.branch").font(.system(size: 32, weight: .light))
                Text(verbatim: "Saved workspace: \(tree.branch)").font(.headline).textSelection(.enabled)
                Text("Start a new session here, or select an existing session in the sidebar.")
                    .foregroundStyle(.secondary)
            } else if terminal.task.isJira {
                Text("This issue is outside the current list.").font(.headline)
                if terminal.hasManualFolder {
                    Text("Start in the selected folder or resume an existing session.").foregroundStyle(.secondary)
                } else {
                    Text("Choose a folder, open Workflow or resume a session in the sidebar.").foregroundStyle(
                        .secondary)
                }
            } else {
                Image(systemName: "terminal").font(.system(size: 32, weight: .light))
                Text("New \(terminal.program.rawValue) session for \(terminal.task.id)").font(.headline)
                Text("Choose a folder and press Command-Return, or select a session in the sidebar.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            if let operation = terminal.operation {
                Text("\(operation.rawValue)...")
            } else if terminal.needsReload {
                Text("Display disconnected")
            } else if let selected = terminal.selected {
                Text(connectionStatus(selected))
                if terminal.phase == .attached {
                    ViewThatFits(in: .horizontal) {
                        Text("Option-drag to select. Closing detaches.")
                        Text("Closing detaches")
                    }
                }
            } else if terminal.refreshing {
                Text("Checking sessions...")
            } else {
                Text(terminal.size == nil ? "Loading terminal..." : "Ready")
            }
            Spacer()
            if let session = terminal.selected {
                Button("Open in Ghostty") { Task { await terminal.openInGhostty(session) } }
                    .buttonStyle(.borderless)
                    .disabled(terminal.operation != nil)
                Button("Copy Attach Command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(session.attachCommand, forType: .string)
                }
                .buttonStyle(.borderless)
                .help("Use in another terminal while the tmux session exists")
            }
            if let size = terminal.size, terminal.phase == .attached {
                Text("\(size.columns) x \(size.rows)").monospacedDigit()
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .frame(height: 30)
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

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = terminal.directory
        panel.prompt = "Choose"
        let task = terminal.task
        guard let window = NSApp.keyWindow else { return }
        panel.beginSheetModal(for: window) { result in
            if result == .OK, let url = panel.url, terminal.task == task { terminal.directory = url }
        }
    }
}
