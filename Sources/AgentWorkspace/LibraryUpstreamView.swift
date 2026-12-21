import SwiftUI
import UniformTypeIdentifiers

struct LibraryUpstreamView: View {
    let project: LibraryCheckout
    let source: LibraryCheckout?
    let sourceAvailable: Bool?
    let profiles: LibraryProfileStore
    let externalRefresh: UUID

    @State private var expanded = false
    @State private var reportURL: URL?
    @State private var previewURL: URL?
    @State private var report: LibraryUpstream.ImportedReport?
    @State private var preview: LibraryUpstream.ImportedPreview?
    @State private var status: LibraryUpstream.Status?
    @State private var previewMatchesCheckout = false
    @State private var problem: String?
    @State private var previewProblem: String?
    @State private var message: String?
    @State private var sheet: Sheet?
    @State private var refresh = UUID()

    private enum Sheet: Identifiable {
        case comparison(LibraryUpstream.Mapping, Bool)
        case decision(LibraryUpstream.Preview.Mapping, LibraryUpstream.Decision, Request)
        case adapt(String)

        var id: String {
            switch self {
            case .comparison(let mapping, let mine): "\(mapping.id)-\(mine)"
            case .decision(let mapping, let choice, _): "\(mapping.id)-\(choice.rawValue)"
            case .adapt: "adapt"
            }
        }
    }

    private struct Request: Hashable {
        let report: URL?
        let preview: URL?
        let available: Bool?
        let external: UUID
        let refresh: UUID
    }

    private var request: Request {
        Request(
            report: reportURL, preview: previewURL, available: sourceAvailable, external: externalRefresh,
            refresh: refresh)
    }

