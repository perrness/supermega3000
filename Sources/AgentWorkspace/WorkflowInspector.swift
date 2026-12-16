import SwiftUI
import UniformTypeIdentifiers

struct WorkflowInspector: View {
    let controller: WorkflowController
    let terminal: TerminalController
    let task: WorkspaceTask
    let sessionID: UUID?
    @Binding var file: WorkflowMarkdown?
    let availableLink: () -> IssueLink?
    @ViewState private var expanded: WorkflowStep?
    @ViewState private var prompts: [WorkflowStep: String] = [:]
    @ViewState private var issueLinks: [WorkflowStep: IssueLink] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if file?.expanded == true {
                    Button("Back to Prompts", systemImage: "chevron.left") { file?.expanded = false }
                        .buttonStyle(.borderless)
                } else {
                    Text("Workflow").font(.headline)
                }
                Spacer()
                Button("Open Markdown...", systemImage: "doc.text") { chooseFile() }
                if !controller.recentMarkdown.isEmpty {
                    Menu("Recent") {
                        ForEach(controller.recentMarkdown, id: \.path) { url in
                            let folder = (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
                            Button {
                                openFile(url)
                            } label: {
                                Text(verbatim: "\(url.lastPathComponent)  (\(folder))")
                            }
                            .help(url.path)
                        }
                        Divider()
                        Button("Clear Recent Markdown") { controller.clearRecentMarkdown() }
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                    .help("Open recent Markdown from any repository")
                }
            }
            .controlSize(.small).padding(12)
            .background { WorkspaceBanner() }
            Divider()
            if let file {
                fileBar(file)
                Divider()
            }
            if let document = file, document.expanded {
                WorkflowMarkdownReader(file: document) { opened in
                    // Redisplaying a session's document shouldn't reorder or repopulate a cleared list.
                    guard file?.id == document.id, !document.hasOpened else { return }
                    if opened { file?.hasOpened = true }
                    controller.updateRecentMarkdown(document.url, opened: opened)
                }
                .id(document.id)
            } else {
                stages
            }
        }
        .task {
            expanded = terminal.workflowStep ?? .investigate
            let examples = await controller.examples()
            if !Task.isCancelled { prompts.merge(examples) { edit, _ in edit } }
        }
        .onChange(of: availableLink()) { issueLinks.removeAll() }
    }

    private func chooseFile() {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.resolvesAliases = false
        panel.directoryURL = file?.url.deletingLastPathComponent() ?? terminal.selected?.directory ?? terminal.directory
        panel.message = "Choose a local UTF-8 Markdown file (up to \(WorkflowText.resultLimit / 1024) KiB)."
        panel.beginSheetModal(for: window) { result in
            if result == .OK, let url = panel.url { openFile(url) }
        }
    }

    private func openFile(_ url: URL) {
        guard terminal.task == task, terminal.selectedID == sessionID else { return }
        file = WorkflowMarkdown(url: url)
    }

    private func fileBar(_ document: WorkflowMarkdown) -> some View {
        HStack {
            let name = Text(verbatim: document.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
            if document.expanded {
                name.fontWeight(.medium)
            } else {
                Button {
                    file?.expanded = true
                } label: {
                    Label {
                        name
                    } icon: {
                        Image(systemName: "doc.text")
                    }
                }
                .buttonStyle(.link)
            }
            Spacer(minLength: 0)
            if document.expanded {
                Button("Reload Markdown", systemImage: "arrow.clockwise") {
                    file = WorkflowMarkdown(url: document.url)
                }
                .labelStyle(.iconOnly).help("Reload from disk")
            }
            Button("Close Markdown", systemImage: "xmark.circle.fill") { file = nil }
                .labelStyle(.iconOnly).help("Close without changing the file")
        }
        .buttonStyle(.borderless).help(document.url.path).padding(12)
    }

    @ViewBuilder private var stages: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(WorkflowStep.allCases, id: \.self) { step in
                        row(step).id(step)
                        Divider()
                    }
                }
            }
            .onChange(of: expanded, initial: true) {
                if let expanded { reader.scrollTo(expanded) }
            }
        }
        Divider()
        Text("Prompt edits are temporary. Paste into your agent, not a shell.")
            .font(.caption).foregroundStyle(.secondary).padding(14)
    }

    private func row(_ step: WorkflowStep) -> some View {
        let open = expanded == step
        let marked = terminal.workflowStep == step
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button {
                    expanded = open ? nil : step
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: open ? "chevron.down" : "chevron.right")
                            .font(.caption.bold()).foregroundStyle(.secondary).frame(width: 12)
                        Text(step.title).fontWeight(.medium)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                if marked {
                    Label(sessionID == nil ? "Next session" : "Current", systemImage: "pin.fill")
                        .font(.callout.weight(.medium)).foregroundStyle(.tint)
                    Button("Clear Mark", systemImage: "xmark.circle.fill") { mark(nil) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("Clear workflow mark")
                        .disabled(terminal.operation != nil)
                } else if open {
                    Button(sessionID == nil ? "Mark for Next Session" : "Mark Current", systemImage: "pin") {
                        mark(step)
                    }
                    .controlSize(.small).disabled(terminal.operation != nil)
                }
            }
            .frame(minHeight: 22)
            if open {
                WorkflowPromptEditor(
                    controller: controller, task: task, step: step, availableLink: availableLink,
                    prompt: Binding(get: { prompts[step] ?? "" }, set: { prompts[step] = $0 }),
                    selectedLink: $issueLinks[step])
            }
        }
        .padding(12)
    }

    private func mark(_ step: WorkflowStep?) {
        Task { await terminal.markWorkflowStep(step, task: task, sessionID: sessionID) }
    }
}

