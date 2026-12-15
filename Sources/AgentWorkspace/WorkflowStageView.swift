import SwiftUI
import UniformTypeIdentifiers

struct WorkflowStageView: View {
    private enum Section: String, CaseIterable {
        case prompt = "Prompt"
        case results = "Results"
        case history = "History"
    }

    let controller: WorkflowController
    let run: WorkflowRun
    let visit: UUID
    let terminal: TerminalController
    let jira: JiraController
    let github: GitHubIssues
    @ViewState private var section = Section.prompt
    @ViewState private var selectedLink: IssueLink?
    @ViewState private var comparison: WorkflowAttempt?
    @ViewState private var reopening: WorkflowAttempt?
    @ViewState private var replacing: String?

    private var stage: WorkflowStage { run.stage }
    private var attempt: WorkflowAttempt { run.current }
    private var editing: Bool { attempt.editing }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Stage \(run.accepted.count + 1) of \(run.definition.stages.count)")
                            Spacer()
                            Text(
                                run.unavailable == nil ? (run.finished ? "Complete" : attempt.decision) : "Check files"
                            )
                            .fontWeight(.medium)
                        }
                        .font(.caption)
                        Text(verbatim: attempt.label).font(.headline)
                        Text(verbatim: stage.goal).fixedSize(horizontal: false, vertical: true)
                        StageRequirements(stage: stage, chatInputs: run.chatInputs, chatOnly: controller.chatOnly)
                        if run.canContinueInChat {
                            Picker("Result", selection: resultMode) {
                                Text("Save Markdown").tag(false)
                                Text("Chat only").tag(true)
                            }
                            .pickerStyle(.radioGroup).horizontalRadioGroupLayout().controlSize(.small)
                        }
                        Picker("Stage", selection: $section) {
                            ForEach(Section.allCases, id: \.self) { item in Text(item.rawValue).tag(item) }
                        }
                        .labelsHidden().pickerStyle(.segmented)
                        switch section {
                        case .prompt: prompt
                        case .results:
                            if controller.chatOnly {
                                Text("Read the result in your chat. Choose Save Markdown above to keep a copy here.")
                            } else {
                                results
                            }
                        case .history: history
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                }
                .onChange(of: selectedLink) {
                    if selectedLink != nil { reader.scrollTo("promptTarget") }
                }
            }
            Divider()
            decisions
        }
        .onAppear { if !editing { section = .results } }
        .task(id: controller.chatOnly) {
            guard editing, !controller.chatOnly else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                await controller.refreshOutputFiles(visit: visit)
            }
        }
        .onChange(of: availableLink) {
            if selectedLink != nil { controller.notice = nil }
            selectedLink = nil
        }
        .sheet(item: $comparison) { earlier in
            WorkflowComparison(
                earlier: earlier, current: (run.accepted + [attempt]).first { $0.stageID == earlier.stageID })
        }
        .confirmationDialog(
            "Replace the draft with the working file?",
            isPresented: Binding(get: { replacing != nil }, set: { if !$0 { replacing = nil } }),
            titleVisibility: .visible, presenting: replacing
        ) { name in
            Button("Use \(name).md", role: .destructive) {
                Task { await controller.refreshOutputFiles(visit: visit, replacing: name) }
            }
        } message: { name in
            Text("This replaces your edits to \(name).md in Results. Submitted versions stay in History.")
        }
        .confirmationDialog(
            "Reopen this stage?", isPresented: Binding(get: { reopening != nil }, set: { if !$0 { reopening = nil } }),
            titleVisibility: .visible, presenting: reopening
        ) { earlier in
            Button("Reopen \(earlier.stageID)") { act(.reopen(earlier.id)) }
        } message: { earlier in
            let effect =
                earlier.unavailable == nil && earlier.state != .chatOnly
                ? "Start from the saved results." : "Start with empty results."
            Text("\(effect) This and all later attempts move to History. Their approvals won't count.")
        }
    }

    private var resultMode: Binding<Bool> {
        Binding(
            get: { controller.chatOnly },
            set: { controller.setChatOnly($0, visit: visit) })
    }

    @ViewBuilder private var prompt: some View {
        HStack {
            if editing {
                Button("Copy Prompt", systemImage: "doc.on.doc") {
                    Task { await controller.copyPrompt(visit: visit) { promptLink } }
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    (!controller.chatOnly && controller.outputFiles?.problems.isEmpty != true) || run.unavailable != nil
                        || attempt.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
                .help("Copy the edited prompt from \(stage.prompt) with the instructions previewed below")
                Spacer()
                if terminal.task.isIssue {
                    if promptLink == nil {
                        Button("Add Link to Issue", systemImage: "link") {
                            selectedLink = availableLink
                            controller.notice = nil
                        }
                        .disabled(availableLink == nil)
                        .help(availableLink?.url.absoluteString ?? "No link available for this issue.")
                    }
                } else if !terminal.task.isRepository {
                    Button("Add Task Title") {
                        let task = terminal.task
                        controller.edit(.prompt, text: attempt.prompt + "\n\nTask: \(task.title)", visit: visit)
                    }
                }
            } else {
                Text(verbatim: stage.prompt).font(.callout)
            }
        }
        .controlSize(.small)
        if editing {
            if let notice = controller.notice { Text(verbatim: notice).font(.callout) }
            if !controller.chatOnly {
                if let problem = controller.outputProblem {
                    Text(verbatim: problem).font(.callout).foregroundStyle(.orange)
                } else if let files = controller.outputFiles, !files.problems.isEmpty {
                    Button("Check file problems in Results") { section = .results }
                }
            }
            ForEach(stage.inputs, id: \.self) { inputChoice($0) }
            if stage.inputs.isEmpty {
                Text("Add your task and constraints. Prompt edits are saved locally.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        VStack(alignment: .leading, spacing: 0) {
            WorkflowTextView(label: "Stage prompt", text: attempt.prompt, edit: editing ? edit(.prompt) : nil)
                .frame(height: 210)
            if editing, let instructions = controller.outputInstructions {
                let kind = controller.chatOnly ? "Chat" : "File"
                DisclosureGroup("\(kind) instructions included on copy") {
                    Text(verbatim: instructions)
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true).padding(.top, 4)
                }
                .font(.callout).padding(8).background(.quaternary)
            }
            if editing, let promptLink {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: promptLink.promptLine)
                            .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Included only in the copied prompt.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button("Remove Issue Link", systemImage: "xmark.circle.fill") {
                        selectedLink = nil
                        controller.notice = nil
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Remove issue link")
                }
                .padding(8).background(.quaternary)
            }
        }
        if editing {
            if !controller.chatOnly {
                Text("The prompt asks the CLI to save each file. Results load automatically.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(verbatim: target).font(.callout).id("promptTarget")
            Text("Paste and submit manually in your CLI, not at a shell prompt. Nothing is sent automatically.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text("Saved draft only. Revise or retry to edit.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func inputChoice(_ name: String) -> some View {
        if let choice = WorkflowPrompt.inputChoice(name, in: run) {
            let selection = Binding(
                get: { choice.included },
                set: { include in
                    guard let latest = controller.run, let update = WorkflowPrompt.inputChoice(name, in: latest),
                        update.included != include
                    else { return }
                    controller.edit(.prompt, text: update.alternate, visit: visit)
                })
            Toggle("Include \(name).md in prompt", isOn: selection).controlSize(.small)
            Text(
                choice.included
                    ? "Turn off to use the same chat without repeating the file."
                    : "Turn on for a fresh chat. The saved file stays in History."
            )
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var target: String {
        guard let selected = terminal.selected else {
            return "No session selected. Select a session in the sidebar or choose a repository and Start."
        }
        let name = "\(selected.program.rawValue) \(selected.id.uuidString.prefix(6))"
        if let tree = selected.worktreeID, terminal.workspace?.id != tree {
            return "\(name): original workspace unavailable. Check the folder before using this session."
        }
        return terminal.phase == .attached ? "Attached: \(name)" : "\(name) is not attached. Resume explicitly."
    }

    private var availableLink: IssueLink? {
        let task = terminal.task
        guard controller.task == task else { return nil }
        if task.isGitHub, github.repository == terminal.repository,
            let issue = github.visible.first(where: { $0.id == task.source })
        {
            return IssueLink(github: issue)
        }
        guard task.isJira, jira.issue?.id == task.source else { return nil }
        return jira.issueLink
    }

    private var promptLink: IssueLink? {
        guard let selectedLink, selectedLink == availableLink else { return nil }
        return selectedLink
    }

    private func edit(_ field: WorkflowRun.Edit) -> (String) -> Bool {
        { controller.edit(field, text: $0, visit: visit) }
    }

    @ViewBuilder private var results: some View {
        HStack {
            Button("Check Results", systemImage: "doc.text.magnifyingglass") {
                Task { await controller.checkResults(visit: visit) }
            }
            .help("Load working files and recheck submitted results, accepted inputs and approvals.")
            Button("Show Folder", systemImage: "folder") {
                Task { await controller.showOutputFolder(visit: visit) }
            }
            .help(controller.outputFiles?.path ?? "Show this attempt's working files in Finder")
        }
        .controlSize(.small)
        if let check = controller.resultCheck, check.task == terminal.task,
            check.revision == controller.document?.revision,
            check.run == run.id, check.stage == stage.id, check.attempt == attempt.id
        {
            report(check)
        }
        if editing {
            if let problem = controller.outputProblem {
                Text(verbatim: problem).foregroundStyle(.orange)
            }
            Text("Working files load automatically until you edit a draft. You can also paste or import Markdown.")
                .font(.callout).foregroundStyle(.secondary)
        }
        ForEach(stage.outputs, id: \.self) { name in
            let value = attempt.result(name)
            HStack {
                Text(verbatim: "\(name).md").bold()
                Spacer()
                if editing {
                    Button(value?.isEmpty == false ? "Append .md..." : "Import .md...") { chooseFile(name) }
                        .controlSize(.small)
                }
            }
            if editing {
                if let problem = controller.outputFiles?.problems[name] {
                    Text(verbatim: problem).font(.callout).foregroundStyle(.orange)
                } else if let text = controller.outputFiles?.contents[name] {
                    if value?.utf8.elementsEqual(text.utf8) == true {
                        Label("Matches working file", systemImage: "checkmark.circle")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        HStack {
                            Text("Working file differs. Submit uses the draft below.").font(.caption)
                            Button("Use File…") { replacing = name }.controlSize(.small)
                        }
                    }
                } else if value == nil && controller.outputProblem == nil {
                    Text("Waiting for \(name).md").font(.caption).foregroundStyle(.secondary)
                }
            }
            if editing || value != nil {
                WorkflowTextView(label: "\(name).md", text: value ?? "", edit: editing ? edit(.output(name)) : nil)
                    .frame(height: 190)
            } else {
                Text("Missing or changed version. Check Show Saved Runs.").foregroundStyle(.secondary)
            }
        }
        if attempt.state == .review, attempt.approval == nil, run.unavailable == nil {
            Text("Revision feedback").font(.headline)
            WorkflowTextView(label: "Revision feedback", text: attempt.feedback, edit: edit(.feedback)).frame(
                height: 76)
            Button("Request Changes") { act(.requestChanges) }.disabled(!attempt.hasFeedback)
            Text("Keeps this version and drafts a new prompt with the rejected results and feedback.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func report(_ check: WorkflowCheck) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                let task = check.task.shortLabel
                Text("File check at \(check.date.formatted(date: .omitted, time: .standard))").bold()
                Text("\(task) · Run \(check.run.uuidString.prefix(8)) · \(attempt.label)")
                    .help("\(check.task.id)\n\(check.run)\n\(check.attempt)\nRevision: \(check.revision)")
                ForEach(Array((run.accepted + [attempt]).enumerated()), id: \.element.id) { index, producer in
                    let step = run.definition.stages[index]
                    Divider()
                    Text(verbatim: producer.id == attempt.id ? "Required results" : producer.label)
                        .fontWeight(.medium)
                    ForEach(step.outputs, id: \.self) { name in
                        if let status = check.files[name] {
                            let digest = producer.artifacts[name]?.digest
                            let suffix = digest.map { " (\($0.prefix(8)))" } ?? ""
                            let input = stage.inputs.contains(name) ? "Input: " : ""
                            let label = status == .chatOnly ? name : "\(name).md"
                            Text(verbatim: "\(input)\(label): \(status.rawValue)\(suffix)")
                                .help(digest.map { "Expected SHA-256: \($0)" } ?? "No saved file to verify")
                        }
                    }
                    if step.approval {
                        if let approval = producer.approval {
                            Text("Approval fingerprint matches the record (\(approval.prefix(8))).").help(approval)
                        } else {
                            Text("Explicit approval required.")
                        }
                    }
                }
                if run.unavailable != nil { Text("Decisions blocked until files are restored or retried.").bold() }
                Text("No agent turn linked. Criteria, code correctness and tests remain unverified.")
                    .foregroundStyle(.secondary)
            }
            .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func chooseFile(_ name: String) {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.resolvesAliases = false
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.prompt = "Import Markdown"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await controller.importOutput(name, url: url, visit: visit) }
        }
    }

    @ViewBuilder private var history: some View {
        if run.accepted.isEmpty && run.history.isEmpty {
            Text("Earlier versions appear here after advancing, requesting changes, revising or retrying.")
                .foregroundStyle(.secondary)
        }
        if !run.accepted.isEmpty {
            Text("Earlier stages").font(.headline)
            ForEach(run.accepted) { earlier in
                historyRow(earlier, active: true)
            }
        }
        if !run.history.isEmpty {
            Text("Previous attempts").font(.headline)
            Text("Retained for comparison. These decisions are not active.").font(.caption).foregroundStyle(.secondary)
            ForEach(run.history.reversed()) { prior in
                historyRow(prior, active: false)
            }
        }
    }

    private func historyRow(_ prior: WorkflowAttempt, active: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: prior.label).bold()
            Text(prior.unavailable == nil ? prior.decision : "Missing or changed result")
            HStack {
                Button(active ? "Read" : "Compare") { comparison = prior }
                if active { Button("Reopen...") { reopening = prior } }
            }
            .controlSize(.small)
            Divider()
        }
    }

    private var decisions: some View {
        VStack(alignment: .leading, spacing: 8) {
            if controller.chatOnly && run.unavailable == nil {
                Text("Already have the result in chat? Continue without saving a file or pasting the answer.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            } else if editing && run.unavailable == nil && run.missingOutputs.isEmpty && section == .prompt {
                Button("View drafts in Results", systemImage: "doc.text") { section = .results }
                    .buttonStyle(.link)
            } else if let needed = run.outstanding {
                Text(verbatim: needed).font(.callout).fixedSize(horizontal: false, vertical: true)
            } else if run.finished {
                Label("Workflow complete", systemImage: "checkmark.circle")
            }
            HStack {
                if let unavailable = run.unavailable, unavailable.id != attempt.id {
                    Button("Reopen \(unavailable.stageID)...") { reopening = unavailable }
                } else {
                    Button("Retry Stage") { act(.retry) }
                        .help("Keep this attempt in History and start with empty results")
                    if !editing && run.unavailable == nil {
                        Button("Revise") { act(.revise) }
                            .help("Keep this version in History and edit a new, unapproved copy")
                    }
                    Spacer()
                    if controller.chatOnly {
                        Button("Continue in Same Chat") { act(.continueInChat) }
                            .buttonStyle(.borderedProminent).disabled(!run.canContinueInChat || run.unavailable != nil)
                    } else if editing {
                        Button("Submit for Review") { act(.submit) }
                            .disabled(
                                !run.missingOutputs.isEmpty || run.unavailable != nil
                                    || attempt.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else if !run.finished {
                        if stage.approval && attempt.approval == nil {
                            Button("Approve") { act(.approve) }
                                .disabled(attempt.hasFeedback || run.unavailable != nil || section != .results)
                        }
                        Button(run.lastStage ? "Finish" : "Advance") { act(.advance) }
                            .buttonStyle(.borderedProminent).disabled(run.outstanding != nil)
                    }
                }
            }
        }
        .controlSize(.small).padding(12).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func act(_ action: WorkflowRun.Action) {
        Task { await controller.perform(.stage(action), visit: visit) }
    }
}

private struct WorkflowComparison: View {
    let earlier: WorkflowAttempt
    let current: WorkflowAttempt?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack {
            HStack {
                Text("Attempt history").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack(alignment: .top, spacing: 16) {
                version(earlier)
                if let current, current.id != earlier.id {
                    Divider()
                    version(current)
                }
            }
        }
        .padding(20).frame(width: current != nil && current?.id != earlier.id ? 800 : 560, height: 530)
    }

    private func version(_ attempt: WorkflowAttempt) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: attempt.label).font(.headline)
                Text(attempt.decision)
                ForEach((Array(attempt.artifacts.keys) + attempt.drafts.keys).sorted(), id: \.self) { name in
                    Text(verbatim: "\(name).md").bold()
                    if let value = attempt.result(name) {
                        WorkflowTextView(label: "\(name).md", text: value).frame(height: 210)
                    } else {
                        Text("Missing or changed file.").foregroundStyle(.secondary)
                    }
                }
                if attempt.hasFeedback {
                    Text("Feedback").bold()
                    Text(verbatim: attempt.feedback).textSelection(.enabled)
                }
                Text("Saved prompt").bold()
                WorkflowTextView(label: "Saved prompt", text: attempt.prompt).frame(height: 210)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
