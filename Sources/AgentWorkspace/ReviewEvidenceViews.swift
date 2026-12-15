import SwiftUI
import UniformTypeIdentifiers

struct ReviewTestsView: View {
    let controller: ReviewController
    let visit: UUID
    let draft: ReviewDraft

    var body: some View {
        Text("Test reports").font(.headline)
        Text("Import one local JUnit XML file (UTF-8, up to 1 MiB). The app does not run tests.")
            .font(.callout)
        HStack {
            Button("Import XML...", systemImage: "doc.badge.plus") { chooseReport() }
            if controller.report != nil || controller.reportProblem != nil {
                Button("Clear Report") { Task { await controller.importReport(nil, visit: visit) } }
                    .help("Forget this temporary import. Does not delete the file.")
            }
        }
        if let problem = controller.reportProblem { ReviewWarning(problem) }
        if let report = controller.report {
            results(report)
        } else if controller.reportProblem == nil {
            Text("Not run here · No report imported").foregroundStyle(.secondary)
        }
        Text("Reports are temporary. Import again after leaving Review. The tested checkout is unknown.")
            .font(.caption).foregroundStyle(.secondary)
        Divider()
        Text("Manual verification notes").font(.headline)
        Text(
            "Record commands, tested work, failures and checks still needed. These are your notes, not parsed results. "
                + "Editing them retires current assessments."
        ).font(.callout)
        WorkflowTextView(label: "Manual verification notes", text: draft.notes) {
            controller.edit(.notes, text: $0, visit: visit)
        }
        .frame(height: 140)
    }

    @ViewBuilder private func results(_ report: ReviewReport) -> some View {
        let results = report.results
        let counts = results.counts
        let stale = controller.reportProblem != nil || controller.stale != nil
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: (stale ? "Earlier import · " : "Report · ") + results.outcome).font(.headline)
                Text(
                    "\(counts.tests) cases · \(counts.failures) failed · \(counts.errors) errors · \(counts.skipped) skipped"
                ).monospacedDigit()
                if results.uncertain {
                    ReviewWarning("Partial: check totals and suite metadata. Showing observed cases only.")
                }
                Text("Tested revision, local edits and run coverage: unknown.").bold()
                Text(verbatim: ReviewFile.display(report.url.path)).textSelection(.enabled)
                Text("Imported \(report.imported.formatted())")
                DisclosureGroup("Source and reported timing") {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: "XML SHA-256: " + report.digest)
                        Text(verbatim: "At import, not run: " + report.snapshot)
                        Text("Suites · timestamp / seconds when supplied")
                        ForEach(results.suites.indices, id: \.self) { index in
                            Text(verbatim: results.suites[index])
                        }
                    }
                    .font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                let exceptions = counts.failures + counts.errors + counts.skipped
                if !results.exceptions.isEmpty {
                    Divider()
                    Text("Failures, errors and skips").fontWeight(.medium)
                    caseList(results.exceptions, total: exceptions)
                }
                if !results.unmarked.isEmpty {
                    DisclosureGroup("Cases without a failure, error or skip") {
                        caseList(results.unmarked, total: counts.tests - exceptions)
                    }
                }
            }
            .font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(6)
        }
    }

    private func caseList(_ entries: [String], total: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(entries.indices, id: \.self) { index in
                Text(verbatim: entries[index]).textSelection(.enabled)
            }
            if total > entries.count { Text("Showing \(entries.count) of \(total) entries. More details omitted.") }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chooseReport() {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.xml]
        panel.resolvesAliases = false
        panel.prompt = "Import Report"
        panel.beginSheetModal(for: window) { result in
            if result == .OK, let url = panel.url {
                Task { await controller.importReport(url, visit: visit) }
            }
        }
    }
}

struct ReviewCriteriaView: View {
    let controller: ReviewController
    let visit: UUID
    let draft: ReviewDraft
    @ViewState private var removing: String?

