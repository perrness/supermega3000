import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class ProjectHealthPresentation {
    enum Expansion: Hashable {
        case history, improvement, dismissed, setup, coverage
        case scope(ProjectHealthHistory.Scope.ID)
        case finding(ProjectHealthHistory.Scope.ID, String, comparison: Bool)
        case details(String, String)
    }

    enum Anchor: Hashable {
        case heading, improvement, dismissed, setup, coverage, focused
        case finding(String), scope(ProjectHealthHistory.Scope.ID), savedFinding(ProjectHealthHistory.Scope.ID, String)
    }

    private var expanded: [Expansion: Bool] = [:]
    var historyAnchor: Anchor?
    var reportAnchor: Anchor?

    func isExpanded(_ section: Expansion) -> Bool { expanded[section] == true }

    func openHistoryByDefault() {
        if expanded[.history] == nil { expanded[.history] = true }
    }

    func expansion(_ section: Expansion, current: @escaping () -> Bool) -> Binding<Bool> {
        Binding(get: { self.isExpanded(section) }, set: { if current() { self.expanded[section] = $0 } })
    }

    func scroll(_ anchor: ReferenceWritableKeyPath<ProjectHealthPresentation, Anchor?>, current: @escaping () -> Bool)
        -> Binding<Anchor?>
    {
        Binding(
            get: { self[keyPath: anchor] },
            set: { value in
                if current(), let value { self[keyPath: anchor] = value }
            })
    }
}

struct ProjectHealthInspector: View {
    let controller: ProjectHealthController
    let presentation: ProjectHealthPresentation
    let checkout: ReviewCheckout?
    let isCurrent: () -> Bool
    let prompt: (ProjectAuditRequest, ProjectAudit.Finding?) -> Void
    let fix: (ProjectAudit.Finding) -> Void
    let reaudit: (ProjectAuditRequest, ProjectAudit.Finding) -> Void
    let history: ProjectHealthHistoryView?
    let openProfile: () -> Void
    let review: () -> Void
    let pendingGitChange: Bool
    let close: () -> Void

