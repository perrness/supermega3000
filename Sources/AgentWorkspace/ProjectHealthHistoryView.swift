import SwiftUI

struct ProjectHealthHistoryView: View {
    private struct CheckSelection: Identifiable {
        let id = UUID()
        let scope: ProjectHealthHistory.Scope
        let finding: ProjectHealthHistory.Finding
        let run: VerificationRun
    }

    private struct ResolutionSelection: Identifiable {
        let id = UUID()
        let scope: ProjectHealthHistory.Scope
        let finding: ProjectHealthHistory.Finding
        let review: ProjectHealthController.ResolutionReview
    }

    let controller: ProjectHealthController
    let checkout: ReviewCheckout
    let current: () -> Bool
    let observedRun: VerificationRun?
    let runCurrent: (UUID) -> Bool
    let recheck: (ProjectAuditRequest, ProjectHealthHistory.Finding?) -> Void
    let handoff: (ProjectAuditRequest, ProjectHealthHandoff) -> Void
    let feature: (ProjectHealthJourney?) -> Void

    @State private var expanded = false
    @State private var clearing = false
    @State private var selection: CheckSelection?
    @State private var detail: ReviewRequirementEvidence.Case?
    @State private var resolution: ResolutionSelection?
    @State private var resolutionError: String?

    var body: some View {
        DisclosureGroup("Audit History and Reminders", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                Picker(
                    "Reminder",
                    selection: Binding(
                        get: { controller.history.cadence },
                        set: {
                            controller.setCadence($0, current: current)
                        })
                ) {
                    Text("Disabled").tag(nil as ProjectHealthHistory.Cadence?)
                    ForEach(ProjectHealthHistory.Cadence.allCases) { cadence in
                        Text(cadence.title).tag(Optional(cadence))
                    }
                }
                if let last = controller.history.lastCheck {
                    Text("Last verified audit \(last.formatted())").font(.caption)
                } else {
                    Text("No verified audit retained").font(.caption)
                }
                if controller.reminderDue {
                    HStack {
                        Text("A recheck is due")
                        Button("Snooze 1 Day") { controller.snooze(current: current) }
                    }.font(.caption)
                } else if let next = controller.history.nextReminder {
                    Text("Next reminder \(next.formatted())").font(.caption)
                }
                ViewThatFits {
                    HStack { controls }
                    VStack(alignment: .leading) { controls }
                }
                if controller.comparison != nil
                    || controller.history.scopes.contains(where: { $0.checkout == LibraryCheckout(checkout).directory })
                {
                    history
                }
            }
            .padding(.top, 6)
        }
        .onAppear { expanded = controller.reminderDue || controller.comparison != nil }
        .onChange(of: controller.reminderDue) { _, due in if due { expanded = true } }
        .onChange(of: controller.comparison?.scope.updated) { if controller.comparison != nil { expanded = true } }
        .confirmationDialog("Clear local audit and check comparison history for this profile?", isPresented: $clearing)
        {
            Button("Clear History", role: .destructive) { controller.clearHistory(current: current) }
        } message: {
            Text("Dismissal reasons and the reminder schedule are stored separately.")
        }
        .sheet(item: $selection) { selected in
            ProjectHealthCheckPicker(run: selected.run, current: { current() && runCurrent(selected.run.id) }) {
                journey, candidate in
                selection = nil
                Task {
                    let active = { current() && runCurrent(selected.run.id) }
                    guard let request = await controller.prepareRecheck(selected.scope, current: active) else { return }
                    await controller.linkCheck(
                        candidate, journey: journey, run: selected.run, finding: selected.finding,
                        request: request, current: active)
                }
            }
        }
        .sheet(item: $resolution) { selection in
            reviewResolution(selection)
        }
        .sheet(item: $detail) { evidence in
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Observed Check Evidence").font(.headline)
                    Spacer()
                    Button("Close") { detail = nil }.keyboardShortcut(.cancelAction)
                }
                Text(verbatim: evidence.label + " · " + evidence.test.outcome.rawValue)
                Text(verbatim: evidence.command.name + " · " + evidence.report.id + " · Case \(evidence.id.test + 1)")
                ScrollView { VerificationJUnitResults(report: evidence.report.parsed) }
            }
            .padding(20).frame(width: 580, height: 380)
        }
    }

    @ViewBuilder private var controls: some View {
        if let previous = controller.previousScope {
            Button("Recheck Previous Scope") { prepare(previous, finding: nil) }
                .help(previous.name)
                .disabled(controller.busy)
        }
        Button("Recheck Feature…") { feature(nil) }
        Button("Clear History…") { clearing = true }.disabled(controller.history.scopes.isEmpty || controller.busy)
    }

    private var history: some View {
        let comparison = controller.comparison
        let scopes = controller.history.scopes.filter { scope in
            scope.checkout == LibraryCheckout(checkout).directory
        }
        return ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let comparison {
                    Text(verbatim: "Latest comparison · " + comparison.scope.name).font(.subheadline.bold())
                    if comparison.findings.isEmpty { Text("No comparable findings for this recheck.").font(.caption) }
                    rows(comparison.findings, scope: comparison.scope)
                }
                ForEach(scopes.indices, id: \.self) { index in
                    let scope = scopes[index]
                    DisclosureGroup {
                        Button("Recheck Scope") { prepare(scope, finding: nil) }.disabled(controller.busy)
                        rows(scope.findings, scope: scope)
                    } label: {
                        Text(verbatim: "Saved scope \(scope.name) · \(scope.updated.formatted())").font(.caption)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 260)
    }

    private func rows(_ findings: [ProjectHealthHistory.Finding], scope: ProjectHealthHistory.Scope) -> some View {
        ForEach(findings) { finding in
            DisclosureGroup {
                evidence(finding.latest, label: "Latest finding evidence")
                if let prior = finding.prior { evidence(prior, label: "Earlier finding evidence") }
                if let resolved = finding.resolution { evidence(resolved, label: "Resolution evidence") }
                if let resolved = finding.earlierResolution { evidence(resolved, label: "Earlier resolution evidence") }
                if let reason = controller.dismissed[finding.id],
                    controller.request.map({ Data($0.scope.utf8) == scope.path }) == true
                {
                    Text(verbatim: "Dismissed in active report: " + reason).font(.caption)
                }
                checks(finding)
                ViewThatFits {
                    HStack { findingActions(finding, scope: scope) }
                    VStack(alignment: .leading) { findingActions(finding, scope: scope) }
                }.disabled(controller.busy)
            } label: {
                Text(
                    verbatim: finding.status.rawValue + " · " + finding.id
                        + (finding.changed ? " · Changed evidence" : ""))
            }
        }
    }

    @ViewBuilder private func findingActions(_ finding: ProjectHealthHistory.Finding, scope: ProjectHealthHistory.Scope)
        -> some View
    {
        Button("Recheck Finding") { prepare(scope, finding: finding) }
        if let review = controller.resolutionReview(for: finding, in: scope) {
            Button("Review Resolution…") {
                resolutionError = nil
                resolution = .init(scope: scope, finding: finding, review: review)
            }
        }
        if finding.latest.fingerprint != nil, let run = observedRun,
            run.plan.source != nil, !run.plan.journeys.isEmpty
        {
            Button("Link Observed Check…") { selection = .init(scope: scope, finding: finding, run: run) }
        }
        if finding.latest.fingerprint != nil {
            Menu("Review Handoff") {
                ForEach(ProjectHealthHandoff.Skill.allCases, id: \.rawValue) { skill in
                    Button(skill.rawValue) {
                        Task {
                            guard let request = await controller.prepareRecheck(scope, current: current) else { return }
                            handoff(request, .init(skill: skill, finding: finding))
                        }
                    }
                }
            }
        }
    }

    private func reviewResolution(_ selection: ResolutionSelection) -> some View {
        let coverage = selection.review.coverage
        return VStack(alignment: .leading, spacing: 12) {
            Text("Review Finding Resolution").font(.headline)
            Text(verbatim: selection.finding.id).font(.subheadline.monospaced())
            Text("Confirm only if the cited coverage shows that this specific finding is resolved.")
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Text(coverage.area.title).bold()
                    Text(verbatim: coverage.summary)
                    ForEach(Array(coverage.evidence.enumerated()), id: \.offset) { _, citation in
                        Text(verbatim: citation.label).monospaced()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            if let resolutionError { Text(verbatim: resolutionError).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { resolution = nil }.keyboardShortcut(.cancelAction)
                Button("Confirm Resolution") {
                    Task {
                        if await controller.confirmResolution(
                            selection.finding, in: selection.scope, review: selection.review,
                            current: { current() && resolution?.id == selection.id })
                        {
                            resolution = nil
                        } else if resolution?.id == selection.id {
                            resolutionError =
                                controller.message ?? "The report or finding changed. Reopen the comparison."
                        }
                    }
                }.disabled(controller.busy || !current())
            }
        }.padding(20).frame(width: 560, height: 360)
    }

    private func prepare(_ scope: ProjectHealthHistory.Scope, finding: ProjectHealthHistory.Finding?) {
        Task {
            guard let request = await controller.prepareRecheck(scope, current: current) else { return }
            recheck(request, finding)
        }
    }

    private func evidence(_ evidence: ProjectHealthHistory.Evidence, label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(
                verbatim: label + " · " + evidence.date.formatted() + " · "
                    + (evidence.revision ?? "revision unverified"))
            ForEach(Array(evidence.citations.enumerated()), id: \.offset) { _, citation in
                Text(verbatim: citation.label).monospaced()
            }
        }.font(.caption).textSelection(.enabled)
    }

    @ViewBuilder private func checks(_ finding: ProjectHealthHistory.Finding) -> some View {
        ForEach(finding.checks) { reference in
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: "\(reference.journey.id) · \(reference.check) · Test \(reference.outcome.rawValue)")
                Text(verbatim: "Observed \(reference.date.formatted()) · Run \(reference.run)")
                    .textSelection(.enabled)
                if finding.checks.contains(where: reference.follows) {
                    Text("Linked test passed after an earlier failure. Journey outcome remains unverified.")
                }
                HStack {
                    Button("Recheck Journey") { feature(reference.journey) }
                    if let run = observedRun, run.id == reference.run {
                        Button("Inspect Test Result") {
                            guard current(), runCurrent(run.id) else { return }
                            detail = ReviewRequirementEvidence.cases(in: run).first {
                                $0.id.invocation == reference.invocation && $0.id.reportIndex == reference.reportIndex
                                    && $0.id.test == reference.caseIndex
                            }
                        }
                    }
                }
            }.font(.caption)
        }
    }
}

