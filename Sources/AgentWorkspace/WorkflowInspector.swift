import SwiftUI

struct WorkflowInspector: View {
    let controller: WorkflowController
    let terminal: TerminalController
    let jira: JiraController
    let github: GitHubIssues
    let task: WorkspaceTask
    @ViewState private var choosing = false
    @ViewState private var confirmDiscard = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Workflow").font(.headline)
                Spacer()
                Button("Show Files") { controller.showFiles() }
                    .help(controller.library.folder?.path ?? "Edit YAML and Markdown in your editor, then reload")
                Button("Reload") { Task { await controller.load(task) } }
                Menu("More", systemImage: "ellipsis.circle") {
                    Button("Install Missing Examples") {
                        Task { await controller.load(task, installMissing: true) }
                    }
                    Button("Show Saved Runs") { controller.showFiles(saved: true) }
                        .disabled(controller.run == nil && !controller.savedTasks.contains(task))
                }
                .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
            }
            .controlSize(.small).padding(12).disabled(controller.busy)
            Divider()
            if controller.loading {
                ProgressView("Opening workflows...").padding()
            } else {
                if let message = controller.saveProblem {
                    VStack(alignment: .leading, spacing: 6) {
                        problem("Unsaved edits: " + message)
                        HStack {
                            Button("Retry Save") { Task { await controller.load(task) } }
                            Button("Discard Unsaved Edits...") { confirmDiscard = true }
                        }
                        if let pending = controller.document?.task, pending != task {
                            Button("Return to Unsaved Task") { terminal.select(pending) }
                        }
                    }
                    .padding(12).controlSize(.small)
                }
                if let error = controller.error {
                    HStack(alignment: .top) {
                        problem(error)
                        Spacer()
                        Button("Dismiss", systemImage: "xmark") { controller.error = nil }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                    .padding(12)
                }
                if controller.document?.task == task, let run = controller.run, !choosing {
                    runHeader(run, visit: controller.visit)
                    Divider()
                    WorkflowStageView(
                        controller: controller, run: run, visit: controller.visit, terminal: terminal,
                        jira: jira, github: github
                    )
                    .id(controller.visit)
                    .disabled(controller.deciding)
                } else {
                    library
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: task) {
            choosing = false
            await controller.load(task)
        }
        .task(id: controller.resultCheck?.id) {
            while !Task.isCancelled, controller.resultCheck != nil {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                await controller.invalidateChangedResults()
            }
        }
        .onDisappear { controller.leave() }
        .confirmationDialog("Discard unsaved edits?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard and Reload", role: .destructive) {
                Task { await controller.load(task, discard: true) }
            }
        } message: {
            Text("Copy any edits you need to keep first. Only the saved versions will remain.")
        }
    }

    private func problem(_ message: String) -> some View {
        Label {
            Text(verbatim: message).textSelection(.enabled)
        } icon: {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    private func runHeader(_ run: WorkflowRun, visit: UUID) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(verbatim: run.definition.title).font(.headline).lineLimit(2)
                Spacer()
                Button("New Run...") { choosing = true }
            }
            HStack {
                let runs = controller.document?.otherRuns ?? []
                if !runs.isEmpty {
                    Menu("Switch Run") {
                        ForEach(runs.reversed()) { other in
                            Button("\(other.definition.title) · \(other.id.uuidString.prefix(8))") {
                                Task { await controller.perform(.select(other.id), visit: visit) }
                            }
                        }
                    }
                    .fixedSize()
                }
                Text("Run \(run.id.uuidString.prefix(8))").monospacedDigit()
                Spacer()
                if controller.saveProblem != nil {
                    Text("Unsaved")
                } else {
                    Text(controller.dirty ? "Saving..." : "Saved locally")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            if controller.definitionChanged {
                problem("Files changed or unavailable. Using the saved definition. Start a new run for updates.")
            } else if !controller.library.problems.isEmpty || controller.indexProblem != nil {
                Text("Some workflows are unavailable. See New Run for details.").font(.caption)
            }
        }
        .disabled(controller.busy)
        .controlSize(.small).padding(12)
    }

    private var library: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if controller.run != nil {
                    Button("Back to Current Run") { choosing = false }
                    Text("Starting a new run keeps the previous one in Switch Run.")
                } else {
                    Text("Freeform").font(.title3.bold())
                    Text("Use the terminal on its own or choose a workflow. Starting a run never starts a program.")
                }
                Text("Edit the files in your preferred editor, then Reload. Only new runs use your changes.")
                    .font(.callout).foregroundStyle(.secondary)
                if let problem = controller.indexProblem { self.problem(problem) }
                ForEach(controller.library.problems.indices, id: \.self) { index in
                    problem(controller.library.problems[index])
                }
                if controller.library.definitions.isEmpty {
                    Text("Add a YAML definition or choose More > Install Missing Examples.")
                }
                ForEach(controller.library.definitions) { definition in
                    choice(definition, visit: controller.visit)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .disabled(controller.busy || controller.document?.task != task)
    }

    private func choice(_ definition: WorkflowDefinition, visit: UUID) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: definition.title).font(.headline)
                Text(verbatim: definition.stages.map(\.id).joined(separator: " → "))
                    .font(.callout).foregroundStyle(.secondary)
                DisclosureGroup(definition.source) {
                    ForEach(definition.stages) { stage in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: "\(stage.id) · \(stage.prompt)").bold()
                            Text(verbatim: stage.goal)
                            StageRequirements(stage: stage)
                            WorkflowTextView(label: stage.prompt, text: stage.template).frame(height: 140)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                    }
                }
                Button("Start Run") {
                    Task {
                        await controller.perform(.start(definition), visit: visit)
                        if controller.visit != visit { choosing = false }
                    }
                }
                .accessibilityLabel("Start \(definition.title)")
            }
            .padding(6)
        }
    }
}

struct StageRequirements: View {
    let stage: WorkflowStage
    var chatInputs: [String] = []
    var chatOnly = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Inputs: \(stage.inputs.isEmpty ? "None" : names(stage.inputs))")
            if !chatOnly {
                Text("Required: \(names(stage.outputs))\(stage.approval ? " + approval" : "")")
            }
            Text("Criteria: \(stage.criteria)")
            if chatInputs.isEmpty {
                Text(verbatim: stage.session.advice + " (manual).")
            } else {
                Text("Use the same conversation. For a fresh chat, add the earlier findings to the prompt.")
                    .foregroundStyle(.primary)
            }
            if stage.model != nil || stage.effort != nil {
                Text("Model: \(stage.model ?? "default") · Effort: \(stage.effort ?? "default").")
                Text("Not applied. Set preferences in your CLI.")
            }
        }
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func names(_ values: [String]) -> String {
        values.map { chatInputs.contains($0) ? "\($0) (chat only)" : "\($0).md" }.joined(separator: ", ")
    }
}
