import SwiftUI

struct ProjectImprovementView: View {
    let controller: ProjectHealthController
    let checkout: ReviewCheckout
    let isCurrent: () -> Bool
    let pendingGitChange: Bool
    let improve: (ProjectImprovement, ProjectImprovement.Endpoint) -> Void
    let reaudit: (ProjectAuditRequest, ProjectAudit.Finding) -> Void
    let openProfile: () -> Void
    let review: () -> Void

    @ViewState private var reservations = ProjectImprovementReservations.shared

    var body: some View {
        let items = controller.improvements.items
        let reservation = reservations.reservation(for: checkout)
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: SkillPrompt.workspaceChoice(LibraryCheckout(checkout))).bold()
            if pendingGitChange {
                Text(
                    "A newly created worktree starts from its Git base and omits dirty inputs. Open the destination with the Git controls and audit it there before continuing."
                )
            }
            Button("Open Local-Only Profile", action: openProfile)
            Text("Library profile preferences stay on this Mac. Project files written by this option: none.")
                .foregroundStyle(.secondary)
            if items.isEmpty {
                Text("Select findings below to build your checklist. Launch one finding at a time.")
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(verbatim: item.id).bold()
                        Spacer()
                        Button("Move Up", systemImage: "arrow.up") { controller.improvements.move(item.id, by: -1) }
                            .disabled(index == 0)
                        Button("Move Down", systemImage: "arrow.down") { controller.improvements.move(item.id, by: 1) }
                            .disabled(index == items.count - 1)
                        Button("Exclude", systemImage: "minus.circle") { controller.improvements.exclude(item.id) }
                    }
                    .labelStyle(.iconOnly)
                    ProjectImprovementItemView(
                        item: Binding(
                            get: { controller.improvements.items.first { $0.id == item.id } ?? item },
                            set: { controller.improvements.update($0) }),
                        canLaunch: controller.result?.freshness == .verified
                            && !controller.busy && !pendingGitChange, canWrite: reservation == nil, improve: improve)
                }
                .padding(8)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            }
            if !items.isEmpty && reservation == nil {
                Button("Review Checkout", action: review)
            }
            if reservation == nil {
                ForEach(items) { item in
                    Button("Re-audit \(item.id)") {
                        Task {
                            guard let request = await controller.prepare(item.request.scope, current: isCurrent) else {
                                return
                            }
                            reaudit(request, item.finding)
                        }
                    }
                    .disabled(controller.busy || pendingGitChange)
                }
            }
            if let followUp = controller.followUp {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "Focused audit · \(followUp.finding)").bold()
                    if let result = controller.followUpResult {
                        Text(result.freshness.message).foregroundStyle(.secondary)
                        if let finding = result.report.findings.first {
                            Text(verbatim: finding.impact)
                            Text(verbatim: finding.acceptanceCheck)
                        } else {
                            Text(
                                result.report.incomplete
                                    ? "No matching finding returned. Inspection was incomplete."
                                    : "The latest report did not return this finding.")
                        }
                    } else {
                        Text("Import the focused JSON report when it is ready.")
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

private struct ProjectImprovementItemView: View {
    @Binding var item: ProjectImprovement
    let canLaunch: Bool
    let canWrite: Bool
    let improve: (ProjectImprovement, ProjectImprovement.Endpoint) -> Void

    var body: some View {
        Text(verbatim: "Effort: \(item.finding.effort.rawValue) · Audit scope: \(item.request.scope)")
            .foregroundStyle(.secondary)
        Text(verbatim: item.finding.remedy)
        Text(verbatim: "Acceptance check: \(item.finding.acceptanceCheck)")
        TextField("Dependencies", text: $item.dependencies, prompt: Text("None or list prerequisites"))
        TextField("Unresolved decisions", text: $item.decisions, prompt: Text("None or list questions"))
        HStack {
            Button("Investigate") { improve(item, .investigate) }
                .help("Stop after read-only findings and evidence gaps")
            Button("Generate Plan") { improve(item, .plan) }
                .help("Stop after a read-only plan or proposal")
        }
        .disabled(!canLaunch)
        DisclosureGroup("Shared Repository Change") {
            Text("Review the proposal and enter all files it would write. Audit citations are evidence.")
                .foregroundStyle(.secondary)
            TextField("Approved proposal", text: $item.proposal, axis: .vertical)
                .lineLimit(2...6)
            Text("Exact repository-relative write paths, one per line").font(.caption)
            TextEditor(text: $item.paths)
                .font(.body.monospaced()).frame(height: 60).border(.quaternary)
                .accessibilityLabel("Exact repository-relative write paths")
            Toggle("Approve this proposal and these paths", isOn: $item.approved)
            Button("Implement…") { improve(item, .implement) }
                .help("Stop after local implementation and verification")
                .disabled(!canLaunch || !canWrite || !item.canImplement)
        }
    }
}
