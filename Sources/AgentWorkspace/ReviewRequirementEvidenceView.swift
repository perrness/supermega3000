import SwiftUI
import UniformTypeIdentifiers

struct ReviewRequirementEvidenceView: View {
    let controller: ReviewController
    let verification: VerificationController
    let chat: ReviewChat?
    let guide: ReviewGuide
    let entry: ReviewGuide.RequirementEntry
    let current: Bool
    let inputs: [ReviewCheckout: VerificationRun.Snapshot]?

    @Environment(\.scenePhase) private var scenePhase
    @State private var sheet: Sheet?
    @State private var insertion = VerificationInvestigationInsertion()
    @State private var visible = false
    @State private var preparing = false
    @State private var message: String?

    private enum Sheet: String, Identifiable {
        case select, manual, report, failure, artifact, rerun, investigate

        var id: String { rawValue }
    }

    private struct Action {
        let id = UUID()
        let link: ReviewRequirementEvidence.Link
        let result: ReviewRequirementEvidence.Resolution
    }

    @State private var action: Action?
    @State private var investigationID: UUID?
    @State private var preview: VerificationPlan?
    @State private var selectedRun: VerificationRun?
    @State private var selectedCase: ReviewRequirementEvidence.Case?
    @State private var selectedArtifact: VerificationEvidenceFile?

    private var runs: [VerificationRun] {
        verification.completed.values.filter { run in
            run.plan.context.task == guide.request.scope.task && comparison(run.plan.checkout) != nil
        }.sorted { $0.endedAt > $1.endedAt }
    }

    private var record: ReviewRequirementEvidence.Record? {
        controller.requirementRecord(criterion: entry.id, request: guide.request.id)
    }

    private func comparison(_ checkout: ReviewCheckout) -> ReviewComparison? {
        controller.comparisons.first { $0.checkout == checkout }
    }

    private var resolution: ReviewRequirementEvidence.Resolution {
        guard current else {
            return .init(status: .stale, detail: "The requirement mapping is unavailable or out of date.")
        }
        switch record {
        case .observed(let link):
            return controller.resolveRequirement(link, run: verification.completed[link.context], inputs: inputs)
        case .manual(let manual):
            guard let comparison = comparison(manual.checkout) else {
                return .init(status: .stale, detail: manual.name + " · The playtest checkout changed.")
            }
            return ReviewRequirementEvidence.resolve(
                manual, current: inputs?[manual.checkout],
                revision: comparison.snapshot?.target.head,
                headOnly: comparison.branchRequest?.includeWorkingTree == false)
        case nil:
            return .init(
                status: .unknown,
                detail: runs.isEmpty
                    ? "No retained run for this task and reviewed checkout."
                    : "No test or journey linked to this criterion.")
        }
    }

    private var origin: String {
        switch record {
        case .manual: return "Reviewer playtest"
        case .observed(let link):
            switch link.target {
            case .test: return "App-observed local JUnit"
            case .journey: return "Local verification recipe and run"
            }
        case nil: return "None"
        }
    }

