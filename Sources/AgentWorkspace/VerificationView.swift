import SwiftUI

@MainActor @Observable
final class VerificationController {
    private struct ActiveRun {
        let id: UUID
        let cancellation: VerificationCancellation
        let task: Task<Void, Never>
    }

    private var active: [DirectoryID: ActiveRun] = [:]
    private(set) var completed: [ReviewContext: VerificationRun] = [:]
    private(set) var errors: [ReviewContext: String] = [:]
    private(set) var imports: [ReviewContext: VerificationImports] = [:]
    private(set) var preventionEvidence: [ReviewContext: ReviewPreventionEvidence] = [:]
    private var quitting = false
    let runner: VerificationRunner

    init(runner: VerificationRunner = VerificationRunner()) { self.runner = runner }

    var hasActiveRuns: Bool { !active.isEmpty }

    func runningID(in context: ReviewContext) -> UUID? {
        context.checkout.flatMap { active[LibraryCheckout($0).directory]?.id }
    }

    func execute(_ plan: VerificationPlan) async {
        let context = plan.context
        let directory = LibraryCheckout(plan.checkout).directory
        guard !quitting, active[directory] == nil else { return }
        let token = VerificationCancellation()
        errors[context] = nil
        let task = Task {
            defer { active[directory] = nil }
            do {
                completed[context] = try await runner.run(plan, cancellation: token)
                if completed.count > 16, let oldest = completed.values.min(by: { $0.endedAt < $1.endedAt }) {
                    completed[oldest.plan.context] = nil
                }
            } catch {
                errors[context] = error.localizedDescription
            }
        }
        active[directory] = ActiveRun(id: plan.id, cancellation: token, task: task)
        await task.value
    }

    func addImport(_ file: VerificationEvidenceFile, slot: VerificationImports.Slot, context: ReviewContext) {
        imports[context, default: VerificationImports()].set(file, slot: slot)
        let byteLimit = VerificationEvidenceFile.sizeLimit * 3
        while imports.count > 4 || imports.values.reduce(0, { $0 + $1.byteCount }) > byteLimit {
            guard let discarded = imports.keys.first(where: { $0 != context }) else { break }
            imports.removeValue(forKey: discarded)
        }
    }

    func clearImports(context: ReviewContext) { imports[context] = nil }

    func cancel(_ id: UUID) {
        active.values.first { $0.id == id }?.cancellation.cancel()
    }

    func retainPrevention(_ evidence: ReviewPreventionEvidence) {
        preventionEvidence[evidence.request.context] = evidence
        if preventionEvidence.count > 8, let oldest = preventionEvidence.values.min(by: { $0.date < $1.date }) {
            preventionEvidence[oldest.request.context] = nil
        }
    }

    func stopForQuit() async {
        quitting = true
        let running = Array(active.values)
        for run in running { run.cancellation.cancel() }
        for run in running { await run.task.value }
    }

    func resumeAfterCancelledQuit() { quitting = false }
}

// Consume one edited prompt after the sheet has gone away. The handoff retains
// the original terminal and revalidates it before inserting.
@MainActor
struct VerificationInvestigationInsertion {
    private var pending: (handoff: GuardedPromptHandoff, text: String, revalidate: () async -> Bool)?

    var isPending: Bool { pending != nil }

    mutating func queue(_ text: String, handoff: GuardedPromptHandoff, revalidate: @escaping () async -> Bool) {
        pending = (handoff, text, revalidate)
    }

    mutating func take() -> (@MainActor () async -> Bool)? {
        guard let request = pending else { return nil }
        pending = nil
        return { await request.handoff.insert(request.text, revalidate: request.revalidate) }
    }
}

struct VerificationView: View {
    private enum Mode { case selected, relevant, all }

    private struct Investigation: Identifiable {
        let id = UUID()
        let run: VerificationRun
        let chat: ReviewChat?
    }

    let controller: VerificationController
    let context: ReviewContext
    let current: @MainActor () -> Bool
    let chat: ReviewChat?
    let pullRequests: PullRequestsController
    let agent: AgentReading?
    let close: () -> Void
    var healthRecheck = false
    var healthJourney: ProjectHealthJourney?

