import SwiftUI

struct ReviewGuideView: View {
    let controller: ReviewController
    let chat: ReviewChat?
    let task: ReviewPrompt.TaskContext?
    var verification: VerificationController?
    var evidenceChat: ReviewChat?
    let showChange: (String) -> Void
    let showAnchor: (ReviewGuide.Anchor, String?) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var requirementInputs: (UUID, [ReviewCheckout: VerificationRun.Snapshot]?)?
    @State private var sheet: Sheet?
    @State private var pending: Outgoing?
    @State private var receipt: String?

    private enum Sheet: Identifiable {
        case prompt(ReviewGuideDraft)
        case result
        case source(ReviewGuide.TrackedAnchor, request: UUID, criterion: String?)
        case manualRequirements

        var id: String {
            switch self {
            case .prompt(let draft): draft.request.id.uuidString
            case .result: "result"
            case .source: "source"
            case .manualRequirements: "manual"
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
                    prepare()
                }
                .disabled(!controller.canRequestGuide)
                Menu("Map Requirements", systemImage: "list.bullet.clipboard") {
                    if case .ready(let input) = controller.guideIssue {
                        Button("Use Loaded Issue Criteria") { prepare(input) }
                    } else {
                        Text(issueStatus)
                    }
                    Button("Enter Criteria…") { sheet = .manualRequirements }
                }
                .disabled(!controller.canRequestGuide)
                Button("Import Guide…", systemImage: "square.and.arrow.down") { sheet = .result }
                    .disabled(request.map { !controller.isCurrentGuideRequest($0) } ?? true)
                Spacer()
            }
            .padding(12)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let receipt { Text(receipt).foregroundStyle(.secondary) }
                    if let guide = controller.guide {
                        let fresh = guide.request.scope == current
                        Label(
                            fresh
                                ? "Current for this task and comparison"
                                : "Stale guide. Regenerate for the current task and comparison.",
                            systemImage: fresh ? "checkmark.circle" : "exclamationmark.triangle"
                        )
                        .foregroundStyle(fresh ? Color.secondary : Color.orange)
                        guideContent(guide, fresh: fresh)
                    } else {
                        Text(
                            request == nil
                                ? "Request a human reading guide for the current task and changes. Import the agent’s JSON response here."
                                : request.map(controller.isCurrentGuideRequest) == true
                                    ? "Waiting for a guide. Paste the agent’s JSON response using Import Guide."
                                    : "The task, issue criteria or comparison changed. Regenerate the guide."
                        )
                        .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
        }
        .task(
            id: scenePhase == .active
                && controller.guide.map({ controller.isCurrentRequirementsMapping($0.request) }) == true
                ? controller.guide?.request.id : nil
        ) {
            requirementInputs = nil
            guard scenePhase == .active, let request = controller.guide?.request, request.requirements != nil,
                controller.isCurrentRequirementsMapping(request)
            else { return }
            while !Task.isCancelled {
                let inputs = await controller.readRequirementInputs(request: request.id)
                guard !Task.isCancelled else { return }
                requirementInputs = (request.id, inputs)
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
        .sheet(item: $sheet, onDismiss: insertDraft) { item in
            switch item {
            case .prompt(let draft):
                prompt(draft)
            case .result:
                ReviewGuideImport(controller: controller)
            case .source(let anchor, let request, let criterion):
                ReviewGuideSourceView(controller: controller, anchor: anchor, request: request, criterion: criterion)
            case .manualRequirements:
                ReviewManualRequirements { prepare($0) }
            }
        }
    }

    private var issueStatus: String {
        switch controller.guideIssue {
        case .none: "No issue linked to this task"
        case .unavailable: "Issue details unavailable"
        case .noCriteria: "No explicit criteria found in the loaded issue"
        case .ready: ""
        }
    }

    private func prepare(_ requirements: ReviewRequirements? = nil) {
        guard let draft = controller.prepareGuide(task: task, chat: chat, requirements: requirements) else { return }
        sheet = .prompt(draft)
    }

    private func prompt(_ draft: ReviewGuideDraft) -> some View {
        ReviewPromptEditor(
            title: "Request Guided Review", text: draft.request.prompt, chat: draft.chat,
            isCurrent: { draft.isCurrent(in: controller) }, contentError: draft.request.promptContentError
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
        if let input = guide.request.requirements {
            requirementsContent(guide, input: input)
        }
        passage("Implementation overview", guide.result.overview)
        passage("Before", guide.result.before)
        passage("After", guide.result.after)
        items("Reported evidence", guide.result.evidence)
        items("AI hypotheses", guide.result.hypotheses)
        ReviewGuideComplexityView(
            controller: controller, guide: guide, fresh: fresh,
            showChange: showChange, showAnchor: { showAnchor($0, nil) }
        )
        .id(guide.request.id)
        if let flows = guide.result.flows, !flows.isEmpty {
            Text("Execution flows").font(.headline)
            Text(
                "The guide infers node classifications and edges from source. Dynamic and unknown edges need verification."
            )
            .foregroundStyle(.secondary)
            ForEach(Array(flows.enumerated()), id: \.offset) { _, flow in
                flowContent(flow, guide: guide, fresh: fresh)
            }
        }
        ForEach(Array(guide.groups.enumerated()), id: \.offset) { _, entry in
            VStack(alignment: .leading, spacing: 6) {
                if let first = entry.changes.first, fresh {
                    Button {
                        showChange(first.id)
                    } label: {
                        Label {
                            Text(verbatim: entry.group.title)
                        } icon: {
                            Image(systemName: "arrow.right")
                        }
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
                    let label =
                        "\(anchor.label) · \(anchor.change) · \(anchor.side.rawValue) \(anchor.start)–\(anchor.end)"
                    if fresh && guide.isNavigable(anchor, in: entry) {
                        Button {
                            showAnchor(anchor, nil)
                        } label: {
                            Label {
                                Text(verbatim: label)
                            } icon: {
                                Image(systemName: "scope")
                            }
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

    @ViewBuilder private func requirementsContent(_ guide: ReviewGuide, input: ReviewRequirements) -> some View {
        let current = controller.isCurrentRequirementsMapping(guide.request)
        Text("Requirements evidence").font(.headline)
        if !current {
            let label =
                controller.hasCurrentRequirements(guide.request)
                ? "Stale mapping. Regenerate for the current comparison."
                : "Loaded issue criteria changed or are unavailable. Regenerate the mapping."
            Label(label, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        }
        if input.omitted {
            Text("Some criteria exceeded the request limits and were omitted.").foregroundStyle(.orange)
        }
        ForEach(guide.requirements) { entry in
            let decision = current ? controller.requirementDecisions[entry.id] : nil
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: entry.criterion.text).font(.headline).textSelection(.enabled)
                Text(verbatim: "Source evidence · " + entry.evidence.rawValue).foregroundStyle(.secondary)
                requirementLinks("Implementation", entry.implementation, entry: entry, guide: guide, current: current)
                requirementLinks("Test source", entry.tests, entry: entry, guide: guide, current: current)
                if let verification {
                    ReviewRequirementEvidenceView(
                        controller: controller, verification: verification, chat: evidenceChat,
                        guide: guide, entry: entry, current: current && scenePhase == .active,
                        inputs: requirementInputs.flatMap { $0.0 == guide.request.id ? $0.1 : nil })
                }
                Text(verbatim: "Human decision · " + (decision?.rawValue ?? "None")).foregroundStyle(.secondary)
                if entry.mapping == nil {
                    Text("The result omits this criterion.").foregroundStyle(.secondary)
                }
                items("Reported gaps", entry.mapping?.gaps)
                HStack {
                    Button("Confirm evidence") { decide(.confirmed, entry: entry, guide: guide) }
                    Button("Flag for follow-up") { decide(.flagged, entry: entry, guide: guide) }
                    if decision != nil {
                        Button("Clear decision") { decide(nil, entry: entry, guide: guide) }
                    }
                }
                .disabled(!current)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func decide(
        _ decision: ReviewRequirements.Decision?, entry: ReviewGuide.RequirementEntry, guide: ReviewGuide
    ) {
        controller.decideRequirement(decision, criterion: entry.id, request: guide.request.id)
    }

    @ViewBuilder private func requirementLinks(
        _ title: String, _ anchors: [ReviewGuide.SourceAnchor], entry: ReviewGuide.RequirementEntry,
        guide: ReviewGuide, current: Bool
    ) -> some View {
        Text(title).font(.subheadline.weight(.medium))
        if anchors.isEmpty {
            Text("No source link").foregroundStyle(.secondary)
        }
        ForEach(Array(anchors.enumerated()), id: \.offset) { _, anchor in
            let label = flowLocation(anchor, guide: guide) ?? "Unknown source"
            if current && guide.hasRequirementSource(anchor, criterion: entry.id) {
                Button {
                    switch anchor {
                    case .change(let location): showAnchor(location, entry.id)
                    case .tracked(let location):
                        sheet = .source(location, request: guide.request.id, criterion: entry.id)
                    }
                } label: {
                    Label {
                        Text(verbatim: label)
                    } icon: {
                        Image(systemName: "scope")
                    }
                    .multilineTextAlignment(.leading)
                }.buttonStyle(.link)
            } else {
                Text(verbatim: label + (current ? " · Source unavailable" : " · Stale source"))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func flowContent(_ flow: ReviewGuide.Flow, guide: ReviewGuide, fresh: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: flow.title).font(.headline)
            ForEach(Array(flow.nodes.enumerated()), id: \.offset) { index, node in
                VStack(alignment: .leading, spacing: 4) {
                    let prefix = "\(index + 1). \(node.label) · \(node.kind.rawValue.capitalized)"
                    if fresh, guide.isNavigable(node), let anchor = node.anchor {
                        Button {
                            switch anchor {
                            case .change(let location): showAnchor(location, nil)
                            case .tracked(let location):
                                sheet = .source(location, request: guide.request.id, criterion: nil)
                            }
                        } label: {
                            Label {
                                Text(verbatim: prefix)
                            } icon: {
                                Image(systemName: "scope")
                            }
                            .multilineTextAlignment(.leading)
                        }.buttonStyle(.link)
                    } else {
                        Text(verbatim: prefix + (fresh ? " · Source unavailable" : " · Stale source"))
                            .foregroundStyle(.secondary)
                    }
                    if let anchor = node.anchor, let location = flowLocation(anchor, guide: guide) {
                        Text(verbatim: location).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    ForEach(Array(flow.edges.enumerated()), id: \.offset) { _, edge in
                        if edge.from == index + 1 {
                            let destination =
                                edge.to.map { "Step \($0)" }
                                ?? (edge.kind == .external
                                    ? "External boundary" : "Unresolved destination")
                            Text(verbatim: "\(edge.kind.rawValue.capitalized) → \(destination) · \(edge.label)")
                                .font(.callout).padding(.leading, 12)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private func flowLocation(_ anchor: ReviewGuide.SourceAnchor, guide: ReviewGuide) -> String? {
        switch anchor {
        case .change(let location):
            guard let change = guide.request.changes.first(where: { $0.id == location.change }) else { return nil }
            let before = location.side == .before
            let path = before ? change.oldName ?? change.name : change.name
            let blob = before ? change.before : change.after
            let reference = blob.map { " · Blob \($0.oid.prefix(12))" } ?? ""
            return
                "\(ReviewFile.display(change.root)) · \(ReviewFile.display(path)) · \(change.key.group.rawValue) · \(location.side.rawValue) \(location.start)–\(location.end)\(reference)"
        case .tracked(let location):
            return
                "\(ReviewFile.display(location.checkout)) · \(ReviewFile.display(location.path)) · Commit \(location.revision.prefix(12)) · \(location.start)–\(location.end)"
        }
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
                Button {
                    showChange(change.id)
                } label: {
                    Text(verbatim: change.label)
                }.buttonStyle(.link)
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

private struct ReviewGuideComplexityView: View {
    let controller: ReviewController
    let guide: ReviewGuide
    let fresh: Bool
    let showChange: (String) -> Void
    let showAnchor: (ReviewGuide.Anchor) -> Void

    @State private var measurement: [ReviewComplexity.Checkout]?
    @State private var attempt: UUID?
    @State private var measuring = false
    @State private var failed = false

    var body: some View {
        DisclosureGroup("Complexity") {
            VStack(alignment: .leading, spacing: 10) {
                Text("Measured change size").font(.headline)
                if !fresh {
                    Text("Stale analysis. Regenerate the guide for the current comparison.").foregroundStyle(.orange)
                } else if let measurement {
                    measured(measurement)
                } else if measuring {
                    ProgressView("Measuring changes…").controlSize(.small)
                } else {
                    if failed {
                        Text("The comparison could not be verified. Refresh Review and try again.")
                            .foregroundStyle(.orange)
                    } else {
                        Text("Local measurements are optional.").foregroundStyle(.secondary)
                    }
                    Button("Measure Changes") {
                        measuring = true
                        failed = false
                        attempt = UUID()
                    }
                }
                if let observations = guide.result.complexity, !observations.isEmpty {
                    Text("Advisory AI observations").font(.headline)
                    ForEach(Array(observations.enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: item.observation).textSelection(.enabled)
                            Text(verbatim: item.impact).foregroundStyle(.secondary).textSelection(.enabled)
                            ForEach(Array(item.anchors.enumerated()), id: \.offset) { _, anchor in
                                let label =
                                    "\(anchor.label) · \(anchor.change) · \(anchor.side.rawValue) \(anchor.start)–\(anchor.end)"
                                if fresh && guide.complexitySources.contains(anchor) {
                                    Button {
                                        showAnchor(anchor)
                                    } label: {
                                        Label {
                                            Text(verbatim: label)
                                        } icon: {
                                            Image(systemName: "scope")
                                        }
                                    }.buttonStyle(.link)
                                } else {
                                    Text(verbatim: label + (fresh ? " · Source unavailable" : " · Stale source"))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 6)
        }
        .task(id: attempt) {
            guard attempt != nil else { return }
            defer { measuring = false }
            do {
                measurement = try await controller.measureGuideComplexity(guide.request.id)
            } catch is CancellationError {
            } catch {
                failed = true
            }
        }
    }

    private func measured(_ result: [ReviewComplexity.Checkout]) -> some View {
        let changes = Dictionary(grouping: guide.request.changes, by: \.root).mapValues { files in
            Dictionary(uniqueKeysWithValues: files.map { ($0.key, $0) })
        }
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(result) { checkout in
                Text(verbatim: ReviewFile.display(checkout.id)).font(.subheadline.weight(.medium))
                ForEach(checkout.groups) { group in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(group.id.rawValue).font(.subheadline)
                        if group.linesUnavailable > 0
                            && group.linesUnavailable == group.declarationsAnalyzed + group.declarationsUnavailable
                        {
                            Text("Line totals unavailable").foregroundStyle(.secondary)
                        } else {
                            HStack {
                                Text(group.linesUnavailable == 0 ? "Lines" : "Known lines")
                                ReviewLineCounts(stats: group.lines)
                            }
                        }
                        if group.linesUnavailable > 0 {
                            Text("Line totals missing for \(group.linesUnavailable) files").foregroundStyle(.secondary)
                        }
                        if group.declarationsAnalyzed == 0 {
                            Text("Declaration counts unavailable").foregroundStyle(.secondary)
                        } else {
                            ForEach(ReviewComplexity.Kind.allCases, id: \.self) { kind in
                                HStack {
                                    Text(kind.rawValue)
                                    ReviewLineCounts(
                                        stats: .init(
                                            added: group.added[kind, default: 0],
                                            removed: group.removed[kind, default: 0]))
                                }
                            }
                        }
                        if group.declarationsUnavailable > 0 {
                            Text(
                                "Syntax unavailable for \(group.declarationsUnavailable) files (unsupported, unverified or beyond analysis limits)."
                            )
                            .foregroundStyle(.secondary)
                        }
                        if !group.manifests.isEmpty {
                            Text("Dependency manifests").font(.subheadline)
                            ForEach(group.manifests, id: \.self) { key in
                                if let change = changes[checkout.id]?[key] {
                                    Button {
                                        showChange(change.id)
                                    } label: {
                                        Text(verbatim: change.label)
                                    }.buttonStyle(.link)
                                }
                            }
                        }
                    }
                    .padding(.leading, 8)
                }
            }
        }
    }
}

private struct ReviewManualRequirements: View {
    let prepare: (ReviewRequirements) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        let input = ReviewRequirements.manual(text)
        VStack(alignment: .leading, spacing: 12) {
            Text("Enter Criteria").font(.headline)
            Text("Enter one requirement per line.").foregroundStyle(.secondary)
            TextEditor(text: $text)
                .accessibilityLabel("Requirements")
                .frame(minHeight: 180).border(.quaternary)
            if input?.omitted == true || (input == nil && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            {
                Text("Use up to 24 shorter criteria to fit the guide prompt.").foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Prepare Prompt") {
                    if let input, !input.omitted { prepare(input) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(input == nil || input?.omitted == true)
            }
        }
        .padding(20)
        .frame(width: 580)
    }
}

private struct ReviewGuideSourceView: View {
    let controller: ReviewController
    let anchor: ReviewGuide.TrackedAnchor
    let request: UUID
    let criterion: String?

    @Environment(\.dismiss) private var dismiss
    @ViewState private var position = ReviewPosition()
    @State private var diff = ReviewDiff()
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: ReviewFile.display(anchor.path)).font(.headline)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if !controller.isCurrentTrackedGuideSource(anchor, request: request, criterion: criterion) {
                Text("Stale source. Regenerate the guide for the current comparison.")
            } else if let problem {
                Text(verbatim: problem).foregroundStyle(.secondary)
            } else {
                GeometryReader { space in
                    ReviewCodeTable(
                        controller: controller, diff: diff, navigation: request, landing: landing,
                        position: position, width: space.size.width, wrap: true,
                        copy: { rows in
                            _ = controller.copyTrackedGuideLines(
                                rows, in: diff, anchor: anchor, request: request, criterion: criterion)
                        }, ask: nil
                    )
                    .overlay { if diff.sections.isEmpty { ProgressView("Verifying source…") } }
                }
            }
        }
        .padding(16)
        .frame(minWidth: 500, idealWidth: 720, minHeight: 320, idealHeight: 480)
        .task {
            do {
                diff = try await controller.trackedGuideSource(anchor, request: request, criterion: criterion)
            } catch is CancellationError {} catch {
                problem = (error as? WorkspaceError)?.message ?? "Source could not be verified."
            }
        }
    }

    private var landing: Int? {
        guard let file = diff.sections.first?.file else { return nil }
        return diff.row(for: .init(file: file.id, side: .after, line: anchor.start, exact: true))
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