    var body: some View {
        let result = resolution
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: "Execution result · " + result.status.rawValue).font(.subheadline.weight(.medium))
            Text(verbatim: result.detail).foregroundStyle(.secondary)
            Text(verbatim: "Evidence origin · " + origin).foregroundStyle(.secondary)
            if let run = result.run {
                Text(
                    verbatim: run.plan.checkout.path + " · " + (run.start.revision ?? "Unknown revision")
                        + " · Run " + run.id.uuidString
                ).font(.caption).textSelection(.enabled)
            }
            if case .manual(let manual) = record {
                Text(verbatim: manual.notes).textSelection(.enabled)
                if let artifact = manual.artifact {
                    Button("Open Playtest Artifact") {
                        selectedArtifact = artifact
                        sheet = .artifact
                    }
                    .disabled(!current)
                }
            }
            if let message { Text(verbatim: message).foregroundStyle(.secondary) }
            if current {
                ViewThatFits(in: .horizontal) {
                    HStack { linkActions(result) }
                    VStack(alignment: .leading) { linkActions(result) }
                }
                if case .observed(let link) = record {
                    let action = Action(link: link, result: result)
                    ViewThatFits(in: .horizontal) {
                        HStack { runActions(action) }
                        VStack(alignment: .leading) { runActions(action) }
                    }
                }
            }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .sheet(item: $sheet, onDismiss: didDismiss) { item in
            sheetContent(item)
        }
    }

    @ViewBuilder private func linkActions(_ result: ReviewRequirementEvidence.Resolution) -> some View {
        Button("Link Test or Journey…") { sheet = .select }.disabled(runs.isEmpty)
        Button("Record Playtest…") { sheet = .manual }
        if record != nil {
            Button("Clear Execution Link") { save(nil) }
        }
        if let test = result.test, let run = result.run {
            Button("Open Report") { select(test, run: run, sheet: .report) }
            if [.failed, .error].contains(test.test.outcome) {
                Button("Open Failure") { select(test, run: run, sheet: .failure) }
            }
        }
    }

    @ViewBuilder private func runActions(_ action: Action) -> some View {
        Button("Rerun Relevant Checks…") { prepareRun(action) }
            .disabled(
                preparing || verification.runningID(in: action.link.context) != nil || action.link.rerunCommands.isEmpty
            )
        Button("Investigate…") {
            guard isCurrent(action) else { return }
            self.action = action
            investigationID = action.id
            sheet = .investigate
        }
    }

    private func select(_ test: ReviewRequirementEvidence.Case, run: VerificationRun, sheet: Sheet) {
        guard isCurrent(run) else { return }
        selectedRun = run
        selectedCase = test
        self.sheet = sheet
    }

    @ViewBuilder private func sheetContent(_ item: Sheet) -> some View {
        switch item {
        case .select:
            ReviewRequirementRunPicker(runs: runs, current: { isCurrent() }) { run, link in
                Task {
                    guard await revalidate(run), sheet == .select else { return }
                    save(.observed(link))
                    sheet = nil
                }
            }
        case .manual:
            ReviewRequirementPlaytest(
                checkouts: guide.request.scope.comparisons.map(\.checkout),
                current: { isCurrent() }
            ) { checkout, name, notes, blocked, artifact in
                guard let inputs = await controller.readRequirementInputs(request: guide.request.id),
                    isCurrent(), sheet == .manual, let snapshot = inputs[checkout]
                else { return false }
                guard
                    save(
                        .manual(
                            .init(
                                checkout: checkout, snapshot: snapshot, name: name,
                                notes: notes, blocked: blocked, artifact: artifact)))
                else {
                    throw WorkflowError("Retained playtest artifacts exceed 32 MiB for this Review visit.")
                }
                sheet = nil
                return true
            }
        case .report, .failure:
            if let run = selectedRun, let test = selectedCase, isCurrent(run) {
                ReviewRequirementEvidencePanel(
                    title: item == .report ? "Captured JUnit Report" : "Captured JUnit Failure"
                ) {
                    Text(verbatim: test.report.id).font(.subheadline.bold())
                    Text(verbatim: test.label)
                    Text(
                        verbatim: "Run " + run.id.uuidString + " · Invocation "
                            + test.id.invocation.uuidString + " · Case \(test.id.test + 1)")
                    Text(verbatim: test.test.outcome.rawValue).bold()
                    if !test.test.detail.isEmpty { Text(verbatim: test.test.detail).monospaced() }
                    if item == .report { VerificationJUnitResults(report: test.report.parsed) }
                }
            } else {
                ReviewRequirementEvidencePanel(title: "Evidence unavailable") {
                    Text("The retained run or requirement mapping changed.")
                }
            }
        case .artifact:
            if let file = selectedArtifact, isCurrent() {
                ReviewRequirementEvidencePanel(title: "Playtest Artifact") {
                    VerificationArtifactView(label: "Reviewer supplied", file: file, current: { isCurrent() })
                }
            }
        case .rerun:
            if let plan = preview, let action {
                VerificationPreview(
                    plan: plan,
                    current: { isCurrent(action) && verification.runningID(in: action.link.context) == nil },
                    execute: { start(plan, action: action, copy: false) },
                    copy: { start(plan, action: action, copy: true) })
            }
        case .investigate:
            if let action { investigation(action) }
        }
    }

    @discardableResult
    private func save(_ record: ReviewRequirementEvidence.Record?) -> Bool {
        controller.setRequirementRecord(record, criterion: entry.id, request: guide.request.id)
    }

    private func isCurrent(_ run: VerificationRun? = nil) -> Bool {
        visible && scenePhase == .active
            && controller.requirementEvidenceKey(criterion: entry.id, request: guide.request.id) != nil
            && (run.map { verification.completed[$0.plan.context]?.id == $0.id } ?? true)
    }

    private func revalidate(_ run: VerificationRun) async -> Bool {
        guard isCurrent(run), await controller.readRequirementInputs(request: guide.request.id) != nil
        else { return false }
        return isCurrent(run)
    }

    private func isCurrent(_ action: Action) -> Bool {
        guard isCurrent(), case .observed(let link) = record, link.id == action.link.id else { return false }
        return verification.completed[link.context]?.id == action.result.run?.id
    }

    private func revalidate(_ action: Action) async -> Bool {
        guard isCurrent(action), await controller.readRequirementInputs(request: guide.request.id) != nil
        else { return false }
        return isCurrent(action)
    }

    private func prepareRun(_ action: Action) {
        guard !preparing, isCurrent(action) else { return }
        let link = action.link
        let commands = link.rerunCommands
        guard !commands.isEmpty else { return }
        let runner = verification.runner
        preparing = true
        message = nil
        Task {
            defer { preparing = false }
            guard await revalidate(action) else { return }
            do {
                let plan = try await Task.detached(priority: .utility) {
                    try runner.prepareRerun(link.plan, commands: commands, journeys: link.rerunJourneys)
                }.value
                guard isCurrent(action) else { return }
                self.action = action
                preview = plan
                sheet = .rerun
            } catch {
                if isCurrent(action) { message = error.localizedDescription }
            }
        }
    }

    private func start(_ plan: VerificationPlan, action: Action, copy: Bool) {
        Task {
            guard await revalidate(action), preview?.id == plan.id, sheet == .rerun,
                verification.runningID(in: plan.context) == nil
            else { return }
            if copy {
                guard let text = plan.copyText else { return }
                NSPasteboard.general.clearContents()
                if NSPasteboard.general.setString(text, forType: .string) { message = "Copied unobserved commands." }
                sheet = nil
            } else {
                sheet = nil
                await verification.execute(plan)
                if isCurrent() { message = verification.errors[plan.context] }
            }
        }
    }

    private func isCurrentInvestigation(_ action: Action) -> Bool {
        investigationID == action.id && isCurrent(action)
    }

    private func revalidateInvestigation(_ action: Action) async -> Bool {
        guard isCurrentInvestigation(action),
            await controller.revalidateRequirementInvestigation(
                action.link,
                expected: action.result, request: guide.request.id)
        else { return false }
        return isCurrentInvestigation(action)
    }

    private func investigation(_ action: Action) -> some View {
        let checkout = action.link.plan.checkout
        let text = action.link.investigation(criterion: entry.criterion.text, result: action.result)
        let destination = controller.context?.checkout == checkout ? chat : nil
        return ReviewPromptEditor(
            title: "Investigate Requirement Evidence", text: text, chat: destination,
            isCurrent: { isCurrentInvestigation(action) && sheet == .investigate },
            insert: { edited in
                guard isCurrentInvestigation(action), sheet == .investigate else { return }
                insertion.queue(
                    edited,
                    handoff: GuardedPromptHandoff(
                        chat: destination,
                        isCurrent: {
                            isCurrentInvestigation(action) && controller.context?.checkout == checkout
                        }),
                    revalidate: { await revalidateInvestigation(action) })
                sheet = nil
            },
            copy: { edited in
                Task {
                    let validated = await revalidateInvestigation(action)
                    guard sheet == .investigate, investigationID == action.id else { return }
                    guard validated else {
                        message = "The execution evidence changed. Reopen the investigation."
                        sheet = nil
                        return
                    }
                    if controller.copyPrompt(edited) { sheet = nil }
                }
            })
    }

    private func didDismiss() {
        action = nil
        selectedRun = nil
        selectedCase = nil
        selectedArtifact = nil
        preview = nil
        guard let insert = insertion.take() else { return }
        let dismissedInvestigation = investigationID
        Task {
            let added = await insert()
            if visible, investigationID == dismissedInvestigation {
                message =
                    added
                    ? "Added investigation prompt to chat. Submit it manually."
                    : "The requirement, execution evidence or terminal changed. Reopen the investigation."
            }
        }
    }
}

