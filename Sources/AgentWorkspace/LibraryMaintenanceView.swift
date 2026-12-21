import AppKit
import SwiftUI

struct LibraryMaintenanceView: View {
    private struct Refresh: Equatable {
        let active: Bool
        let external: UUID
        let local: UUID
    }

    let project: LibraryCheckout
    let source: LibraryCheckout?
    let preferredClient: Program?
    let active: Bool
    let externalRefresh: UUID
    let service: LibraryMaintenance
    let refreshLibrary: () -> Void

    @State private var expanded = false
    @State private var client: Program?
    @State private var skipped: Set<String> = []
    @State private var inventory: LibraryMaintenance.Inventory?
    @State private var preview: LibraryMaintenance.Preview?
    @State private var installMessage: String?
    @State private var evaluationMessage: String?
    @State private var output: [String] = []
    @State private var evaluationOutput: [String] = []
    @State private var running: LibraryMaintenance.Action?
    @State private var job: Task<Void, Never>?
    @State private var localRefresh = UUID()
    @State private var cancelling = false

    private var selectedClient: Program { client ?? preferredClient ?? .codex }
    private var selection: LibraryMaintenance.Selection? {
        source.map { .init(project: project, source: $0, client: selectedClient, skipped: skipped) }
    }

    var body: some View {
        DisclosureGroup("Maintenance", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                if let inventory {
                    if inventory.partial {
                        Text("Inventory is partial. Some locations could not be read within the scan limits.")
                            .foregroundStyle(.secondary)
                    }
                    DisclosureGroup("Skills and role files") {
                        entries(inventory.skills + inventory.agents)
                    }
                    roles("Codex roles", inventory.codexRoles)
                    roles("Copilot roles", inventory.copilotRoles)
                } else {
                    ProgressView("Reading local inventory…").controlSize(.small)
                }
                if let selection {
                    installer(selection)
                    evaluation(selection)
                } else {
                    Text(
                        "Choose a trusted skills checkout in Project Profile to preview installation or run offline checks."
                    )
                    .foregroundStyle(.secondary)
                }
                if running != nil {
                    HStack {
                        ProgressView().controlSize(.small)
                        if running == .apply {
                            Text("Once installation starts, it continues if you leave Library.")
                                .foregroundStyle(.secondary)
                        } else {
                            Button(cancelling ? "Cancelling…" : "Cancel Command") {
                                cancelling = true
                                job?.cancel()
                            }
                            .disabled(cancelling)
                        }
                    }
                }
            }
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.caption)
        .padding(10)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
        .task(id: Refresh(active: active && expanded, external: externalRefresh, local: localRefresh)) {
            guard active && expanded else { return }
            let read = Task.detached(priority: .utility) { service.inventory(source: source) }
            let loaded = await withTaskCancellationHandler {
                await read.value
            } onCancel: {
                read.cancel()
            }
            if !Task.isCancelled {
                inventory = loaded
                skipped = loaded.validSkips(skipped)
            }
        }
        .onChange(of: selection) {
            if running != .evaluate { job?.cancel() }
            preview = nil
            installMessage = nil
            output = []
        }
        .onChange(of: active && expanded) {
            if !active || !expanded { job?.cancel() }
        }
        .onDisappear { job?.cancel() }
    }

    private func entries(_ values: [LibraryMaintenance.Inventory.Entry]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if values.isEmpty { Text("No verifiable entries").foregroundStyle(.secondary) }
            ForEach(values) { entry in
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: entry.name)
                    Spacer(minLength: 6)
                    Text(verbatim: entry.location + " · " + entry.status.rawValue)
                        .foregroundStyle(entry.status == .conflict ? Color.orange : Color.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func roles(_ title: String, _ roles: [LibraryMaintenance.Inventory.Role]) -> some View {
        DisclosureGroup(title) {
            VStack(alignment: .leading, spacing: 4) {
                if roles.isEmpty { Text("No recognized local roles").foregroundStyle(.secondary) }
                ForEach(roles) { role in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: role.name)
                        Text(verbatim: "Model \(role.model ?? "Unknown") · Effort \(role.effort ?? "Unknown")")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
    }

    private func installer(_ selection: LibraryMaintenance.Selection) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Text("Skill installation").fontWeight(.semibold)
            Picker("Client", selection: Binding(get: { selectedClient }, set: { client = $0 })) {
                Text(Program.codex.title).tag(Program.codex)
                Text(Program.copilot.title).tag(Program.copilot)
            }
            .disabled(running != nil)
            if let skills = inventory?.availableSkills, !skills.isEmpty {
                DisclosureGroup("Skip skills (\(skipped.count))") {
                    ForEach(skills, id: \.self) { skill in
                        Toggle(
                            isOn: Binding(
                                get: { skipped.contains(skill) },
                                set: { skip in
                                    if skip { skipped.insert(skill) } else { skipped.remove(skill) }
                                })
                        ) { Text(verbatim: skill) }
                        .toggleStyle(.checkbox)
                    }
                }
                .disabled(running != nil)
            }

            if let executable = selectedClient.executable, service.executable(executable) == nil {
                Text("The selected client is unavailable on the app’s PATH.").foregroundStyle(.orange)
            }
            if let command = try? service.invocation(.preview, selection) {
                commandBlock(command)
                HStack {
                    Button("Preview Installation") { run(.preview, selection) }
                    Button("Copy Preview Command") { copy(command.terminal) }
                }
                .disabled(running != nil)
            } else {
                Text("Python 3 is unavailable on the app’s PATH.").foregroundStyle(.orange)
                Button("Copy Preview Command") { copy(service.fallback(.preview, selection)) }
            }
            if preview?.result.cleanPreview == true, let command = try? service.invocation(.apply, selection) {
                Text("Apply reruns preview and stops if the plan changed.")
                    .foregroundStyle(.secondary)
                commandBlock(command)
                Button("Apply Installation") { run(.apply, selection) }
                    .disabled(running != nil)
            }
            if let installMessage { Text(verbatim: installMessage) }
            outputBlock(output)
        }
    }

    private func evaluation(_ selection: LibraryMaintenance.Selection) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Text("Offline evaluation").fontWeight(.semibold)
            if let command = try? service.invocation(.evaluate, selection) {
                commandBlock(command)
                HStack {
                    Button("Run Offline Evaluation") { run(.evaluate, selection) }
                    Button("Copy Evaluation Command") { copy(command.terminal) }
                }
                .disabled(running != nil)
            } else {
                Button("Copy Evaluation Command") { copy(service.fallback(.evaluate, selection)) }
            }
            Text(verbatim: evaluationMessage ?? "Unverified · No offline evaluation observed.")
            outputBlock(evaluationOutput)
            Text("Optional model-backed trials are separate. See evals/README.md in the skills checkout for setup.")
                .foregroundStyle(.secondary)
        }
    }

    private func commandBlock(_ command: LibraryMaintenance.Invocation) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: command.directory).foregroundStyle(.secondary)
            Text(verbatim: command.terminal)
                .font(.caption.monospaced())
        }
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func outputBlock(_ lines: [String]) -> some View {
        if !lines.isEmpty {
            ScrollView {
                Text(verbatim: lines.joined(separator: "\n"))
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 130)
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func run(_ action: LibraryMaintenance.Action, _ selection: LibraryMaintenance.Selection) {
        guard job == nil else { return }
        let previous = preview
        running = action
        cancelling = false
        if action == .evaluate {
            evaluationMessage = "Running offline evaluation…"
            evaluationOutput = []
        } else {
            preview = nil
            installMessage = nil
            output = []
        }
        let worker = Task.detached(priority: .userInitiated) {
            () throws -> (LibraryMaintenance.Preview?, LibraryMaintenance.Result) in
            switch action {
            case .preview:
                let preview = try service.preview(selection)
                return (preview, preview.result)
            case .apply:
                guard let previous else { throw WorkspaceError.stale }
                return (nil, try service.apply(selection, preview: previous))
            case .evaluate:
                return (nil, try service.evaluate(selection))
            }
        }
        job = Task {
            defer {
                running = nil
                cancelling = false
                job = nil
                localRefresh = UUID()
                if action == .apply { refreshLibrary() }
            }
            do {
                let (nextPreview, result) = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                if action != .apply { try Task.checkCancellation() }
                switch action {
                case .preview:
                    preview = nextPreview
                    output = result.lines
                    installMessage =
                        result.cleanPreview
                        ? "Preview ready to apply."
                        : "Preview blocked (exit \(result.status)). Inspect the reported entries or run the copied command in Terminal."
                case .apply:
                    output = result.lines
                    installMessage =
                        result.status == 0 && result.recognized
                        ? "Installer completed. Start a fresh client session to pick up changes."
                        : "Installer stopped (exit \(result.status)). Some changes may have been made. Preview again to check the current installation."
                case .evaluate:
                    evaluationOutput = result.lines
                    evaluationMessage =
                        result.status != 0
                        ? "Offline evaluation failed (exit \(result.status))."
                        : result.recognized
                            ? "Offline evaluation completed (exit 0)." : "Unverified · No offline tests were reported."
                }
            } catch {
                let reason =
                    Task.isCancelled || error is CancellationError ? "Command cancelled." : error.localizedDescription
                if action == .evaluate {
                    evaluationMessage = "Unverified · " + reason
                } else if action == .apply {
                    installMessage = reason + " Preview again to check the current installation."
                } else {
                    installMessage = reason
                }
            }
        }
    }
}