    private var canExport: Bool { status == .current && previewMatchesCheckout && preview?.isFresh == true }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button("Open Report…") { chooseReport() }
                    if reportURL != nil {
                        Button("Refresh Report", systemImage: "arrow.clockwise") { reload() }
                            .labelStyle(.iconOnly).help("Reload report, preview and checkout pins")
                    }
                }
                if let problem { Text(verbatim: problem).foregroundStyle(.red) }
                if let report {
                    reportBody(report)
                } else if reportURL == nil {
                    Text("Open the skills checkout’s upstream report or the downloaded weekly artifact.")
                        .foregroundStyle(.secondary)
                } else if problem == nil {
                    ProgressView("Reading report…").controlSize(.small)
                }
                if let message { Text(verbatim: message).foregroundStyle(.secondary) }
            }
            .padding(.top, 8)
        } label: {
            Label("Upstream Updates", systemImage: "arrow.triangle.branch")
                .font(.headline)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        .task(id: request) { await load(request) }
        .sheet(item: $sheet) { selection in
            switch selection {
            case .comparison(let mapping, let mine):
                comparison(mapping, mine: mine)
            case .decision(let mapping, let choice, let reviewedRequest):
                LibraryUpstreamDecisionView(mapping: mapping, choice: choice) { decision, rationale, edits in
                    try await export(
                        mapping.id, decision: decision, rationale: rationale, edits: edits,
                        reviewedRequest: reviewedRequest)
                }
            case .adapt(let prompt):
                LibraryUpstreamAdaptView(prompt: prompt)
            }
        }
    }

    private func reportBody(_ imported: LibraryUpstream.ImportedReport) -> some View {
        let report = imported.report
        return VStack(alignment: .leading, spacing: 10) {
            if let date = imported.modified {
                Text("Report file modified \(date.formatted(date: .abbreviated, time: .shortened))")
                    .foregroundStyle(.secondary)
            }
            if let status {
                Text(status.message).foregroundStyle(status == .current ? Color.secondary : Color.orange)
            }
            if report.partial && status != .partial {
                Text("Partial report. Some results are unavailable.").foregroundStyle(.orange)
            }
            ForEach(report.sources) { source in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: source.identity.id).font(.subheadline.bold())
                    Text(verbatim: source.identity.repository).textSelection(.enabled)
                    if let time = source.commitTime { Text(verbatim: "Source commit time \(time)") }
                    ForEach(Array(source.errors.enumerated()), id: \.offset) { _, error in
                        Text(verbatim: error).foregroundStyle(.orange)
                    }
                }
                .foregroundStyle(.secondary)
            }
            Button("Import Review Preview…") { choosePreview() }
            if let previewProblem { Text(verbatim: previewProblem).foregroundStyle(.red) }
            if let preview, !canExport {
                Text(
                    preview.isFresh
                        ? "Preview is read-only. Decisions require a current report and matching proposal branch pins."
                        : "Preview already contains decisions. Import a fresh producer preview to export a decision."
                )
                .foregroundStyle(.orange)
            }
            mappingGroup("Changed Mappings", report.mappings.filter { !$0.reviewed && $0.identity.mode != "personal" })
            discoveries(report)
            mappingGroup("Personal Variants", report.mappings.filter(\.variant))
            mappingGroup("Reviewed Items", report.mappings.filter(\.reviewed))
        }
        .font(.callout)
    }

    private func discoveries(_ report: LibraryUpstream.Report) -> some View {
        DisclosureGroup("New Skills and Discoveries") {
            ForEach(report.sources) { source in
                ForEach(source.newSkills) { skill in
                    Text(verbatim: "New · \(skill.path)").textSelection(.enabled)
                }
                ForEach(source.movedSkills) { move in
                    Text(verbatim: "Moved · \(move.path) → \(move.movedTo)").textSelection(.enabled)
                }
                ForEach(source.deletedSkills, id: \.self) { path in
                    Text(verbatim: "Deleted · \(path)").textSelection(.enabled)
                }
            }
            if report.sources.allSatisfy({ $0.newSkills.isEmpty && $0.movedSkills.isEmpty && $0.deletedSkills.isEmpty })
            {
                Text("No discoveries reported.").foregroundStyle(.secondary)
            }
        }
    }

    private func mappingGroup(_ title: String, _ mappings: [LibraryUpstream.Mapping]) -> some View {
        DisclosureGroup("\(title) (\(mappings.count))") {
            ForEach(mappings) { mapping in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: mapping.id).font(.subheadline.bold())
                    Text(verbatim: "\(mapping.status) · Local \(mapping.localStatus)").foregroundStyle(.secondary)
                    ForEach(Array(mapping.errors.enumerated()), id: \.offset) { _, error in
                        Text(verbatim: error).foregroundStyle(.orange)
                    }
                    Menu("Review \(mapping.id)") {
                        if mapping.identity.source != nil {
                            Button(mapping.comparison == .previewable ? "View Upstream Diff" : "View Upstream Summary")
                            {
                                sheet = .comparison(mapping, false)
                            }
                        }
                        if mapping.identity.localDestination != nil {
                            Button(mapping.comparison == .personal ? "View Local Changes" : "Compare with Mine") {
                                sheet = .comparison(mapping, true)
                            }
                        }
                        if let row = preview?.preview.mappings.first(where: { $0.id == mapping.id }), canExport {
                            Button("Mark Reviewed…") { sheet = .decision(row, row.decision, request) }
                            Button("Skip This Revision…") { sheet = .decision(row, .skip, request) }
                        }
                        if source != nil, status == .current || status == .unavailable,
                            let report,
                            let prompt = LibraryUpstream.adaptationPrompt(mapping: mapping, report: report.report)
                        {
                            Button("Adapt with Agent…") { sheet = .adapt(prompt) }
                        }
                    }
                    .menuStyle(.borderlessButton)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
            }
            if mappings.isEmpty { Text("No items reported.").foregroundStyle(.secondary) }
        }
    }

    private func comparison(_ mapping: LibraryUpstream.Mapping, mine: Bool) -> some View {
        let row = preview?.preview.mappings.first { $0.id == mapping.id }
        let title =
            switch (mapping.comparison, mine) {
            case (.personal, _): "Local Changes"
            case (_, true): "Compare with Mine"
            case (.previewable, false): "View Upstream Diff"
            default: "Upstream Summary"
            }
        return VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title2)
            Text(verbatim: mapping.id).font(.headline)
            if row != nil && !canExport { Text("Unverified comparison preview").foregroundStyle(.orange) }
            VStack(alignment: .leading) {
                if mapping.identity.source != nil {
                    Text(
                        verbatim:
                            "Old upstream \(mapping.oldSha ?? "unavailable")\nNew upstream \(mapping.newSha ?? "unavailable")"
                    )
                } else if let destination = mapping.identity.localDestination {
                    Text(verbatim: destination)
                }
                Text(verbatim: "Local revision \(report?.report.localSha ?? "unavailable")")
            }
            .font(.caption.monospaced())
            .textSelection(.enabled)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let row {
                        ForEach(row.reasons, id: \.self) { reason in Text(verbatim: reason).foregroundStyle(.secondary)
                        }
                        ForEach(row.directories) { directory in
                            Text(verbatim: directory.directory).font(.headline)
                            ForEach(directory.files) { file in
                                Text(verbatim: file.path).font(.subheadline.bold())
                                if file.conflict {
                                    Label("Both upstream and local changed", systemImage: "exclamationmark.triangle")
                                }
                                ForEach(file.warnings, id: \.self) { warning in
                                    Text(verbatim: warning).foregroundStyle(.orange)
                                }
                                diffBody(
                                    "Old upstream → New upstream", lines: file.upstreamDiff,
                                    old: file.base, new: file.upstream)
                                if mine {
                                    diffBody(
                                        "Old upstream → Local variant", lines: file.localDiff, old: file.base,
                                        new: file.local)
                                }
                            }
                        }
                    } else {
                        Text(mapping.comparison.guidance)
                            .foregroundStyle(.secondary)
                        ForEach(mapping.directories) { directory in
                            Text(verbatim: directory.path).font(.headline)
                            if let moved = directory.movedTo { Text(verbatim: "Moved to \(moved)") }
                            ForEach(directory.files) { file in Text(verbatim: "\(file.status) · \(file.path)") }
                        }
                    }
                    if mine && !mapping.localChanges.isEmpty {
                        Text("Local changes reported against the skills checkout revision").font(.headline)
                        ForEach(mapping.localChanges) { file in Text(verbatim: "\(file.status) · \(file.path)") }
                    } else if mapping.comparison == .personal && mapping.errors.isEmpty {
                        Text("Local status · \(mapping.localStatus)").foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            Button("Done") { sheet = nil }.keyboardShortcut(.cancelAction)
        }
        .padding(20)
        .frame(minWidth: 650, idealWidth: 780, minHeight: 420, idealHeight: 580)
    }

    private func diffBody(_ title: String, lines: [String], old: [String]?, new: [String]?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline)
            Text(verbatim: "\(old?.joined(separator: " ") ?? "absent") → \(new?.joined(separator: " ") ?? "absent")")
                .font(.caption.monospaced()).foregroundStyle(.secondary)
            if !lines.isEmpty {
                Text(verbatim: lines.joined(separator: "\n")).font(.system(.callout, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(.quaternary.opacity(0.35))
            }
        }
    }

    private func chooseReport() {
        guard let url = choose([.json, .zip]) else { return }
        reportURL = url
        previewURL = nil
        reload()
    }

    private func choosePreview() {
        guard let url = choose([.json]) else { return }
        previewURL = url
        reload()
    }

    private func choose(_ types: [UTType]) -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = types
        panel.canChooseDirectories = false
        panel.resolvesAliases = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func reload() {
        report = nil
        preview = nil
        status = nil
        previewMatchesCheckout = false
        problem = nil
        previewProblem = nil
        message = nil
        refresh = UUID()
    }

    private func load(_ request: Request) async {
        guard let reportURL = request.report else { return }
        do {
            let (report, status, comparison, matches) = try await Task.detached(priority: .utility) {
                let report = try LibraryUpstream.ImportedReport(url: reportURL)
                let pins = request.available == false ? nil : source.flatMap { try? LibraryUpstream.CheckoutPins($0) }
                let comparison = request.preview.map { url in
                    Result { try LibraryUpstream.ImportedPreview(url: url, report: report.report) }
                }
                let matches = comparison.flatMap { try? $0.get() }?.matches(pins) == true
                return (report, report.status(pins: pins), comparison, matches)
            }.value
            guard !Task.isCancelled, request == self.request else { return }
            self.report = report
            self.status = status
            previewMatchesCheckout = matches
            problem = nil
            preview = nil
            previewProblem = nil
            switch comparison {
            case .success(let value): preview = value
            case .failure(let error): previewProblem = error.localizedDescription
            case nil: break
            }
        } catch {
            guard !Task.isCancelled, request == self.request else { return }
            self.report = nil
            preview = nil
            status = nil
            previewMatchesCheckout = false
            problem = error.localizedDescription
        }
    }

    private func export(
        _ id: String, decision: LibraryUpstream.Decision, rationale: String, edits: [String: LibraryUpstream.Edit],
        reviewedRequest: Request
    ) async throws -> Bool {
        guard request == reviewedRequest, let source, let report, let preview, canExport else {
            throw WorkflowError("Import a current review preview before exporting.")
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "handoff.json"
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        guard request == reviewedRequest else {
            throw WorkflowError("Review the refreshed report and preview before exporting.")
        }
        try await Task.detached(priority: .utility) {
            guard try profiles.profile(for: project)?.trustedSource == source else {
                throw WorkflowError("The trusted skills checkout has changed.")
            }
            let pins = try LibraryUpstream.CheckoutPins(source)
            let handoff = try preview.handoff(
                selecting: id, decision: decision, rationale: rationale, edits: edits,
                report: report, pins: pins)
            try LibraryUpstream.export(
                handoff, to: url, outside: [source.repository.path, source.path, project.repository.path, project.path])
        }.value
        if reviewedRequest == request {
            message = "Handoff exported. Continue with the skills checkout’s candidate, verify and apply workflow."
        }
        return true
    }
}