private struct ReviewRequirementEvidencePanel<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }.padding(20).frame(width: 620, height: 440)
    }
}

private struct ReviewRequirementRunPicker: View {
    let runs: [VerificationRun]
    let current: () -> Bool
    let select: (VerificationRun, ReviewRequirementEvidence.Link) -> Void

    @State private var search = ""

    var body: some View {
        ReviewRequirementEvidencePanel(title: "Link Execution Evidence") {
            TextField("Filter by suite, class, test case, or journey", text: $search)
            if runs.isEmpty { Text("No retained run for this task and reviewed checkout.") }
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(runs) { run in
                    Text(verbatim: run.plan.checkout.path).font(.headline)
                    Text(verbatim: run.endedAt.formatted() + " · Run " + run.id.uuidString).font(.caption)
                    if ReviewRequirementEvidence.cases(in: run).isEmpty {
                        Text("No fresh JUnit cases were captured.").foregroundStyle(.secondary)
                    }
                    ForEach(ReviewRequirementEvidence.cases(in: run).filter { matches($0.label) }) { candidate in
                        Button {
                            if let link = ReviewRequirementEvidence.link(candidate, in: run), current() {
                                select(run, link)
                            }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(verbatim: candidate.label + " · " + candidate.test.outcome.rawValue)
                                Text(
                                    verbatim: candidate.command.name + " · Invocation "
                                        + candidate.id.invocation.uuidString
                                        + " · " + candidate.report.id + " · Case \(candidate.id.test + 1)"
                                ).font(.caption)
                            }.multilineTextAlignment(.leading)
                        }.disabled(!current())
                    }
                    if let source = run.plan.source {
                        ForEach(run.plan.journeys.filter { matches($0.id) }) { journey in
                            Button {
                                if current() { select(run, .init(plan: run.plan, target: .journey(journey))) }
                            } label: {
                                Text(verbatim: journey.id + " · Journey · " + source.path)
                            }.disabled(!current())
                        }
                    }
                }
            }
        }
    }

    private func matches(_ text: String) -> Bool { search.isEmpty || text.localizedStandardContains(search) }
}