private struct WorkflowMarkdownReader: View {
    let file: WorkflowMarkdown
    let onRead: (Bool) -> Void
    @ViewState private var blocks: [IssueBlock]?
    @ViewState private var problem: String?

    var body: some View {
        ScrollView {
            Group {
                if let blocks {
                    IssueBody(blocks: blocks, placeholder: "No visible Markdown content.")
                } else if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                } else {
                    ProgressView("Opening Markdown...").controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }
        .background { WorkspaceCanvas() }
        .task {
            do {
                let parsed = try await file.read()
                guard !Task.isCancelled else { return }
                blocks = parsed
                onRead(true)
            } catch {
                guard !Task.isCancelled else { return }
                problem = error.localizedDescription
                onRead(false)
            }
        }
    }
}

private struct WorkflowPromptEditor: View {
    let controller: WorkflowController
    let task: WorkspaceTask
    let step: WorkflowStep
    let availableLink: () -> IssueLink?
    @Binding var prompt: String
    @Binding var selectedLink: IssueLink?
    @ViewState private var copied = false
    @ViewState private var problem: String?

    var body: some View {
        let visibleLink = availableLink()
        WorkflowTextView(label: "\(step.title) prompt", text: prompt, edit: edit)
            .frame(height: 160)
        if let selectedLink, selectedLink == visibleLink {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: selectedLink.promptLine)
                    .font(.callout.monospaced()).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Remove Issue Link", systemImage: "xmark.circle.fill") { self.selectedLink = nil }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Remove issue link")
            }
        }
        HStack {
            Button(copied ? "Copied" : "Copy Prompt", systemImage: copied ? "checkmark" : "doc.on.doc") {
                copy()
            }
            .buttonStyle(.borderedProminent)
            .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Spacer()
            if task.isIssue {
                if selectedLink == nil {
                    Button("Add Link to Issue", systemImage: "link") { selectedLink = availableLink() }
                        .disabled(visibleLink == nil)
                        .help(visibleLink?.url.absoluteString ?? "No link available for this issue.")
                }
            } else if !task.isRepository {
                Button("Add Task Title") { _ = edit(prompt + "\n\nTask: \(task.title)") }
                    .disabled(prompt.contains("Task: \(task.title)"))
            }
        }
        .controlSize(.small)
        .onChange(of: selectedLink) {
            copied = false
            problem = nil
        }
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = false
        }
        if let problem {
            Text(verbatim: problem).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
        }
    }

    private func edit(_ text: String) -> Bool {
        do {
            try WorkflowText.check(text, limit: WorkflowText.promptLimit, field: "Prompt", allowEmpty: true)
            prompt = text
            copied = false
            problem = nil
            return true
        } catch {
            problem = error.localizedDescription
            return false
        }
    }

    private func copy() {
        do {
            try controller.copyPrompt(prompt, for: task, selectedLink: selectedLink, availableLink: availableLink())
            copied = true
            problem = nil
        } catch {
            copied = false
            problem = error.localizedDescription
        }
    }
}