    var body: some View {
        Text("Developer assessment").font(.headline)
        Text("Enter evidence or a remaining check, then assess. This never approves a plan or advances a workflow.")
            .font(.callout)
        Button("Add Local Criterion", systemImage: "plus") { controller.addCriterion(visit: visit) }
        ForEach(draft.localCriteria) { item in criterion(item) }
        if controller.task?.isJira == true {
            Divider()
            Text("Jira context").font(.headline)
            if let issue = controller.issue, let details = issue.details {
                if let description = issue.description {
                    DisclosureGroup("Description · check for inline criteria") {
                        WorkflowTextView(label: "Jira description", text: description).frame(height: 150)
                    }
                } else if details.description?.value != nil {
                    ReviewWarning("Long or unsupported description omitted. Check Issue Details.")
                }
                if let problem = issue.criteriaProblem {
                    ReviewWarning(problem)
                } else if issue.criteria.isEmpty {
                    Text(verbatim: issue.field.explanation).foregroundStyle(.secondary)
                } else {
                    Text("Mapped field, by line. Add a local criterion for other checks.").font(.caption)
                    ForEach(issue.criteria) { item in criterion(item) }
                }
            } else {
                Text("Issue details unavailable. Check Issue Details or add local criteria.").foregroundStyle(
                    .secondary)
            }
        }
        Divider()
        Text("Workflow evidence").font(.headline)
        workflowPicker
        if let selected = controller.workflow {
            ReviewWorkflowView(workflow: selected)
            ForEach(selected.criteria) { item in criterion(item) }
        }
        let active = Set(controller.criteria.map(\.id))
        let inactive = draft.assessments.filter { !active.contains($0.id) }
        if !inactive.isEmpty {
            DisclosureGroup("Earlier or unavailable criteria (\(inactive.count))") {
                ForEach(inactive) { entry in ReviewHistory(entry: entry) }
            }
        }
    }

    @ViewBuilder private var workflowPicker: some View {
        Text("Choose a saved run and its active attempts. Retired versions remain in Workflow → History.")
            .font(.callout).foregroundStyle(.secondary)
        if let problem = controller.versionProblem { ReviewWarning(problem) }
        if let problem = controller.workflowProblem { ReviewWarning(problem) }
        if controller.versions.isEmpty {
            Text("No saved versions available.").foregroundStyle(.secondary)
        } else {
            Menu("Choose Saved Version") {
                ForEach(controller.versions) { version in
                    Button {
                        Task { await controller.selectWorkflow(version, visit: visit) }
                    } label: {
                        Text(verbatim: version.label)
                    }
                }
            }
            .fixedSize()
        }
        if controller.workflow != nil || controller.workflowProblem != nil {
            Button("Continue Without Workflow") {
                Task { await controller.selectWorkflow(nil, visit: visit) }
            }
        }
    }

