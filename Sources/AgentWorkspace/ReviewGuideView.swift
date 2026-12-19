import SwiftUI

struct ReviewGuideView: View {
    let controller: ReviewController
    let chat: ReviewChat?
    let task: ReviewPrompt.TaskContext?
    let showChange: (String) -> Void
    let showAnchor: (ReviewGuide.Anchor) -> Void

    @State private var sheet: Sheet?
    @State private var pending: Outgoing?
    @State private var receipt: String?

    private enum Sheet: Identifiable {
        case prompt(ReviewGuideDraft)
        case result

        var id: String {
            switch self {
            case .prompt(let draft): draft.request.id.uuidString
            case .result: "result"
            }
        }
    }

    private struct Outgoing {
        let text: String
        let draft: ReviewGuideDraft
    }

    var body: some View {
        let request = controller.guideRequest
        let current = controller.guideScope
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button(request == nil ? "Request Guide" : "Regenerate Guide", systemImage: "text.bubble") {
                    guard let draft = controller.prepareGuide(task: task, chat: chat) else { return }
                    sheet = .prompt(draft)
                }
                .disabled(!controller.canRequestGuide)
                Button("Import Guide…", systemImage: "square.and.arrow.down") { sheet = .result }
                    .disabled(request == nil || request?.scope != current)
                Spacer()
            }
            .padding(12)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let receipt { Text(receipt).foregroundStyle(.secondary) }
                    if let guide = controller.guide {
                        let fresh = guide.request.scope == current
                        Label(fresh ? "Current for this task and comparison" : "Stale guide. Regenerate for the current task and comparison.",
                            systemImage: fresh ? "checkmark.circle" : "exclamationmark.triangle")
                            .foregroundStyle(fresh ? Color.secondary : Color.orange)
                        guideContent(guide, fresh: fresh)
                    } else {
                        Text(request == nil
                            ? "Request a human reading guide for the current task and changes. Import the agent’s JSON response here."
                            : request?.scope == current
                                ? "Waiting for a guide. Paste the agent’s JSON response using Import Guide."
                                : "The task or comparison changed. Regenerate the guide.")
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
        }
        .sheet(item: $sheet, onDismiss: insertDraft) { item in
            switch item {
            case .prompt(let draft):
                prompt(draft)
            case .result:
                ReviewGuideImport(controller: controller)
            }
        }
    }

    private func prompt(_ draft: ReviewGuideDraft) -> some View {
        ReviewPromptEditor(title: "Request Guided Review", text: draft.request.prompt, chat: draft.chat,
            isCurrent: { draft.isCurrent(in: controller) }
        ) { text in
            pending = Outgoing(text: text, draft: draft)
            sheet = nil
        } copy: { text in
            guard draft.copy(text, in: controller) else { return }
            receipt = "Copied guide prompt"
            sheet = nil
        }
    }

    private func insertDraft() {
        guard let pending else { return }
        self.pending = nil
        Task {
            let added = await pending.draft.insert(pending.text, in: controller)
            if added {
                receipt = "Added guide prompt to chat. Submit it manually."
            } else if pending.draft.isCurrent(in: controller) {
                receipt = "Couldn’t insert the guide prompt. Regenerate to copy it or try again."
            }
        }
    }

    @ViewBuilder private func guideContent(_ guide: ReviewGuide, fresh: Bool) -> some View {
        passage("Implementation overview", guide.result.overview)
        passage("Before", guide.result.before)
        passage("After", guide.result.after)
        items("Reported evidence", guide.result.evidence)
        items("AI hypotheses", guide.result.hypotheses)
        ForEach(Array(guide.groups.enumerated()), id: \.offset) { _, entry in
            VStack(alignment: .leading, spacing: 6) {
                if let first = entry.changes.first, fresh {
                    Button { showChange(first.id) } label: {
                        Label { Text(verbatim: entry.group.title) } icon: { Image(systemName: "arrow.right") }
                    }.buttonStyle(.link).font(.headline)
                } else {
                    Text(verbatim: entry.group.title).font(.headline)
                }
                passage("Why read it", entry.group.reason)
                passage("Risk", entry.group.risk)
                if entry.changes.isEmpty {
                    Text("No matching changes in this group.").foregroundStyle(.secondary)
                }
                ForEach(entry.changes) { change in
                    changeRow(change, fresh: fresh)
                }
                ForEach(Array(entry.anchors.enumerated()), id: \.offset) { _, anchor in
                    let label = "\(anchor.label) · \(anchor.change) · \(anchor.side.rawValue) \(anchor.start)–\(anchor.end)"
                    if fresh && guide.isNavigable(anchor, in: entry) {
                        Button { showAnchor(anchor) } label: {
                            Label { Text(verbatim: label) } icon: { Image(systemName: "scope") }
                        }.buttonStyle(.link)
                    } else {
                        Text(verbatim: label + (fresh ? " · Anchor unavailable" : " · Stale anchor"))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        }
        LazyVStack(alignment: .leading, spacing: 5) {
            Text("Ungrouped").font(.headline)
            if guide.ungrouped.isEmpty {
                Text("All changes are assigned.").foregroundStyle(.secondary)
            }
            ForEach(guide.ungrouped) { change in
                changeRow(change, fresh: fresh)
            }
        }
        if guide.invalidReferences > 0 {
            Text("Skipped \(guide.invalidReferences) unknown change references.").foregroundStyle(.secondary)
        }
        if guide.duplicateReferences > 0 {
            Text("Skipped \(guide.duplicateReferences) duplicate references.").foregroundStyle(.secondary)
        }
        items("Tests", guide.result.tests)
        items("Questions for the reviewer", guide.result.questions)
    }

    @ViewBuilder private func passage(_ title: String, _ text: String?) -> some View {
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(verbatim: text).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private func items(_ title: String, _ values: [String]?) -> some View {
        if let values, !values.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                    Text(verbatim: value).textSelection(.enabled)
                }
            }
        }
    }

    private func changeRow(_ change: ReviewGuideRequest.Change, fresh: Bool) -> some View {
        let location = "\(ReviewFile.display(change.root)) · \(change.key.group.rawValue)"
        return VStack(alignment: .leading, spacing: 2) {
            if fresh {
                Button { showChange(change.id) } label: { Text(verbatim: change.label) }.buttonStyle(.link)
            } else {
                Text(verbatim: change.label)
            }
            Text(verbatim: location).font(.caption).foregroundStyle(.secondary)
            if let problem = change.problem {
                Text(verbatim: problem).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct ReviewGuideImport: View {
    let controller: ReviewController

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var problem: String?
    @State private var importing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import Guided Review").font(.headline)
            Text("Paste the JSON result from the current guide request.").foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.body.monospaced()).disableAutocorrection(true)
                .accessibilityLabel("Guide JSON")
                .frame(minHeight: 220).border(.quaternary)
                .disabled(importing)
            if let problem { Text(verbatim: problem).foregroundStyle(.orange) }
            HStack {
                if importing { ProgressView("Verifying code anchors…").controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Import") {
                    problem = nil
                    importing = true
                }
                .buttonStyle(.borderedProminent)
                .disabled(importing || text.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 660)
        .task(id: importing) {
            guard importing else { return }
            do {
                try await controller.importGuide(text)
                dismiss()
            } catch {
                guard !Task.isCancelled else { return }
                problem = error.localizedDescription
                importing = false
            }
        }
    }
}