    @State private var catalog: VerificationCatalog?
    @State private var sourceID: LibraryEntry.ID?
    @State private var checks: Set<String> = []
    @State private var journeys: Set<String> = []
    @State private var loading = true
    @State private var error: String?
    @State private var refresh = UUID()
    @State private var manualArguments = ""
    @State private var manualDirectory = "."
    @State private var evidenceDirectory = ""
    @State private var preparing = false
    @State private var preview: VerificationPlan?
    @State private var investigation: Investigation?
    @State private var investigationInsertion = VerificationInvestigationInsertion()
    @State private var insertingInvestigation = false
    @State private var copied = false
    @State private var showingPrevention = false

    private var source: VerificationSource? { catalog?.sources.first { $0.id == sourceID } }
    private var busy: Bool { controller.runningID(in: context) != nil }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Verification", systemImage: "checkmark.seal").font(.headline)
                Spacer()
                Button("Refresh recipes", systemImage: "arrow.clockwise") { refresh = UUID() }
                    .labelStyle(.iconOnly).disabled(loading || preparing)
                Button("Close Verification", systemImage: "xmark") { close() }.labelStyle(.iconOnly)
            }.buttonStyle(.borderless).padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let checkout = context.checkout {
                        Text(verbatim: checkout.path).font(.caption).textSelection(.enabled)
                        TextField("JUnit evidence subfolder (optional, checkout-relative)", text: $evidenceDirectory)
                            .disabled(preparing)
                        if healthRecheck {
                            Text("Select the feature journey and review its relevant checks before running.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if loading {
                            ProgressView("Loading verification recipes…").controlSize(.small)
                        } else if let catalog {
                            ForEach(catalog.problems, id: \.self) { Text(verbatim: $0).foregroundStyle(.secondary) }
                            if let source { recipe(source) } else { manual }
                        }
                    } else {
                        Text("Select a Git checkout to verify.")
                    }
                    if let error { Text(verbatim: error).foregroundStyle(.red) }
                    if let error = controller.errors[context] { Text(verbatim: error).foregroundStyle(.red) }
                    if copied {
                        Text("Copied for your terminal. Execution there is unobserved.").foregroundStyle(.secondary)
                    }
                    if let runID = controller.runningID(in: context) {
                        HStack {
                            ProgressView("Running checks…").controlSize(.small)
                            Spacer()
                            Button("Cancel Run") { controller.cancel(runID) }
                        }
                    }
                    if let evidence = controller.preventionEvidence[context] {
                        Button("Prevention Evidence…") { showingPrevention = true }
                            .popover(isPresented: $showingPrevention) {
                                ReviewPreventionEvidenceView(
                                    evidence: evidence,
                                    run: evidence.request.observedRun(in: controller.completed, after: evidence.date))
                            }
                    }
                    if let run = controller.completed[context] {
                        Divider()
                        result(run)
                    }
                    Divider()
                    VerificationEvidenceSources(
                        controller: controller, context: context, current: current,
                        pullRequests: pullRequests, agent: agent)
                }.padding().frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: refresh) { await load() }
        .onChange(of: sourceID) {
            checks = []
            journeys = initialJourney(in: source)
        }
        .sheet(item: $preview) { plan in
            VerificationPreview(
                plan: plan, current: current,
                execute: {
                    guard current(), !busy, preview?.id == plan.id else { return }
                    preview = nil
                    Task { await controller.execute(plan) }
                },
                copy: {
                    guard current(), let copyText = plan.copyText else { return }
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(copyText, forType: .string)
                    preview = nil
                })
        }
        .sheet(item: $investigation, onDismiss: insertInvestigation) { request in
            let run = request.run
            let currentRun: @MainActor () -> Bool = {
                current() && controller.completed[context]?.id == run.id
            }
            let active: @MainActor () -> Bool = { currentRun() && investigation?.id == request.id }
            ReviewPromptEditor(
                title: "Investigate Verification Run", text: run.investigation(), chat: request.chat,
                isCurrent: active,
                insert: { text in
                    guard active() else { return }
                    let destination = GuardedPromptHandoff(chat: request.chat, isCurrent: currentRun)
                    investigationInsertion.queue(text, handoff: destination, revalidate: { await verifies(run) })
                    investigation = nil
                },
                copy: { text in
                    Task {
                        guard await verifies(run), active() else { return }
                        NSPasteboard.general.clearContents()
                        if NSPasteboard.general.setString(text, forType: .string) { investigation = nil }
                    }
                })
        }
    }

    private func insertInvestigation() {
        guard let insert = investigationInsertion.take() else { return }
        insertingInvestigation = true
        Task {
            let inserted = await insert()
            if !inserted, current() {
                error = "The checkout or terminal changed. Reopen the investigation prompt."
            }
            insertingInvestigation = false
        }
    }

    private func recipe(_ source: VerificationSource) -> some View {
        let recipe = source.recipe
        return VStack(alignment: .leading, spacing: 10) {
            if let sources = catalog?.sources, sources.count > 1 {
                Picker("Recipe", selection: $sourceID) {
                    ForEach(sources) { candidate in
                        Text(verbatim: "\(candidate.recipe.project) · \(candidate.entry.source)")
                            .tag(Optional(candidate.id))
                    }
                }
            } else {
                Text(verbatim: recipe.project).font(.headline)
            }
            Text(verbatim: source.path).font(.caption).textSelection(.enabled)
            VerificationSetup(recipe: recipe)
            Text("Feature journeys").font(.subheadline.bold())
            ForEach(recipe.journeys) { journey in
                Toggle(isOn: selection(journey.id, in: $journeys)) {
                    VStack(alignment: .leading) {
                        Text(verbatim: journey.id)
                        Text(verbatim: journey.goal).font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: journey.checkNames.joined(separator: ", ")).font(.caption.monospaced())
                    }
                }
            }
            Text("Named checks").font(.subheadline.bold())
            ForEach(recipe.checks.keys.sorted(), id: \.self) { name in
                Toggle(isOn: selection(name, in: $checks)) { Text(verbatim: name) }
            }
            ViewThatFits {
                HStack { runButtons(source) }
                VStack(alignment: .leading) { runButtons(source) }
            }.disabled(busy || preparing)
        }
    }

    @ViewBuilder private func runButtons(_ source: VerificationSource) -> some View {
        Button("Run Selected") { review(.selected, source) }.disabled(checks.isEmpty)
        Button("Run Relevant") { review(.relevant, source) }.disabled(journeys.isEmpty)
        Button("Run All") { review(.all, source) }
    }

    private var manual: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No verification recipe in the active Library profile.")
            Text("Manual check").font(.subheadline.bold())
            TextField("Checkout-relative working directory", text: $manualDirectory)
            TextField(#"Arguments as JSON, e.g. ["make","test"]"#, text: $manualArguments)
                .font(.body.monospaced()).disableAutocorrection(true)
            Button("Review Manual Check") {
                guard let argv = try? JSONDecoder().decode([String].self, from: Data(manualArguments.utf8)) else {
                    error = "Enter a JSON array containing the executable followed by its arguments."
                    return
                }
                prepare(
                    source: nil, commands: [("Manual check", .init(argv: argv, cwd: manualDirectory))], journeys: [])
            }.disabled(busy || preparing || manualArguments.isEmpty)
        }
    }

    private func result(_ run: VerificationRun) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Observed local run").font(.headline)
            Text(verbatim: run.summary).font(.subheadline)
            Text(verbatim: run.attempts).font(.caption)
            if let reason = run.stopReason { Text(verbatim: reason).font(.caption).foregroundStyle(.secondary) }
            Text(verbatim: run.id.uuidString).font(.caption.monospaced()).textSelection(.enabled)
            Text(run.startedAt.formatted() + " – " + run.endedAt.formatted()).font(.caption)
            snapshot("Start", run.start)
            snapshot("End", run.end)
            ForEach(run.invocations) { invocation in
                DisclosureGroup {
                    if let problem = invocation.problem { Text(verbatim: problem).foregroundStyle(.secondary) }
                    if let path = invocation.logPath { Text(verbatim: path).font(.caption).textSelection(.enabled) }
                    Text(verbatim: invocation.log).font(.caption.monospaced()).textSelection(.enabled)
                    if let evidence = invocation.evidence {
                        VerificationObservedReports(evidence: evidence)
                    } else {
                        Text("JUnit evidence uncertain. No report folder selected.").font(.caption)
                    }
                } label: {
                    let status = invocation.exitCode.map { "exit \($0)" } ?? "exit unavailable"
                    Text(verbatim: "\(invocation.command.name) · \(status)")
                }
            }
            ForEach(run.plan.journeys) { journey in
                Text(verbatim: "\(journey.id) · Outcome unknown").font(.caption)
            }
            ForEach(run.gaps, id: \.self) { Text(verbatim: $0).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Button("Copy Run Summary") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(run.evidenceSummary, forType: .string)
                }
                Button("Review Retry") {
                    let source = run.plan.source.flatMap { previous in catalog?.sources.first { $0.id == previous.id } }
                    if let source {
                        let commands = run.plan.commands.compactMap { command in
                            source.recipe.checks[command.name].map { (command.name, $0) }
                        }
                        guard commands.count == run.plan.commands.count else {
                            error = "Checks in the last run have changed. Select checks from the current recipe."
                            return
                        }
                        let ids = Set(run.plan.journeys.map(\.id))
                        let journeys = source.recipe.journeys.filter { ids.contains($0.id) }
                        prepare(source: source, commands: commands, journeys: journeys)
                    } else if run.plan.source == nil {
                        prepare(source: nil, commands: run.plan.commands.map { ($0.name, $0.check) }, journeys: [])
                    } else {
                        error = "That recipe is unavailable. Refresh or select another recipe."
                    }
                }.disabled(busy || preparing || loading)
                if (run.failed || run.stopReason != nil) && !run.cancelled {
                    Button("Investigate Run") { investigation = Investigation(run: run, chat: chat) }
                        .disabled(insertingInvestigation || investigationInsertion.isPending)
                }
            }
        }
    }

    private func snapshot(_ label: String, _ snapshot: VerificationRun.Snapshot) -> some View {
        VStack(alignment: .leading) {
            Text(verbatim: "\(label) · \(snapshot.changeState)")
            Text(verbatim: snapshot.revision ?? "Revision unavailable")
            if let digest = snapshot.digest { Text(verbatim: digest) }
        }.font(.caption.monospaced()).textSelection(.enabled)
    }

    private func selection(_ value: String, in set: Binding<Set<String>>) -> Binding<Bool> {
        Binding {
            set.wrappedValue.contains(value)
        } set: { enabled in
            if enabled { set.wrappedValue.insert(value) } else { set.wrappedValue.remove(value) }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        guard let checkout = context.checkout else { return }
        let runner = controller.runner
        do {
            let updated = try await Task.detached(priority: .utility) { try runner.catalog(checkout) }.value
            guard !Task.isCancelled, current() else { return }
            catalog = updated
            if let healthJourney, let target = updated.sources.first(where: { !initialJourney(in: $0).isEmpty }) {
                sourceID = target.id
                journeys = [healthJourney.id]
                error = nil
            } else {
                if !updated.sources.contains(where: { $0.id == sourceID }) { sourceID = updated.sources.first?.id }
                error =
                    healthJourney == nil
                    ? nil : "The earlier recipe or journey is unavailable. Select a current journey."
            }
        } catch {
            guard !Task.isCancelled, current() else { return }
            catalog = nil
            self.error = error.localizedDescription
        }
    }

    private func initialJourney(in source: VerificationSource?) -> Set<String> {
        guard let source, let healthJourney,
            source.recipe.journeys.contains(where: {
                ProjectHealthJourney(source: source, journey: $0) == healthJourney
            })
        else { return [] }
        return [healthJourney.id]
    }

    private func review(_ mode: Mode, _ source: VerificationSource) {
        let recipe = source.recipe
        let selected: [VerificationRecipe.Journey]
        let names: [String]
        switch mode {
        case .selected:
            selected = []
            names = checks.sorted()
        case .relevant:
            selected = recipe.journeys.filter { journeys.contains($0.id) }
            names = recipe.relevant(to: journeys)
        case .all:
            selected = recipe.journeys
            let ordered = recipe.relevant(to: Set(selected.map(\.id)))
            names = ordered + Set(recipe.checks.keys).subtracting(ordered).sorted()
        }
        prepare(
            source: source, commands: names.compactMap { name in recipe.checks[name].map { (name, $0) } },
            journeys: selected)
    }

    private func prepare(
        source: VerificationSource?, commands: [(String, VerificationRecipe.Check)],
        journeys: [VerificationRecipe.Journey]
    ) {
        guard current(), !preparing, !busy else { return }
        preparing = true
        error = nil
        copied = false
        let runner = controller.runner
        let catalog = self.catalog
        let context = self.context
        let evidenceDirectory = self.evidenceDirectory
        Task {
            defer { preparing = false }
            do {
                let plan = try await Task.detached(priority: .utility) {
                    try runner.prepare(
                        context: context, catalog: catalog, source: source, checks: commands,
                        journeys: journeys, evidenceDirectory: evidenceDirectory)
                }.value
                if current() { preview = plan }
            } catch {
                if current() { self.error = error.localizedDescription }
            }
        }
    }

    private func verifies(_ run: VerificationRun) async -> Bool {
        let checkout = run.plan.checkout
        let git = ReviewGit(store: controller.runner.store)
        return await Task.detached(priority: .utility) { (try? git.inspect(checkout)) != nil }.value
    }
}