private struct ReviewRequirementPlaytest: View {
    let checkouts: [ReviewCheckout]
    let current: () -> Bool
    let record: (ReviewCheckout, String, String, Bool, VerificationEvidenceFile?) async throws -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var selected: ReviewCheckout?
    @State private var name = ""
    @State private var notes = ""
    @State private var blocked = false
    @State private var picker = false
    @State private var artifact: VerificationEvidenceFile?
    @State private var problem: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Record Manual Playtest").font(.headline)
            Picker("Checkout", selection: $selected) {
                ForEach(checkouts, id: \.self) { checkout in
                    Text(verbatim: checkout.path).tag(Optional(checkout))
                }
            }
            .onAppear { if selected == nil { selected = checkouts.first } }
            TextField("Playtest or journey name", text: $name)
            TextField("Observed behavior or blocker", text: $notes, axis: .vertical).lineLimit(3...6)
            Toggle("Playtest blocked", isOn: $blocked)
            HStack {
                Button("Attach Local Artifact…") { picker = true }.disabled(busy)
                if let artifact {
                    Text(verbatim: artifact.name)
                    Button("Remove") { self.artifact = nil }.disabled(busy)
                }
            }
            if let problem { Text(verbatim: problem).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Record Playtest") { save() }.buttonStyle(.borderedProminent)
                    .disabled(
                        !current() || selected == nil || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
            }
        }.padding(20).frame(width: 540)
            .fileImporter(isPresented: $picker, allowedContentTypes: [.item]) { result in
                guard current() else { return }
                busy = true
                Task {
                    defer { busy = false }
                    do {
                        let url = try result.get()
                        let file = try await Task.detached(priority: .utility) {
                            try VerificationEvidenceFile(importing: url)
                        }.value
                        if current() {
                            artifact = file
                            problem = nil
                        }
                    } catch {
                        if current() { problem = error.localizedDescription }
                    }
                }
            }
    }

    private func save() {
        guard current(), !busy, let selected else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let saved = try await record(
                    selected, String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)),
                    String(notes.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4_000)), blocked, artifact)
                if !saved { problem = "The comparison changed. Reopen the playtest for the current mapping." }
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
