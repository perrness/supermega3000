import SwiftUI

struct ReviewPreventionDraft: Identifiable {
    let id = UUID()
    let request: ReviewPrevention
    let launch: SkillLaunch
    let destinationProblem: String?
    let previous: ReviewPreventionEvidence?
}

struct ReviewPreventionView: View {
    let draft: ReviewPreventionDraft
    let insert: (SkillPrompt, ReviewPrevention.Behavior, ReviewPrevention.Implementation?, String) -> Void
    let copy: (ReviewPrevention.Behavior, ReviewPrevention.Implementation?, String) -> Void

    @State private var behavior = ReviewPrevention.Behavior()
    @State private var implementation = ReviewPrevention.Implementation()
    @State private var skill: SkillPrompt?
    @State private var scanned = false

    private var writes: Bool { draft.previous != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                if let problem = draft.destinationProblem {
                    Text(verbatim: problem).foregroundStyle(.secondary)
                } else if !scanned {
                    ProgressView("Checking Library for correct…").controlSize(.small)
                } else if let skill {
                    Text(verbatim: "\(skill.entry.title) · \(skill.entry.source) · \(skill.provider?.title ?? "")")
                        .foregroundStyle(.secondary)
                } else {
                    Text(
                        "A unique correct skill is unavailable for this client. Check Library for a single compatible installation, or copy the plain-language request."
                    )
                    .foregroundStyle(.secondary)
                }
                if writes {
                    TextField("Selected safeguard (required)", text: $implementation.safeguard)
                    Text("Allowed checkout-relative files (one per line)")
                    TextEditor(text: $implementation.files)
                        .font(.body.monospaced()).frame(height: 54).border(.quaternary)
                        .accessibilityLabel("Allowed checkout-relative files")
                } else {
                    TextField("Expected behavior (required)", text: $behavior.expected)
                    TextField("Example that must remain valid (optional)", text: $behavior.validExample)
                    TextField("Verification criterion (optional)", text: $behavior.criterion)
                }
            }
            .padding([.horizontal, .top], 20)
            if scanned { editor }
        }
        .task {
            guard let checkout = draft.launch.checkout, draft.launch.handoff.chat != nil else {
                scanned = true
                return
            }
            let reader = draft.launch.reader
            let snapshot = await Task.detached(priority: .utility) { reader.scan(checkout: checkout) }.value
            guard !Task.isCancelled else { return }
            skill = ReviewPrevention.correct(in: snapshot, launch: draft.launch)
            scanned = true
        }
    }

    private var editor: some View {
        ReviewPromptEditor(
            title: writes ? "Implement Selected Prevention" : "Prevent Recurrence",
            text: "", chat: skill == nil ? nil : draft.launch.handoff.chat,
            isCurrent: draft.launch.handoff.isCurrent,
            contentError: { _ in
                if !inputs.isSpecified { return "Describe the expected behavior." }
                if writes && !implementation.isSpecified {
                    return "Choose a safeguard and list the allowed files. Team instructions are excluded."
                }
                return nil
            },
            compose: { additional in
                draft.request.render(
                    behavior: inputs, implementation: writes ? implementation : nil,
                    additional: additional, skill: skill)
            },
            showsComposedPrompt: true,
            insert: { text in
                guard let skill else { return }
                insert(skill, inputs, writes ? implementation : nil, text)
            },
            copy: { text in
                copy(inputs, writes ? implementation : nil, text)
            })
    }

    private var inputs: ReviewPrevention.Behavior { draft.previous?.behavior ?? behavior }
}

struct ReviewPreventionEvidenceView: View {
    let evidence: ReviewPreventionEvidence
    let run: VerificationRun?
    var canImplement = false
    var implement: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Prevention Evidence").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Original failing example").font(.subheadline.bold())
                    Text(verbatim: evidence.request.selection).font(.caption.monospaced())
                    Text(verbatim: evidence.behavior.prompt)
                    if let implementation = evidence.implementation {
                        Text("Selected safeguard").font(.subheadline.bold())
                        Text(verbatim: implementation.safeguard)
                        Text(verbatim: implementation.allowedFiles.joined(separator: "\n")).font(.caption.monospaced())
                    }
                    Text("Subsequent Verification").font(.subheadline.bold())
                    if let run {
                        Text(
                            "Latest run in this task and checkout since the example was retained. Check its commands and cases against the example."
                        )
                        .foregroundStyle(.secondary)
                        Text(verbatim: run.summary + " · " + run.attempts)
                        Text(verbatim: run.id.uuidString + " · " + (run.start.revision ?? "Unknown revision"))
                            .font(.caption.monospaced())
                        ForEach(run.invocations) { invocation in
                            DisclosureGroup {
                                Text(
                                    verbatim: invocation.command.check.argv.map { ReviewPrompt.quote($0) }.joined(
                                        separator: " "))
                                if let log = invocation.logPath { Text(verbatim: log) }
                                if let reports = invocation.evidence { VerificationObservedReports(evidence: reports) }
                            } label: {
                                Text(
                                    verbatim: invocation.command.name + " · "
                                        + (invocation.exitCode.map { "exit \($0)" } ?? "exit unavailable"))
                            }
                        }
                    } else {
                        Text(
                            "No subsequent run retained for this task and checkout. Review the safeguard’s check in Verification when available."
                        )
                        .foregroundStyle(.secondary)
                    }
                }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            if let implement {
                Button("Implement Selected Prevention…", action: implement).disabled(!canImplement)
                if !canImplement {
                    Text("Select the original lines in the current comparison to prepare a follow-up.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16).frame(width: 560, height: 360)
    }
}