private struct VerificationSetup: View {
    let recipe: VerificationRecipe

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Prerequisites").font(.subheadline.bold())
            let prerequisites = recipe.setup["prerequisites", default: []]
            if prerequisites.isEmpty { Text("None listed").foregroundStyle(.secondary) }
            ForEach(prerequisites.indices, id: \.self) { Text(verbatim: prerequisites[$0]) }
            DisclosureGroup("Setup and cleanup notes") {
                ForEach(["drivers", "build", "data", "start", "readiness", "cleanup"], id: \.self) { field in
                    let values = recipe.setup[field, default: []]
                    if !values.isEmpty {
                        Text(field.capitalized).font(.caption.bold())
                        Text(verbatim: values.joined(separator: "\n")).font(.caption).textSelection(.enabled)
                    }
                }
            }
        }
    }
}

struct VerificationPreview: View {
    let plan: VerificationPlan
    let current: @MainActor () -> Bool
    let execute: () -> Void
    let copy: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review Verification Commands").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: plan.source.map { "Source: " + encoded($0.path) } ?? "Source: Manual entry")
                        .textSelection(.enabled)
                    if let root = plan.evidenceRoot {
                        Text(verbatim: "JUnit evidence folder: " + encoded(root.path)).textSelection(.enabled)
                    } else {
                        Text("No JUnit evidence folder selected.")
                    }
                    if let recipe = plan.source?.recipe { VerificationSetup(recipe: recipe) }
                    ForEach(plan.journeys) { journey in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: journey.id).bold()
                            Text(verbatim: journey.goal)
                            Text("Starting conditions").font(.caption.bold())
                            Text(verbatim: journey.startingConditions.joined(separator: "\n"))
                            Text("Interactions").font(.caption.bold())
                            ForEach(journey.interactions.indices, id: \.self) { index in
                                Text(verbatim: "\(index + 1). \(journey.interactions[index])")
                            }
                            Text("Expected outcome").font(.caption.bold())
                            Text(verbatim: journey.expectedOutcome)
                        }.textSelection(.enabled)
                    }
                    ForEach(plan.commands.indices, id: \.self) { index in
                        let command = plan.commands[index]
                        VStack(alignment: .leading) {
                            Text(verbatim: command.name).bold()
                            Text(verbatim: "Executable: " + (command.executable.map { encoded($0) } ?? "Unavailable"))
                            Text(verbatim: "Working directory: " + encoded(command.directory))
                            Text(verbatim: "argv: " + encoded(command.check.argv))
                        }.font(.body.monospaced()).textSelection(.enabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 420)
            Text(
                "Checks run with the app’s environment. Complete any required setup before executing. "
                    + "Commands copied to a terminal are unobserved."
            ).font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Copy for Terminal", action: copy).disabled(!current() || plan.copyText == nil)
                Button("Execute", action: execute).buttonStyle(.borderedProminent).disabled(!current())
            }
        }.padding(20).frame(width: 620)
    }

    private func encoded(_ values: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let text = (try? encoder.encode(values)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return text.unicodeScalars.map { scalar in
            VerificationPlan.Command.visible(scalar) ? String(scalar) : String(format: "\\u{%04X}", scalar.value)
        }.joined()
    }
}
