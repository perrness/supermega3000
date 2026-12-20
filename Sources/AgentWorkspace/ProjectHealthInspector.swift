import SwiftUI

struct ProjectHealthInspector: View {
    @Bindable var controller: ProjectHealthController
    let checkout: ReviewCheckout?
    let isCurrent: () -> Bool
    let prompt: (ProjectAuditRequest, ProjectAudit.Finding?) -> Void
    let improve: (ProjectImprovement, ProjectImprovement.Endpoint) -> Void
    let reaudit: (ProjectAuditRequest, ProjectAudit.Finding) -> Void
    let history: ProjectHealthHistoryView?
    let openProfile: () -> Void
    let review: () -> Void
    let pendingGitChange: Bool
    let close: () -> Void

    @ViewState private var scope = ""
    @ViewState private var importing = false
    @ViewState private var importingFocused = false
    @ViewState private var improving = false
    @ViewState private var reservations = ProjectImprovementReservations.shared
    @ViewState private var releasing = false
    @ViewState private var json = ""
    @ViewState private var dismissal: ProjectAudit.Finding?
    @ViewState private var reason = ""
    @FocusState private var scopeFocused: Bool
    @FocusState private var jsonFocused: Bool
    @FocusState private var reasonFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Project Health").font(.headline)
                Spacer()
                if controller.busy { ProgressView().controlSize(.small) }
                Button("Close Project Health", systemImage: "xmark", action: close).labelStyle(.iconOnly)
            }
            if let checkout {
                Text(verbatim: ReviewFile.display(checkout.path)).font(.caption).textSelection(.enabled)
                TextField("Subdirectory for next audit (optional)", text: $scope)
                    .accessibilityLabel("Repository-relative subdirectory").focused($scopeFocused)
                HStack {
                    Button("Prepare Audit") { prepare() }
                        .keyboardShortcut(.return, modifiers: [.command, .shift])
                    if controller.request != nil {
                        Button("Import JSON") {
                            json = ""
                            importingFocused = false
                            importing = true
                        }
                            .keyboardShortcut("i", modifiers: [.control, .command])
                    }
                    if controller.followUp != nil {
                        Button("Import Focused JSON") {
                            json = ""
                            importingFocused = true
                            importing = true
                        }
                    }
                    if controller.result != nil {
                        Button("Refresh", systemImage: "arrow.clockwise") {
                            Task { await controller.refresh(current: isCurrent) }
                        }.labelStyle(.iconOnly)
                    }
                }
                .disabled(controller.busy)
                if let request = controller.request {
                    Text(verbatim: "Active request scope \(ReviewFile.display(request.scope)) · HEAD \(request.checkout.revision ?? "unavailable")")
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let message = controller.message {
                    Text(verbatim: message).foregroundStyle(.red).textSelection(.enabled)
                }
                if let reservation = reservations.reservation(for: checkout) {
                    Text(verbatim: "Implementation reserved for \(reservation.finding)")
                    HStack {
                        Button("Review Checkout", action: review)
                        if reservation.inserted {
                            Button("Release Implementation…") { releasing = true }
                                .confirmationDialog("Release implementation reservation?", isPresented: $releasing) {
                                    Button("Release") {
                                        guard isCurrent() else { return }
                                        reservations.release(reservation, in: checkout)
                                    }
                                } message: {
                                    Text("Finish or cancel the request in the agent terminal before releasing. Release allows another implementation in this checkout.")
                                }
                        }
                    }
                }
                if let history { history.id(LibraryCheckout(checkout)) }
                if let result = controller.result { report(result) }
            } else {
                ContentUnavailableView("No Verified Checkout Selected", systemImage: "folder")
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .onAppear {
            scope = controller.request?.scope == "." ? "" : controller.request?.scope ?? ""
            scopeFocused = true
        }
        .onChange(of: checkout.map(LibraryCheckout.init)) {
            scope = ""
            importing = false
            dismissal = nil
            improving = false
            releasing = false
        }
        .sheet(isPresented: $importing) { importSheet }
        .sheet(item: $dismissal) { finding in
            VStack(alignment: .leading, spacing: 12) {
                Text("Dismiss Finding").font(.headline)
                Text(verbatim: finding.id)
                TextField("Reason", text: $reason).focused($reasonFocused).onSubmit { dismiss(finding) }
                HStack {
                    Spacer()
                    Button("Cancel") { dismissal = nil }.keyboardShortcut(.cancelAction)
                    Button("Dismiss") { dismiss(finding) }.keyboardShortcut(.defaultAction)
                        .disabled(reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20).frame(width: 440).task { reasonFocused = true }
        }
        .sheet(item: $controller.source) { source in
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(verbatim: source.citation.label).font(.headline)
                    Spacer()
                    Button("Close") { controller.source = nil }.keyboardShortcut(.cancelAction)
                }
                ScrollView([.horizontal, .vertical]) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(source.lines.enumerated()), id: \.offset) { offset, line in
                            let number = source.firstLine + offset
                            Text(verbatim: "\(number)  \(line)")
                                .font(.body.monospaced())
                                .background(number == source.citation.line ? Color.accentColor.opacity(0.22) : .clear)
                        }
                    }.textSelection(.enabled)
                }
            }
            .padding(20).frame(minWidth: 560, minHeight: 300)
        }
    }

    private var importSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(importingFocused ? "Import Focused Audit JSON" : "Import Project Audit JSON").font(.headline)
            TextEditor(text: $json).font(.body.monospaced()).accessibilityLabel("Project Audit JSON")
                .frame(height: 260).border(.quaternary).focused($jsonFocused)
            HStack {
                Spacer()
                Button("Cancel") { importing = false }.keyboardShortcut(.cancelAction)
                Button("Import") {
                    let bytes = Data(json.utf8)
                    importing = false
                    json = ""
                    let focused = importingFocused
                    Task { _ = await controller.importReport(bytes, focused: focused, current: isCurrent) }
                }.keyboardShortcut(.defaultAction).disabled(json.isEmpty)
            }
        }
        .padding(20).frame(width: 560).task { jsonFocused = true }
    }

    private func prepare() {
        Task {
            guard let request = await controller.prepare(scope, current: isCurrent) else { return }
            prompt(request, nil)
        }
    }

    private func dismiss(_ finding: ProjectAudit.Finding) {
        let reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty else { return }
        dismissal = nil
        Task { await controller.decide(reason, finding: finding, current: isCurrent) }
    }

    private func report(_ result: ProjectAuditResult) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(result.freshness.message).foregroundStyle(.secondary)
                if result.freshness == .unverified && !result.evidenceCovered {
                    Text("Some cited paths were outside the prepared working-tree snapshot.")
                        .foregroundStyle(.secondary)
                }
                if !result.report.findings.isEmpty {
                    DisclosureGroup("Improve Project", isExpanded: $improving) {
                        if let checkout {
                            ProjectImprovementView(controller: controller, checkout: checkout, isCurrent: isCurrent,
                                pendingGitChange: pendingGitChange, improve: improve, reaudit: reaudit,
                                openProfile: openProfile, review: review)
                        }
                    }
                }
                if result.report.findings.isEmpty {
                    Text(result.report.incomplete
                        ? "No findings returned. Inspection was incomplete."
                        : "No findings returned.").font(.headline)
                } else {
                    Text("Findings").font(.headline)
                    ForEach(result.report.areas) { coverage in
                        let findings = result.report.findings.filter { $0.area == coverage.area && controller.dismissed[$0.id] == nil }
                        if !findings.isEmpty {
                            Text(coverage.area.title).font(.subheadline.bold())
                            ForEach(findings) { finding in findingDetails(finding, verified: result.freshness == .verified) }
                        }
                    }
                    let dismissed = result.report.findings.filter { controller.dismissed[$0.id] != nil }
                    if !dismissed.isEmpty {
                        DisclosureGroup("Dismissed (\(dismissed.count))") {
                            ForEach(dismissed) { finding in findingDetails(finding, verified: result.freshness == .verified) }
                        }
                    }
                }
                Divider()
                Text("Coverage").font(.headline)
                ForEach(result.report.areas) { coverage in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(coverage.area.title) · \(coverage.status.rawValue)").bold()
                        Text(verbatim: coverage.summary)
                        citations(coverage.evidence, verified: result.freshness == .verified)
                    }
                }
                if !result.report.gaps.isEmpty || result.report.truncated {
                    Divider()
                    Text("Evidence Gaps").font(.headline)
                    if result.report.truncated { Text("The report was truncated at the producer’s limits.") }
                    ForEach(Array(result.report.gaps.enumerated()), id: \.offset) { _, gap in
                        Text(verbatim: "\(gap.area?.title ?? "Checkout"): \(gap.reason)")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func findingDetails(_ finding: ProjectAudit.Finding, verified: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: "\(finding.priority.rawValue.capitalized) · \(finding.id)").bold()
            Text(verbatim: "Impact: \(finding.impact)")
            Text(verbatim: "Proposed action: \(finding.remedy)")
            Text(verbatim: "Effort: \(finding.effort.rawValue)")
            Text(verbatim: "Verification: \(finding.acceptanceCheck)")
            citations(finding.evidence, verified: verified)
            if let dismissed = controller.dismissed[finding.id] {
                Text(verbatim: "Dismissed: \(dismissed)")
                Button("Restore") { Task { await controller.decide(nil, finding: finding, current: isCurrent) } }
                    .disabled(!verified || controller.busy)
            } else {
                HStack {
                    Button("Investigate") {
                        guard let request = controller.request else { return }
                        Task {
                            if await controller.checkPrompt(request, finding: true, current: isCurrent) {
                                prompt(request, finding)
                            }
                        }
                    }
                    Button("Recheck") {
                        guard let previous = controller.request else { return }
                        Task {
                            if let request = await controller.prepare(previous.scope, current: isCurrent) {
                                reaudit(request, finding)
                            }
                        }
                    }
                    Button("Dismiss…") {
                        reason = ""
                        dismissal = finding
                    }
                    if improving, let request = controller.request {
                        let included = controller.improvements.items.contains { $0.id == finding.id }
                        Button(included ? "Exclude" : "Select") {
                            if included {
                                controller.improvements.exclude(finding.id)
                            } else {
                                controller.improvements.include(finding, from: request)
                            }
                        }
                    }
                }.disabled(!verified || controller.busy)
            }
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
    }

    private func citations(_ evidence: [ProjectAudit.Evidence], verified: Bool) -> some View {
        ForEach(Array(evidence.enumerated()), id: \.offset) { _, citation in
            Button { Task { await controller.open(citation, current: isCurrent) } } label: {
                Text(verbatim: citation.label).font(.callout.monospaced())
            }
            .buttonStyle(.link).disabled(!verified || controller.busy)
        }
    }
}