private struct ProjectHealthCheckPicker: View {
    let run: VerificationRun
    let current: () -> Bool
    let select: (ProjectHealthJourney, ReviewRequirementEvidence.Case) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Link Observed Check").font(.headline)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("Choose the exact test case and journey. The association records a test outcome.")
            TextField("Filter test cases", text: $search)
            ScrollView {
                let cases = ReviewRequirementEvidence.cases(in: run).filter {
                    $0.verified && (search.isEmpty || $0.label.localizedStandardContains(search))
                }
                if cases.isEmpty { Text("No matching observed JUnit cases.") }
                if let source = run.plan.source {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(run.plan.journeys) { journey in
                            Text(verbatim: journey.id).bold()
                            ForEach(cases.filter { journey.checkNames.contains($0.command.name) }) { candidate in
                                Button {
                                    guard current() else { return }
                                    select(.init(source: source, journey: journey), candidate)
                                } label: {
                                    VStack(alignment: .leading) {
                                        Text(verbatim: candidate.label + " · " + candidate.test.outcome.rawValue)
                                        Text(
                                            verbatim: candidate.command.name + " · " + candidate.report.id
                                                + " · Invocation " + candidate.id.invocation.uuidString
                                                + " · Case \(candidate.id.test + 1)"
                                        ).font(.caption)
                                    }.multilineTextAlignment(.leading)
                                }.disabled(!current())
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }.padding(20).frame(width: 620, height: 440)
    }
}