    private func criterion(_ item: ReviewCriterion) -> some View {
        let entry = draft.assessment(item)
        let decision = entry.effective(in: controller.scope)
        return GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(verbatim: item.label).font(.caption.bold())
                    Spacer()
                    if item.source == .local {
                        Button("Remove...", role: .destructive) { removing = item.id }
                            .controlSize(.small)
                            .confirmationDialog(
                                "Remove this local criterion and its notes?",
                                isPresented: Binding(get: { removing == item.id }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible
                            ) {
                                Button("Remove Criterion", role: .destructive) {
                                    controller.removeCriterion(item.id, visit: visit)
                                }
                            }
                    }
                }
                if item.source == .local {
                    WorkflowTextView(label: "Local criterion", text: item.text) {
                        controller.edit(.local(item.id), text: $0, visit: visit)
                    }
                    .frame(height: 62)
                } else {
                    Text(verbatim: item.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                Text("Evidence or remaining check").font(.caption)
                WorkflowTextView(label: "Evidence or remaining check", text: entry.note) {
                    controller.edit(.note(item), text: $0, visit: visit)
                }
                .frame(height: 72)
                if entry.decision != .unverified && decision == .unverified {
                    ReviewHistory(entry: entry, showNote: false)
                }
                HStack {
                    Text(decision.rawValue).bold()
                    Spacer()
                    Menu("Assess") {
                        ForEach(ReviewAssessment.Decision.allCases, id: \.self) { choice in
                            Button(choice.rawValue) {
                                Task { await controller.assess(item, as: choice, visit: visit) }
                            }
                        }
                    }
                    .fixedSize()
                    .disabled(
                        controller.scope == nil || entry.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(6)
        }
    }
}

struct ReviewHistory: View {
    let entry: ReviewAssessment
    var showNote = true

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: "Previous \(entry.source.rawValue): \(entry.decision.rawValue) · no longer current")
                .font(.caption.bold())
            if let date = entry.assessed { Text(date.formatted()).font(.caption) }
            if let scope = entry.scope {
                Text(verbatim: "Snapshot \(scope.snapshot.prefix(12))").font(.caption.monospaced())
                if let attempt = scope.attempt { Text("Attempt \(attempt.uuidString.prefix(8))") }
                if let report = scope.report { Text("XML \(report.prefix(12))") }
            }
            if showNote {
                if !entry.localText.isEmpty { Text(verbatim: entry.localText) }
                Text(verbatim: entry.note)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
        .textSelection(.enabled).foregroundStyle(.secondary)
    }
}

private struct ReviewWorkflowView: View {
    let workflow: ReviewWorkflow

    var body: some View {
        Text(verbatim: workflow.version.label).font(.callout.bold()).textSelection(.enabled)
        Text("Saved files only. A matching hash or an agent's claim does not prove a test ran.")
            .font(.caption).foregroundStyle(.secondary)
        if let missing = workflow.run.unavailable {
            ReviewWarning("Missing or changed result in \(missing.label). Decisions depending on it cannot be used.")
        } else if let remaining = workflow.run.outstanding {
            Text(verbatim: "Workflow: " + remaining).font(.callout)
        }
        DisclosureGroup("Version details") {
            Text(verbatim: "Run \(workflow.run.id)\nRevision \(workflow.version.revision)")
                .font(.caption.monospaced()).textSelection(.enabled)
        }
        ForEach(Array(workflow.attempts.enumerated()), id: \.element.id) { index, attempt in
            let stage = workflow.run.definition.stages[index]
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: "\(attempt.label) · \(attempt.decision)").font(.callout.bold())
                    .help(attempt.id.uuidString)
                ForEach(stage.inputs, id: \.self) { name in
                    if let input = attempt.inputs[name] {
                        let producer = input.attempt.uuidString.prefix(8)
                        let source = input.digest.map { "\(name).md · \($0.prefix(10))" } ?? "\(name) · Chat only"
                        Text(verbatim: "Input from \(producer) · \(source)")
                            .font(.caption).textSelection(.enabled)
                    }
                }
                ForEach(stage.outputs, id: \.self) { name in
                    let status = workflow.run.fileStatuses[name] ?? .empty
                    if status == .chatOnly {
                        Text(verbatim: "\(name) · Chat only, no saved result").foregroundStyle(.secondary)
                    } else if let text = attempt.result(name), status != .empty {
                        DisclosureGroup("\(name).md · \(status.rawValue)") {
                            if let artifact = attempt.artifacts[name] {
                                Text(verbatim: "\(attempt.id)\nSHA-256 \(artifact.digest)")
                                    .font(.caption.monospaced()).textSelection(.enabled)
                            } else {
                                Text("Saved draft · not submitted").font(.caption)
                            }
                            WorkflowTextView(label: "Saved \(name).md", text: text).frame(height: 190)
                        }
                    } else {
                        Text(verbatim: "\(name).md · \(status.rawValue)").foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