    @ViewState private var scope = ""
    @ViewState private var importTarget: ProjectAuditImportTarget?
    @ViewState private var reservations = ProjectImprovementReservations.shared
    @ViewState private var releasing = false
    @ViewState private var dismissal: ProjectAudit.Finding?
    @ViewState private var reason = ""
    @FocusState private var scopeFocused: Bool
    @FocusState private var reasonFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Project Health").font(.headline)
                Spacer()
                if controller.busy { ProgressView().controlSize(.small) }
                Button("Close Project Health", systemImage: "xmark", action: close).labelStyle(.iconOnly)
            }
            if let checkout {
                HStack {
                    Text(verbatim: checkout.name).lineLimit(1).help(checkout.path)
                    Spacer()
                    if let freshness = controller.result?.freshness ?? controller.followUpResult?.freshness {
                        Text(freshness == .verified ? "Verified" : freshness == .stale ? "Stale" : "Unverified")
                            .help(freshness.message)
                    }
                }.font(.caption).foregroundStyle(.secondary)
                importControls
                if let message = controller.message {
                    Text(verbatim: message).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
                if let reservation = reservations.reservation(for: checkout) { reserved(reservation, in: checkout) }
                report
                if let history { history }
            } else {
                ContentUnavailableView("No Verified Checkout Selected", systemImage: "folder")
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .onAppear {
            scope = controller.request?.scope == "." ? "" : controller.request?.scope ?? ""
            if controller.request == nil { scopeFocused = true }
        }
        .sheet(item: $importTarget) { target in
            ProjectAuditImportSheet(
                target: target, presented: $importTarget, controller: controller, isCurrent: isCurrent)
        }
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
        .sheet(item: Binding(get: { controller.source }, set: { if isCurrent() { controller.source = $0 } })) {
            source in
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(verbatim: source.citation.label).font(.headline)
                    Spacer()
                    Button("Close") { if isCurrent() { controller.source = nil } }.keyboardShortcut(.cancelAction)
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
            }.padding(20).frame(minWidth: 560, minHeight: 300)
        }
    }

    private func reserved(_ reservation: ProjectImprovementReservations.Reservation, in checkout: ReviewCheckout)
        -> some View
    {
        VStack(alignment: .leading, spacing: 4) {
            if reservation.inserted {
                Text(verbatim: "Fix reserved · \(reservation.finding)").font(.caption.bold())
                Text("The prompt was inserted in the original agent chat.").font(.caption)
            } else {
                Text(verbatim: "Preparing fix · \(reservation.finding)").font(.caption.bold())
            }
            ViewThatFits {
                HStack { reservationActions(reservation, in: checkout) }
                VStack(alignment: .leading) { reservationActions(reservation, in: checkout) }
            }
        }
        .confirmationDialog("Release the fix reservation?", isPresented: $releasing) {
            Button("Release") {
                if isCurrent() { reservations.release(reservation, in: checkout) }
            }
        } message: {
            Text(
                "If the request is still active, finish or cancel it in the original agent chat before releasing this checkout."
            )
        }
    }

    @ViewBuilder private func reservationActions(
        _ reservation: ProjectImprovementReservations.Reservation, in checkout: ReviewCheckout
    ) -> some View {
        Button("Review Checkout", action: review)
        if reservation.inserted { Button("Release…") { releasing = true } }
    }

    private var report: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if let result = controller.result, let request = controller.request {
                    let open = result.report.findings.filter { controller.dismissed[$0.id] == nil }
                    let dismissed = result.report.findings.filter { controller.dismissed[$0.id] != nil }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(open.count) open findings").font(.subheadline.bold())
                        if result.freshness != .verified { Text(result.freshness.message).font(.caption) }
                        if result.report.incomplete { Text("Inspection was incomplete.").font(.caption) }
                    }.id(ProjectHealthPresentation.Anchor.heading)
                    if pendingGitChange {
                        Text("Open and audit the destination checkout before starting a fix.").font(.caption)
                    }
                    ForEach(open) { finding in
                        findingRow(finding, request: request, verified: result.freshness == .verified)
                            .id(ProjectHealthPresentation.Anchor.finding(finding.id))
                    }
                    if !dismissed.isEmpty {
                        DisclosureGroup(
                            "Dismissed (\(dismissed.count))",
                            isExpanded: presentation.expansion(.dismissed, current: isCurrent)
                        ) {
                            ForEach(dismissed) { finding in
                                findingRow(finding, request: request, verified: result.freshness == .verified)
                            }
                        }.id(ProjectHealthPresentation.Anchor.dismissed)
                    }
                    DisclosureGroup(
                        "Checklist (\(controller.improvements.ids.count))",
                        isExpanded: presentation.expansion(.improvement, current: isCurrent)
                    ) {
                        ProjectImprovementView(controller: controller, isCurrent: isCurrent, openProfile: openProfile)
                    }.id(ProjectHealthPresentation.Anchor.improvement)
                    coverage(result).id(ProjectHealthPresentation.Anchor.coverage)
                }
                if let followUp = controller.followUp {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: "Focused audit · \(followUp.finding)").font(.subheadline.bold())
                        if let result = controller.followUpResult {
                            Text(result.freshness.message).font(.caption)
                            Text(verbatim: result.report.focusedSummary)
                            if result.report.incomplete && !result.report.findings.isEmpty {
                                Text("Inspection was incomplete.").font(.caption)
                            }
                            reportGaps(result.report)
                        }
                    }.id(ProjectHealthPresentation.Anchor.focused)
                }
                if let checkout {
                    if controller.request == nil {
                        auditSetup(for: checkout)
                    } else {
                        DisclosureGroup("Audit Setup", isExpanded: presentation.expansion(.setup, current: isCurrent)) {
                            auditSetup(for: checkout)
                        }.id(ProjectHealthPresentation.Anchor.setup)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).scrollTargetLayout()
        }.scrollPosition(id: presentation.scroll(\.reportAnchor, current: isCurrent))
    }

    private func auditSetup(for checkout: ReviewCheckout) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: ReviewFile.display(checkout.path)).font(.caption).textSelection(.enabled)
            if let request = controller.request {
                Text(
                    verbatim:
                        "Scope \(ReviewFile.display(request.scope)) · HEAD \(request.checkout.revision ?? "unavailable")"
                )
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            TextField("Subdirectory (optional)", text: $scope)
                .accessibilityLabel("Repository-relative subdirectory").focused($scopeFocused)
            Button("Prepare Audit") { prepare() }.keyboardShortcut(.return, modifiers: [.command, .shift])
        }.disabled(controller.busy)
    }

    private var importControls: some View {
        ViewThatFits {
            HStack { imports }
            VStack(alignment: .leading, spacing: 6) { imports }
        }.disabled(controller.busy)
    }

    @ViewBuilder private var imports: some View {
        if let request = controller.request {
            Button("Import JSON") { importTarget = .init(request: request, focused: false) }
                .keyboardShortcut("i", modifiers: [.control, .command])
        }
        if let followUp = controller.followUp {
            Button("Import Focused JSON") { importTarget = .init(request: followUp.request, focused: true) }
        }
        if controller.result != nil || controller.followUpResult != nil {
            Button("Refresh", systemImage: "arrow.clockwise") {
                Task { await controller.refresh(current: isCurrent) }
            }.labelStyle(.iconOnly)
        }
    }

    private func prepare() {
        Task {
            guard let request = await controller.prepare(scope, current: isCurrent) else { return }
            prompt(request, nil)
        }
    }

    private func dismiss(_ finding: ProjectAudit.Finding) {
        let reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty, let request = controller.request,
            controller.isCurrentFinding(finding, request: request)
        else { return }
        dismissal = nil
        Task { await controller.decide(reason, finding: finding, current: isCurrent) }
    }

    private func findingRow(_ finding: ProjectAudit.Finding, request: ProjectAuditRequest, verified: Bool) -> some View
    {
        let available = verified && !controller.busy
        let included = controller.improvements.ids.contains(finding.id)
        let canFix = available && !pendingGitChange && checkout.map { reservations.reservation(for: $0) == nil } == true
        let sameFinding = {
            isCurrent() && controller.request?.id == request.id
                && controller.result?.report.findings.contains(finding) == true
        }
        let current = { sameFinding() && controller.isCurrentFinding(finding, request: request) }
        return VStack(alignment: .leading, spacing: 6) {
            let heading = finding.id.split(separator: ".").last.map(String.init) ?? finding.id
            Text(verbatim: heading.replacingOccurrences(of: "-", with: " ").capitalized).font(.subheadline.bold())
            Text("\(finding.priority.rawValue.capitalized) · \(finding.area.title)")
                .font(.caption).foregroundStyle(.secondary)
            Text(verbatim: finding.impact).font(.callout).fixedSize(horizontal: false, vertical: true)
            if let dismissed = controller.dismissed[finding.id] {
                Text(verbatim: dismissed).font(.caption).foregroundStyle(.secondary)
                Button("Restore") { Task { await controller.decide(nil, finding: finding, current: isCurrent) } }
                    .disabled(!available)
            } else {
                HStack {
                    Button("Fix with Agent") { fix(finding) }.buttonStyle(.borderedProminent).disabled(!canFix)
                    Menu("More", systemImage: "ellipsis.circle") {
                        Button("Investigate") { if current() { prompt(request, finding) } }.disabled(!available)
                        Button(included ? "Remove from Checklist" : "Add to Checklist") {
                            guard current() else { return }
                            if included {
                                controller.improvements.exclude(finding.id)
                            } else {
                                controller.improvements.include(finding.id)
                            }
                        }.disabled(!available)
                        Button("Recheck Finding") {
                            Task {
                                if let draft = await controller.prepare(request.scope, current: sameFinding) {
                                    reaudit(draft, finding)
                                }
                            }
                        }
                        Button("Dismiss…") {
                            guard current() else { return }
                            reason = ""
                            dismissal = finding
                        }.disabled(!available)
                    }.menuStyle(.borderlessButton).fixedSize().disabled(controller.busy)
                }
            }
            DisclosureGroup(
                "Details", isExpanded: presentation.expansion(.details(request.id, finding.id), current: isCurrent)
            ) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "\(finding.priority.rawValue.capitalized) · \(finding.id)").font(
                        .caption.monospaced())
                    Text(verbatim: finding.remedy)
                    Text(verbatim: "Verification · \(finding.acceptanceCheck)")
                    citations(finding.evidence, verified: verified)
                    if controller.dismissed[finding.id] == nil {
                        TextField(
                            "Optional notes for the agent",
                            text: Binding(
                                get: { controller.improvements.notes(for: finding.id) },
                                set: { if current() { controller.improvements.setNotes($0, for: finding.id) } }),
                            axis: .vertical
                        )
                        .lineLimit(1...4).disabled(!verified)
                    }
                }.font(.caption).padding(.top, 4)
            }
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
    }

    private func coverage(_ result: ProjectAuditResult) -> some View {
        DisclosureGroup("Coverage", isExpanded: presentation.expansion(.coverage, current: isCurrent)) {
            if result.freshness == .unverified && !result.evidenceCovered {
                Text("Some cited paths were outside the prepared working-tree snapshot.")
            }
            ForEach(result.report.areas) { coverage in
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(coverage.area.title) · \(coverage.status.rawValue)").bold()
                    Text(verbatim: coverage.summary)
                    citations(coverage.evidence, verified: result.freshness == .verified)
                }.font(.caption).padding(.vertical, 4)
            }
            reportGaps(result.report)
        }
    }

    @ViewBuilder private func reportGaps(_ report: ProjectAudit) -> some View {
        if report.truncated { Text("The report was truncated at the producer’s limits.").font(.caption) }
        ForEach(Array(report.gaps.enumerated()), id: \.offset) { _, gap in
            Text(verbatim: "\(gap.area?.title ?? "Checkout") · \(gap.reason)").font(.caption)
        }
    }

    private func citations(_ evidence: [ProjectAudit.Evidence], verified: Bool) -> some View {
        ForEach(Array(evidence.enumerated()), id: \.offset) { _, citation in
            Button {
                Task { await controller.open(citation, current: isCurrent) }
            } label: {
                Text(verbatim: citation.label).font(.caption.monospaced()).multilineTextAlignment(.leading)
            }.buttonStyle(.link).disabled(!verified || controller.busy)
        }
    }
}

