import SwiftUI

struct ReviewDraftView: View {
    let controller: ReviewController
    let visit: UUID
    let draft: ReviewDraft
    let snapshot: ReviewSnapshot
    @ViewState private var reset = false

    var body: some View {
        Text("Local pull request text").font(.headline)
        Text("Review the exact text before copying. Changes to evidence never rewrite your draft.")
            .font(.callout)
        gaps
        if let preview = controller.preview, preview.scope == controller.scope {
            Text("Exact preview · title").font(.headline)
            WorkflowTextView(label: "Title preview", text: preview.title).frame(height: 54)
            Button("Copy Title", systemImage: "doc.on.doc") {
                Task { await controller.copy(title: true, previewID: preview.id, visit: visit) }
            }
            Text("Description · Markdown source").font(.headline)
            WorkflowTextView(label: "Description preview", text: preview.body).frame(height: 260)
            HStack {
                Button("Copy Description", systemImage: "doc.on.doc") {
                    Task { await controller.copy(title: false, previewID: preview.id, visit: visit) }
                }
                Button("Edit Draft") { controller.editPreview() }
            }
            Text("Only this text goes to the clipboard. Paste it yourself in the intended PR form, not the shell.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text("Title").font(.headline)
            WorkflowTextView(label: "PR title", text: draft.title) {
                controller.edit(.title, text: $0, visit: visit)
            }
            .frame(height: 54)
            Text("Description · Markdown source").font(.headline)
            WorkflowTextView(label: "PR description", text: draft.body) {
                controller.edit(.body, text: $0, visit: visit)
            }
            .frame(height: 260)
            HStack {
                Button("Preview PR Text") { Task { await controller.prepare(visit: visit) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        controller.scope == nil || draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Spacer()
                Button("Reset Draft...", role: .destructive) { reset = true }
                    .confirmationDialog(
                        "Replace the title and description?", isPresented: $reset, titleVisibility: .visible
                    ) {
                        Button("Reset Draft", role: .destructive) { controller.resetDraft(visit: visit) }
                    } message: {
                        Text("This clears the title and restores the blank template. Criteria and notes are kept.")
                    }
            }
        }
    }

    private var gaps: some View {
        let items = controller.criteria
        let scope = controller.scope
        let decisions = items.map { draft.assessment($0).effective(in: scope) }
        let remaining = decisions.filter { $0 != .met }.count
        let failed = decisions.filter { $0 == .failed }.count
        return GroupBox("Before sharing · not copied") {
            VStack(alignment: .leading, spacing: 5) {
                if !snapshot.files.contains(where: { $0.group == .branch }) {
                    ReviewWarning("No committed changes in this comparison.")
                }
                if snapshot.localChanges { ReviewWarning("Local-only work is not part of the committed comparison.") }
                if let issue = controller.reportProblem {
                    ReviewWarning(issue)
                } else if let report = controller.report {
                    Text(verbatim: "XML: \(report.results.outcome). Tested checkout unknown.")
                    let counts = report.results.counts
                    Text("\(counts.failures) failed · \(counts.errors) errors · \(counts.skipped) skipped")
                    if report.results.uncertain { Text("Partial report. Check the totals in Tests.") }
                } else {
                    Text("No parsed tests. Verification unknown.")
                }
                if items.isEmpty {
                    Text("No current criteria. Check requirements manually.")
                } else {
                    Text("\(remaining) of \(items.count) criteria unresolved · \(failed) not met")
                }
                if let workflow = controller.workflow, !workflow.run.finished { Text("Workflow unfinished.") }
                if controller.workflow == nil && !controller.versions.isEmpty { Text("No workflow version selected.") }
                if controller.task?.isJira == true {
                    if controller.issue?.details == nil {
                        Text("Jira context unavailable. Check requirements manually.")
                    } else if controller.issue?.criteria.isEmpty == true {
                        Text("No mapped Jira criteria shown. Check Issue Details.")
                    }
                }
                if draft.assessments.contains(where: { entry in !items.contains { $0.id == entry.id } }) {
                    Text("Earlier criteria are unavailable. Review their notes.")
                }
                Text("Check the target branch, omitted previews, claims and sensitive text yourself.").bold()
            }
            .font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(6)
        }
    }
}

struct ReviewRecovery: View {
    let draft: ReviewDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Comparison text · read only").font(.headline)
            Text(verbatim: ReviewFile.display(draft.path)).textSelection(.enabled)
            Text(verbatim: ReviewFile.display("\(draft.branch ?? "Detached HEAD") → \(draft.base)"))
                .textSelection(.enabled)
            Text("Unverified. Review restores drafts for the same checkout and branch compared with main.")
                .font(.callout).foregroundStyle(.secondary)
            Text(verbatim: draft.title).textSelection(.enabled).bold()
            WorkflowTextView(label: "Recovered PR description", text: draft.body).frame(height: 180)
            if !draft.notes.isEmpty {
                Text("Manual notes").font(.headline)
                WorkflowTextView(label: "Recovered manual notes", text: draft.notes).frame(height: 100)
            }
            ForEach(draft.assessments) { entry in ReviewHistory(entry: entry) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