private struct LibraryUpstreamDecisionView: View {
    let mapping: LibraryUpstream.Preview.Mapping
    let export: (LibraryUpstream.Decision, String, [String: LibraryUpstream.Edit]) async throws -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var choice: LibraryUpstream.Decision
    @State private var rationale: String
    @State private var edits: [String: LibraryUpstream.Edit]
    @State private var newPath = ""
    @State private var newOperation: LibraryUpstream.Edit = .write
    @State private var problem: String?
    @State private var exporting = false

    init(
        mapping: LibraryUpstream.Preview.Mapping, choice: LibraryUpstream.Decision,
        export: @escaping (LibraryUpstream.Decision, String, [String: LibraryUpstream.Edit]) async throws -> Bool
    ) {
        self.mapping = mapping
        self.export = export
        _choice = State(initialValue: choice)
        _rationale = State(initialValue: choice == mapping.decision ? mapping.rationale : "")
        _edits = State(initialValue: choice == mapping.decision ? mapping.edits : [:])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Mark Reviewed").font(.title2)
            Text(verbatim: "\(mapping.id) · \(mapping.sourceSha)").textSelection(.enabled)
            Text("Export a handoff for the skills checkout’s candidate, verify and apply workflow.")
                .foregroundStyle(.secondary)
            Picker("Decision", selection: $choice) {
                ForEach(mapping.decisions, id: \.self) { decision in
                    Text(decision.title).tag(decision)
                }
            }
            if choice == .deferReview {
                Text("Defer leaves this mapping pending. Close the dialog to continue reviewing later.")
                    .foregroundStyle(.secondary)
            } else {
                TextField("Rationale", text: $rationale, axis: .vertical).lineLimit(3...6)
                    .textFieldStyle(.roundedBorder)
            }
            if choice == .adapt {
                Text(verbatim: "Place each write under OVERLAY/\(mapping.id)/ using its skill-relative path.")
                    .foregroundStyle(.secondary)
                HStack {
                    TextField("Skill-relative path", text: $newPath).textFieldStyle(.roundedBorder)
                    Picker("Operation", selection: $newOperation) {
                        ForEach(LibraryUpstream.Edit.allCases, id: \.self) { operation in
                            Text(operation.rawValue.capitalized).tag(operation)
                        }
                    }
                    Button("Add Edit") { addEdit() }.disabled(newPath.isEmpty)
                }
                ScrollView {
                    VStack(alignment: .leading) {
                        ForEach(edits.keys.sorted(), id: \.self) { path in
                            HStack {
                                Text(verbatim: "\(edits[path]?.rawValue ?? "") · \(path)")
                                Spacer()
                                Button("Remove \(path)", systemImage: "minus.circle") {
                                    edits.removeValue(forKey: path)
                                }
                                .labelStyle(.iconOnly).buttonStyle(.borderless)
                            }
                        }
                    }
                }
                .frame(maxHeight: 160)
            }
            if let problem { Text(verbatim: problem).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(choice == .deferReview ? "Done" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Export Handoff…") {
                    exporting = true
                    problem = nil
                    Task {
                        defer { exporting = false }
                        do {
                            let selectedEdits = choice == .adapt ? edits : [:]
                            try mapping.validate(choice, rationale: rationale, edits: selectedEdits)
                            if try await export(choice, rationale, selectedEdits) { dismiss() }
                        } catch {
                            problem = error.localizedDescription
                        }
                    }
                }
                .disabled(choice == .deferReview)
            }
        }
        .disabled(exporting)
        .interactiveDismissDisabled(exporting)
        .padding(20)
        .frame(width: 560)
    }

    private func addEdit() {
        guard LibraryUpstream.safeEditPath(newPath), !(newPath == "SKILL.md" && newOperation == .delete) else {
            problem = "Choose a safe path relative to the skill and retain SKILL.md."
            return
        }
        edits[newPath] = newOperation
        newPath = ""
        problem = nil
    }
}

private struct LibraryUpstreamAdaptView: View {
    @Environment(\.dismiss) private var dismiss
    @State var prompt: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Adapt with Agent").font(.title2)
            Text("Copy this prompt to a session for your personal skills checkout.")
            TextEditor(text: $prompt).font(.system(.body, design: .monospaced))
                .frame(minHeight: 250)
                .onChange(of: prompt) { copied = false }
            HStack {
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if copied { Text("Copied to Clipboard").foregroundStyle(.secondary) }
                Button("Copy Prompt") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(prompt, forType: .string)
                }
                .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 640)
    }
}