struct ProjectAuditImportTarget: Identifiable {
    let id = UUID()
    let request: ProjectAuditRequest
    let focused: Bool

    @MainActor
    func matches(_ controller: ProjectHealthController) -> Bool {
        let active = focused ? controller.followUp?.request : controller.request
        return active?.id == request.id && active?.reportURL == request.reportURL
    }
}

private struct ProjectAuditImportSheet: View {
    let target: ProjectAuditImportTarget
    @Binding var presented: ProjectAuditImportTarget?
    let controller: ProjectHealthController
    let isCurrent: () -> Bool

    @ViewState private var json = ""
    @ViewState private var picking = false
    @ViewState private var importing = false
    @ViewState private var error: String?
    @FocusState private var jsonFocused: Bool

    private var current: Bool { presented?.id == target.id && isCurrent() && target.matches(controller) }
    private var canImport: Bool { current && !importing && !picking && !controller.busy }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(target.focused ? "Import Focused Audit JSON" : "Import Project Audit JSON").font(.headline)
            if let url = target.request.reportURL {
                Text(verbatim: url.path).font(.caption.monospaced()).textSelection(.enabled)
            }
            HStack {
                if let url = target.request.reportURL {
                    Button("Import Saved Report") { submit(file: url) }.buttonStyle(.borderedProminent)
                }
                Button("Choose JSON File…") { picking = true }
                if importing { ProgressView().controlSize(.small) }
            }
            .disabled(!canImport)
            Text("Or paste the report JSON")
            TextEditor(text: $json).font(.body.monospaced()).accessibilityLabel("Project Audit JSON")
                .frame(height: 260).border(.quaternary).focused($jsonFocused).disabled(importing || picking)
            if presented?.id == target.id {
                if !current {
                    Text("The active audit changed. Close this window and open Import JSON for the current audit.")
                        .foregroundStyle(.red)
                } else if let error {
                    Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled)
                }
            }
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction).disabled(picking)
                Button("Import Pasted JSON") { submit() }.keyboardShortcut(.defaultAction)
                    .disabled(!canImport || json.isEmpty)
            }
        }
        .padding(20).frame(width: 560)
        .interactiveDismissDisabled(importing || picking)
        .task { jsonFocused = true }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.json]) { result in
            guard current else { return }
            switch result {
            case .success(let url):
                picking = false
                submit(file: url)
            case .failure(let failure):
                let failure = failure as NSError
                if failure.domain != NSCocoaErrorDomain || failure.code != NSUserCancelledError {
                    error = failure.localizedDescription
                }
            }
        }
    }

    private func close() {
        if presented?.id == target.id { presented = nil }
    }

    private func submit(file: URL? = nil) {
        guard canImport else { return }
        importing = true
        error = nil
        let pasted = file == nil ? Data(json.utf8) : Data()
        Task {
            defer { importing = false }
            do {
                let bytes: Data
                if let file {
                    let saved = file == target.request.reportURL
                    bytes = try await Task.detached(priority: .utility) {
                        try ProjectAuditReportFile.read(file, saved: saved)
                    }.value
                } else {
                    bytes = pasted
                }
                guard current else { return }
                guard !controller.busy else {
                    error = "Project Health is busy. Try importing again."
                    return
                }
                let imported = await controller.importReport(bytes, focused: target.focused, current: { current })
                guard current else { return }
                if imported {
                    close()
                } else {
                    error = controller.message ?? "The report could not be imported. Check the JSON and try again."
                }
            } catch {
                if current { self.error = error.localizedDescription }
            }
        }
    }
}
