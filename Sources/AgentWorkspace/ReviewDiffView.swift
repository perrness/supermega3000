import SwiftUI

struct ReviewDiffView: View {
    let controller: ReviewController
    let visit: UUID
    let chat: ReviewChat?
    var task: ReviewPrompt.TaskContext?
    let wrap: Bool
    @Binding var finding: Bool
    @Binding var sideBySide: Bool
    var guideLanding: ReviewController.GuideLanding? = nil
    var guideFileNavigation: UUID? = nil
    var preventionTerminal: TerminalController?
    var currentPreventionTask: (@MainActor () -> ReviewPrompt.TaskContext?)?
    var verification: VerificationController?
    @State private var prevention = ReviewPreventionPresentation()
    @State private var preventionInserting = false
    @State private var showPreventionEvidence = false
    @ViewState private var position = ReviewPosition()
    @State private var expandedCheckpoint: UUID?
    @State private var side: ReviewSource.Side?
    @State private var compactToolbar = true
    @State private var showMethods = false
    @State private var showStructure = false
    @State private var loaded: LoadedSource?
    @State private var failure: SourceFailure?
    @State private var sourceDocument: ReviewDiff?
    @State private var focusedMethod: ReviewSource.Method?
    @State private var diffAnchor: ReviewDiff.Anchor?
    @State private var sourceAnchor: ReviewDiff.Anchor?
    @State private var navigation = UUID()
    @State private var draft: Draft?
    @State private var pendingInsert: Draft?
    @State private var promptID: UUID?

    private struct Draft: Identifiable {
        let id = UUID()
        let intent: ReviewIntent
        var text: String
        var chat: ReviewChat?
        let isCurrent: @MainActor () -> Bool
    }

    private struct LoadedSource {
        let request: ReviewController.SourceRequest
        let source: ReviewSource
    }

    private struct SourceFailure {
        let request: ReviewController.SourceRequest
        let message: String
    }

    private struct SourceLoad: Equatable {
        let request: ReviewController.SourceRequest?
        let needed: Bool
    }

    var body: some View {
        let browser = controller.browser
        let request = controller.sourceRequest
        let current = loaded.flatMap { $0.request == request ? $0 : nil }
        let diff = side != nil && current != nil ? sourceDocument ?? browser.diff : browser.diff
        let source = diff.sourceSide == nil ? nil : current?.request
        let anchor = diff.sourceSide == nil ? diffAnchor : sourceAnchor
        let load = SourceLoad(request: request, needed: side != nil || showMethods || showStructure)
        VStack(spacing: 0) {
            sourceControls(
                current, problem: failure?.request == request ? failure?.message : nil,
                available: request != nil)
            Divider()
            if finding {
                ReviewFindBar(diff: diff, position: position) { finding = false }
                Divider()
            }
            if let id = browser.selection, expandedCheckpoint == id, let checkpoint = controller.checkpoints[id] {
                ReviewCheckpointPanel(controller: controller, visit: visit, file: id, checkpoint: checkpoint)
                    .id(id)
                Divider()
            }
            GeometryReader { space in
                ReviewCodeTable(
                    controller: controller, diff: diff, navigation: browser.navigation, modeNavigation: navigation,
                    landing: anchor.flatMap { $0.file == browser.selection ? diff.row(for: $0) : nil },
                    position: position,
                    width: space.size.width, wrap: diff.sourceSide == nil && sideBySide ? true : wrap,
                    sideBySide: sideBySide,
                    copy: { copy($0, in: diff, source: source) },
                    ask: chat == nil ? nil : { insert($0, in: diff, source: source) },
                    preparePrompt: { prepare($0, rows: $1, in: diff, source: source) })
            }
            .clipped()
            Divider()
            controls(diff, source: source)
        }
        .task(id: load) { await loadSource(load) }
        .task(id: guideFileNavigation) {
            await Task.yield()
            guard !Task.isCancelled, guideFileNavigation == controller.browser.navigation,
                let file = controller.browser.selection
            else { return }
            controller.browser.jump(to: file)
        }
        .task(id: guideLanding) {
            guard let guideLanding, controller.browser.navigation == guideLanding.navigation,
                controller.browser.selection == guideLanding.file
            else { return }
            changeMode(guideLanding.side, target: guideLanding.line)
        }
        .sheet(item: $prevention.draft, onDismiss: insertPrevention) { draft in
            ReviewPreventionView(draft: draft) { skill, behavior, implementation, text in
                guard !preventionInserting, prevention.draft?.id == draft.id, draft.launch.handoff.isCurrent() else {
                    return
                }
                prevention.approve(draft.id) {
                    let added = await draft.launch.insert(
                        text, prompt: skill,
                        revalidate: {
                            await controller.verifyPrevention(draft.request, visit: visit)
                        }, isLatest: { preventionInserting })
                    if added {
                        retainPrevention(draft, behavior: behavior, implementation: implementation)
                        position.receipt = "Added prompt to chat"
                    } else if controller.visit == visit {
                        controller.error =
                            "Couldn’t insert the prevention prompt. The comparison or terminal may have changed. Refresh and prepare the request again, or use Copy Prompt."
                    }
                }
            } copy: { behavior, implementation, text in
                guard !preventionInserting, prevention.draft?.id == draft.id, draft.launch.handoff.isCurrent() else {
                    return
                }
                preventionInserting = true
                Task {
                    defer { preventionInserting = false }
                    let fresh = await controller.verifyPrevention(draft.request, visit: visit)
                    guard prevention.draft?.id == draft.id, draft.launch.handoff.isCurrent() else { return }
                    guard fresh else {
                        prevention.draft = nil
                        controller.error = "The comparison changed. Refresh before copying the prevention prompt."
                        return
                    }
                    if controller.copyPrompt(text) {
                        retainPrevention(draft, behavior: behavior, implementation: implementation)
                        position.receipt = "Copied prompt"
                        prevention.draft = nil
                    }
                }
            }
        }
        .sheet(item: $draft, onDismiss: insertDraft) { draft in
            ReviewPromptEditor(
                title: draft.intent.rawValue, text: draft.text, chat: draft.chat, isCurrent: draft.isCurrent
            ) { text in
                var ready = draft
                ready.text = text
                pendingInsert = ready
                self.draft = nil
            } copy: { text in
                if controller.copyPrompt(text) {
                    position.receipt = "Copied prompt"
                    self.draft = nil
                }
            }
        }
    }

    private func sourceControls(_ current: LoadedSource?, problem: String?, available: Bool) -> some View {
        let source = current?.source
        let status = side.flatMap { side -> String? in
            if let problem { return problem + " Showing diff." }
            if !available || (source != nil && source?[side] == nil) {
                return "The \(side.rawValue.lowercased()) source is unavailable. Showing diff."
            }
            return nil
        }
        return HStack(spacing: 6) {
            Picker(
                "Review display",
                selection: Binding(
                    get: { side == nil ? sideBySide : nil },
                    set: { split in
                        guard let split else { return }
                        sideBySide = split
                        if side != nil { changeMode(nil) }
                    }
                )
            ) {
                Text("Diff").tag(false as Bool?)
                Text("Side by Side").tag(true as Bool?)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            if available {
                Button("Affected Methods", systemImage: "list.bullet.indent") { showMethods.toggle() }
                    .modifier(ReviewHeaderLabel(compact: compactToolbar))
                    .help("Affected Methods")
                    .popover(isPresented: $showMethods, arrowEdge: .bottom) { methodsPanel(current, problem: problem) }
                Button("Structural Changes", systemImage: "point.3.connected.trianglepath.dotted") {
                    showStructure.toggle()
                }
                .modifier(ReviewHeaderLabel(compact: compactToolbar))
                .help("Structural Changes")
                .popover(isPresented: $showStructure, arrowEdge: .bottom) {
                    structurePanel(current, problem: problem)
                }
                Menu {
                    ForEach(ReviewSource.Side.allCases) { version in
                        Button {
                            changeMode(version)
                        } label: {
                            Label("Read \(version.rawValue)", systemImage: side == version ? "checkmark" : "doc.text")
                        }
                    }
                    if side != nil {
                        Divider()
                        Button("Return to Diff") { changeMode(nil) }
                    }
                    if let focusedMethod {
                        Button("Show whole file") { changeMode(side) }
                            .help("Leave \(focusedMethod.name) and show the complete source")
                    }
                } label: {
                    Label(
                        side.map { "Reading " + $0.rawValue } ?? "Read verified source",
                        systemImage: side == nil ? "doc.text" : "doc.text.fill")
                }
                .modifier(ReviewHeaderLabel(compact: compactToolbar))
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help(side.map { "Reading " + $0.rawValue } ?? "Read one verified version")
            }
            if let id = controller.browser.selection, controller.checkpoints[id] != nil {
                Button(
                    expandedCheckpoint == id ? "Close changes since viewed" : "Compare changes since viewed",
                    systemImage: "clock.arrow.circlepath"
                ) {
                    expandedCheckpoint = expandedCheckpoint == id ? nil : id
                }
                .help(expandedCheckpoint == id ? "Close changes since viewed" : "Compare changes since viewed")
            }
            Spacer(minLength: 0)
            if let status {
                Image(systemName: "info.circle").foregroundStyle(.orange)
                    .accessibilityLabel(Text(verbatim: status)).help(status)
            } else if available && side != nil && source == nil {
                ProgressView().controlSize(.small).accessibilityLabel("Verifying source…").help("Verifying source…")
            } else if let side {
                ViewThatFits(in: .horizontal) {
                    Text(focusedMethod?.name ?? side.rawValue).fixedSize().foregroundStyle(.secondary)
                    Color.clear.frame(width: 0, height: 0)
                }
            }
        }
        .buttonStyle(.borderless).labelStyle(.iconOnly)
        .font(.caption).controlSize(.small).padding(.horizontal, 8).frame(height: 32)
        .onGeometryChange(for: Bool.self) {
            $0.size.width < 640
        } action: {
            compactToolbar = $0
        }
    }

    private func methodsPanel(_ current: LoadedSource?, problem: String?) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                analysisFileHeading
                if let current {
                    ForEach(ReviewSource.Side.allCases) { side in
                        changeCue(side, side == .before ? "Before · Removed lines" : "After · Added lines")
                        if let version = current.source[side] {
                            if let problem = version.methodProblem {
                                Text(problem).foregroundStyle(.secondary)
                            } else {
                                if version.methods.isEmpty {
                                    Text("No affected methods on this side.").foregroundStyle(.secondary)
                                }
                                ForEach(version.methods) { method in
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack {
                                            Button {
                                                jump(
                                                    to: version.change(in: method), side: side, request: current.request
                                                )
                                            } label: {
                                                Text(verbatim: method.name).font(.callout.weight(.semibold))
                                            }
                                            .help("Show the corresponding diff")
                                            Spacer()
                                            Button("Focus", systemImage: "scope") {
                                                guard current.request == controller.sourceRequest else { return }
                                                changeMode(side, method: method, target: method.lines.lowerBound)
                                                showMethods = false
                                            }
                                            .help("Read the complete method")
                                        }
                                        analysisPreview(method.preview)
                                        Button(lineRange(method.lines, side: side)) {
                                            jump(to: version.change(in: method), side: side, request: current.request)
                                        }
                                        .help("Show the corresponding diff")
                                    }
                                    .buttonStyle(.borderless)
                                }
                                if let line = version.firstChangeOutsideMethods {
                                    VStack(alignment: .leading, spacing: 4) {
                                        changeCue(side, "Change outside a method")
                                        if let snippet = version.snippet(at: line) { analysisPreview(snippet) }
                                        Button(lineRange(line...line, side: side)) {
                                            jump(to: line, side: side, request: current.request)
                                        }
                                        .buttonStyle(.borderless)
                                    }
                                }
                            }
                        } else {
                            Text("This side is absent.").foregroundStyle(.secondary)
                        }
                    }
                } else if let problem {
                    Text(problem).foregroundStyle(.secondary)
                } else {
                    ProgressView("Finding affected methods…")
                }
            }
            .padding(12)
        }
        .frame(width: 440, height: 340)
    }

    private func structurePanel(_ current: LoadedSource?, problem: String?) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                analysisFileHeading
                if let current {
                    switch current.source.structure {
                    case .unavailable(let reason):
                        Label("Structural analysis unavailable", systemImage: "exclamationmark.triangle")
                            .font(.headline).foregroundStyle(.orange)
                        Text(verbatim: reason)
                        Text("Use the raw diff to review changes.")
                    case .summary(let summary):
                        Label(
                            summary.kind.rawValue,
                            systemImage: summary.kind == .formatting
                                ? "text.alignleft" : "chevron.left.forwardslash.chevron.right"
                        )
                        .font(.headline)
                        if summary.renamed { Text("File renamed") }
                        Text("Review behavior and exact edits in the raw diff.").foregroundStyle(.secondary)
                        if !summary.moves.isEmpty {
                            Text("Reordered declaration candidates").fontWeight(.semibold)
                            ForEach(summary.moves.indices, id: \.self) { index in
                                let change = summary.moves[index]
                                VStack(alignment: .leading) {
                                    if let name = change.name { Text(verbatim: name).fontWeight(.semibold) }
                                    structureDetails(change, current: current, candidate: true)
                                }
                            }
                            Divider()
                        }
                        ForEach(summary.changes.indices, id: \.self) { index in
                            structureDetails(summary.changes[index], current: current, candidate: false)
                            Divider()
                        }
                        if summary.omittedChanges > 0 {
                            Text(
                                "Showing \(summary.changes.count) of \(summary.changes.count + summary.omittedChanges) edit blocks. See the diff for the rest."
                            )
                            .foregroundStyle(.secondary)
                        }
                    }
                } else if let problem {
                    Label("Structural analysis unavailable", systemImage: "exclamationmark.triangle")
                        .font(.headline).foregroundStyle(.orange)
                    Text(verbatim: problem)
                    Text("Use the raw diff to review changes.")
                } else {
                    ProgressView("Analyzing verified source…")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .frame(width: 440, height: 340)
    }

    private var analysisFileHeading: some View {
        let file = controller.browser.current
        let name = file?.name ?? "Selected file"
        let split = name.lastIndex(of: "/")
        let basename = split.map { String(name[name.index(after: $0)...]) } ?? name
        return VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: ReviewFile.display(basename))
                .font(.headline)
                .lineLimit(1).truncationMode(.middle)
            if let oldName = file?.oldName {
                Text(verbatim: ReviewFile.display(oldName) + " → " + ReviewFile.display(name))
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.head)
            } else if let split {
                Text(verbatim: ReviewFile.display(String(name[..<split])))
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.head)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func analysisPreview(_ snippet: String) -> some View {
        Text(verbatim: snippet)
            .font(.caption.monospaced())
            .lineLimit(3).truncationMode(.tail)
            .textSelection(.enabled)
            .padding(5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 4))
    }

    private func changeCue(_ side: ReviewSource.Side, _ title: String) -> some View {
        Label(title, systemImage: side == .before ? "minus" : "plus")
            .font(.caption.weight(.medium))
            .foregroundStyle(Color(nsColor: side == .before ? ReviewCodeStyle.deletion : ReviewCodeStyle.addition))
    }

    private func lineRange(_ lines: ClosedRange<Int>, side: ReviewSource.Side) -> String {
        let first = lines.lowerBound
        let last = lines.upperBound
        return first == last ? "\(side.rawValue) line \(first)" : "\(side.rawValue) lines \(first)–\(last)"
    }

    private func structureDetails(_ change: ReviewStructure.Change, current: LoadedSource, candidate: Bool) -> some View
    {
        VStack(alignment: .leading, spacing: 6) {
            structureLocation(change.before, side: .before, current: current, candidate: candidate)
            structureLocation(change.after, side: .after, current: current, candidate: candidate)
        }
    }

    @ViewBuilder
    private func structureLocation(
        _ location: ReviewStructure.Location?, side: ReviewSource.Side, current: LoadedSource, candidate: Bool
    ) -> some View {
        if let location, let version = current.source[side] {
            VStack(alignment: .leading, spacing: 4) {
                changeCue(side, candidate ? side.rawValue : (side == .before ? "Removed source" : "Added source"))
                if !candidate {
                    ForEach(version.methods.filter { $0.lines.overlaps(location.lines) }) { method in
                        Button {
                            jump(
                                to: max(method.lines.lowerBound, location.landing), side: side, request: current.request
                            )
                        } label: {
                            Text(verbatim: method.name).font(.callout.weight(.semibold))
                        }
                        .buttonStyle(.borderless)
                        .help(method.preview)
                    }
                }
                if let snippet = location.preview ?? version.snippet(in: location.lines) {
                    analysisPreview(snippet)
                }
                Button(lineRange(location.lines, side: side)) {
                    jump(to: location.landing, side: side, request: current.request)
                }
                .buttonStyle(.borderless)
                .help("Show line \(location.landing) in the diff")
            }
        }
    }

    private func currentAnchor(_ diff: ReviewDiff, side: ReviewSource.Side) -> ReviewDiff.Anchor? {
        guard let file = controller.browser.selection,
            let row = position.table?.coordinator?.visibleAnchor(preferring: side)
        else { return nil }
        return diff.anchor(at: row, file: file, preferring: side)
    }

    private func changeMode(_ next: ReviewSource.Side?, method: ReviewSource.Method? = nil, target: Int? = nil) {
        finding = false
        let browser = controller.browser
        if let document = sourceDocument, position.document == document.id {
            sourceAnchor = currentAnchor(document, side: next ?? .after)
        } else if let next {
            diffAnchor = currentAnchor(browser.diff, side: next)
            sourceAnchor = diffAnchor
        }
        if let next, let target, let file = browser.selection {
            sourceAnchor = ReviewDiff.Anchor(file: file, side: next, line: target)
        } else if let next, let anchor = sourceAnchor, anchor.side != next,
            let patch = browser.previews[anchor.file]
        {
            let rows = (patch.fullFile ?? patch.changes).lines
            var closest: (line: Int, distance: Int)?
            for row in rows {
                guard let from = anchor.side.number(row), let to = next.number(row) else { continue }
                let distance = abs(from - anchor.line)
                if distance < (closest?.distance ?? Int.max) {
                    closest = (to, distance)
                    if distance == 0 { break }
                }
            }
            if let closest {
                sourceAnchor = ReviewDiff.Anchor(file: anchor.file, side: next, line: closest.line)
            }
        }
        side = next
        focusedMethod = method
        updateSourceDocument()
        navigation = UUID()
    }

    private func jump(to line: Int, side: ReviewSource.Side, request: ReviewController.SourceRequest) {
        guard request == controller.sourceRequest, let file = controller.browser.selection else { return }
        finding = false
        diffAnchor = ReviewDiff.Anchor(file: file, side: side, line: line, exact: true)
        self.side = nil
        focusedMethod = nil
        sourceDocument = nil
        showMethods = false
        showStructure = false
        controller.browser.jump(to: file)
        navigation = UUID()
    }

    private func updateSourceDocument() {
        guard let side, let loaded, loaded.request == controller.sourceRequest,
            let version = loaded.source[side], let file = controller.browser.current,
            let root = controller.browser.root
        else {
            sourceDocument = nil
            return
        }
        sourceDocument = ReviewDiff(root: root, file: file, source: version.focus(focusedMethod))
    }

    private func loadSource(_ load: SourceLoad) async {
        guard let request = load.request, load.needed, loaded?.request != request else { return }
        loaded = nil
        focusedMethod = nil
        sourceDocument = nil
        failure = nil
        do {
            let source = try await controller.source(request)
            guard !Task.isCancelled, controller.sourceRequest == request else { return }
            loaded = LoadedSource(request: request, source: source)
            updateSourceDocument()
        } catch {
            guard !Task.isCancelled, controller.sourceRequest == request else { return }
            failure = SourceFailure(
                request: request,
                message: (error as? WorkspaceError)?.message
                    ?? "Source could not be verified. Refresh and use the diff.")
        }
    }

    private func controls(_ diff: ReviewDiff, source: ReviewController.SourceRequest?) -> some View {
        let selection = position.document == diff.id ? position.selection : IndexSet()
        return HStack(spacing: 9) {
            if diff.hunks.count > 1 {
                HStack(spacing: 6) {
                    Button("Previous hunk", systemImage: "chevron.up") { position.move(-1, in: diff) }
                        .disabled(position.hunk == 0).help("Previous change")
                    Button("Next hunk", systemImage: "chevron.down") { position.move(1, in: diff) }
                        .disabled(position.hunk + 1 >= diff.hunks.count).help("Next change")
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
            }
            if let receipt = position.receipt {
                Label(receipt, systemImage: "checkmark").foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if selection.isEmpty {
                ViewThatFits(in: .horizontal) {
                    Text("Drag or Shift-click to select lines")
                    Text("Select lines")
                    Color.clear.frame(width: 0, height: 0)
                }
                .foregroundStyle(.secondary)
            } else if selection.count < 1000,
                let reference = controller.selectionText(
                    selection, in: diff, visit: visit, includeCode: false, source: source)
            {
                Text(verbatim: reference).font(.caption.monospaced())
                    .lineLimit(1).truncationMode(.middle).help(reference)
            } else {
                Text("\(selection.count) selected").monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if let context = controller.context, let evidence = verification?.preventionEvidence[context] {
                Button("Prevention Evidence", systemImage: "checklist") { showPreventionEvidence = true }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help("Inspect the original example and subsequent verification")
                    .popover(isPresented: $showPreventionEvidence) {
                        let current = controller.prevention(selection, in: diff, visit: visit, source: source)
                        ReviewPreventionEvidenceView(
                            evidence: evidence,
                            run: evidence.request.observedRun(in: verification?.completed ?? [:], after: evidence.date),
                            canImplement: evidence.request.checkout != nil && current == evidence.request
                                && !preventionInserting
                        ) {
                            showPreventionEvidence = false
                            preparePrevention(
                                selection, in: diff, source: source,
                                selectionIsCurrent: selectionGuard(selection, in: diff, source: source),
                                previous: evidence)
                        }
                    }
            }
            Button("Copy with line numbers", systemImage: "doc.on.doc") { copy(selection, in: diff, source: source) }
                .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(selection.isEmpty)
                .help("Copy code with file paths and line numbers (⌘C)")
            Menu("Review Actions", systemImage: "ellipsis.bubble") {
                ForEach(ReviewIntent.allCases) { intent in
                    Button(intent.rawValue) { prepare(intent, rows: selection, in: diff, source: source) }
                }
            }
            .fixedSize().disabled(selection.isEmpty)
            .help("Prepare a prompt about the selection (⇧⌘L)")
            if chat != nil {
                Button("Add to Chat", systemImage: "text.bubble") { insert(selection, in: diff, source: source) }
                    .buttonStyle(.borderedProminent).disabled(selection.isEmpty)
                    .workspaceShortcut(ContextShortcut.insertReference)
                    .help("Insert the selected paths and line numbers in the current prompt without submitting (⌘L)")
                    .fixedSize()
            }
        }
        .font(.caption).controlSize(.small).padding(.horizontal, 12).frame(height: 38).background(.bar)
        .task(id: position.receipt) {
            guard position.receipt != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            position.receipt = nil
        }
    }

    private func copy(_ rows: IndexSet, in diff: ReviewDiff, source: ReviewController.SourceRequest?) {
        if controller.copyLines(rows, in: diff, visit: visit, source: source) { position.receipt = "Copied" }
    }

    private func selectionGuard(
        _ rows: IndexSet, in diff: ReviewDiff, source: ReviewController.SourceRequest?
    ) -> @MainActor () -> Bool {
        let revision = position.selectionRevision
        let browserNavigation = controller.browser.navigation
        let modeNavigation = navigation
        return {
            !Task.isCancelled && position.selectionRevision == revision
                && position.table?.rawSelection == rows
                && position.table?.reviewDocument == diff.id
                && controller.browser.navigation == browserNavigation && navigation == modeNavigation
                && controller.isCurrentSelectionDocument(diff, visit: visit, source: source)
        }
    }

    private func prepare(
        _ intent: ReviewIntent, rows: IndexSet, in diff: ReviewDiff, source: ReviewController.SourceRequest?
    ) {
        let isCurrent = selectionGuard(rows, in: diff, source: source)
        guard isCurrent() else { return }
        if intent == .preventRecurrence {
            preparePrevention(rows, in: diff, source: source, selectionIsCurrent: isCurrent)
            return
        }
        guard
            let text = controller.selectionPrompt(
                intent, rows: rows, in: diff, visit: visit, source: source, task: task)
        else {
            controller.error = "Couldn’t prepare the selected lines. Try a smaller selection or refresh the comparison."
            return
        }
        let prepared = Draft(intent: intent, text: text, chat: chat, isCurrent: isCurrent)
        promptID = prepared.id
        draft = prepared
    }

    private func preparePrevention(
        _ rows: IndexSet, in diff: ReviewDiff, source: ReviewController.SourceRequest?,
        selectionIsCurrent: @escaping @MainActor () -> Bool, previous: ReviewPreventionEvidence? = nil
    ) {
        guard !preventionInserting, selectionIsCurrent() else { return }
        guard let request = controller.prevention(rows, in: diff, visit: visit, source: source) else {
            controller.error =
                "Couldn’t prepare the selected example. Try a smaller selection or refresh the comparison."
            return
        }
        guard previous == nil || request == previous?.request else { return }
        let terminal = preventionTerminal
        let connection = terminal?.connectionID
        let terminalContext = terminal?.reviewContext
        let matching =
            request.checkout != nil && request.checkout == terminalContext?.checkout.map(LibraryCheckout.init)
            && request.context == terminalContext
        let destination = matching && chat != nil ? terminal?.skillChat : nil
        let problem: String?
        if request.checkout == nil {
            problem = "This selection spans checkouts. Copy the analysis prompt or select lines in a single checkout."
        } else if destination == nil {
            problem = "Choose an attached Codex or Copilot terminal in the reviewed checkout to insert this prompt."
        } else {
            problem = nil
        }
        let launch = SkillLaunch(
            checkout: request.checkout, issue: nil,
            taskTitle: task?.title ?? "Local review",
            handoff: GuardedPromptHandoff(chat: destination) {
                selectionIsCurrent() && controller.isCurrentPrevention(request, visit: visit)
                    && terminal?.connectionID == connection && terminal?.reviewContext == terminalContext
                    && (currentPreventionTask.map { $0() == task } ?? true)
            })
        prevention.draft = ReviewPreventionDraft(
            request: request, launch: launch, destinationProblem: problem, previous: previous)
    }

    private func retainPrevention(
        _ draft: ReviewPreventionDraft, behavior: ReviewPrevention.Behavior,
        implementation: ReviewPrevention.Implementation?
    ) {
        verification?.retainPrevention(
            ReviewPreventionEvidence(
                request: draft.request, behavior: behavior,
                date: draft.previous?.date ?? Date(), implementation: implementation))
    }

    private func insertPrevention() {
        guard let send = prevention.dismissed() else { return }
        preventionInserting = true
        Task {
            defer { preventionInserting = false }
            await send()
        }
    }

    private func insertDraft() {
        guard let outgoing = pendingInsert else { return }
        pendingInsert = nil
        Task {
            guard promptID == outgoing.id, outgoing.isCurrent(), let chat = outgoing.chat,
                controller.context?.sessionID == chat.sessionID
            else { return }
            let added = try? await chat.insert(outgoing.text, asPrompt: true) {
                promptID == outgoing.id && outgoing.isCurrent()
            }
            guard promptID == outgoing.id, outgoing.isCurrent() else { return }
            if added == true {
                position.receipt = "Added prompt to chat"
            } else if draft == nil {
                draft = Draft(intent: outgoing.intent, text: outgoing.text, chat: nil, isCurrent: outgoing.isCurrent)
            }
        }
    }

    private func insert(_ rows: IndexSet, in diff: ReviewDiff, source: ReviewController.SourceRequest?) {
        let isCurrent = selectionGuard(rows, in: diff, source: source)
        guard let chat, isCurrent() else { return }
        Task {
            guard isCurrent(), controller.context?.sessionID == chat.sessionID,
                let text = controller.selectionText(rows, in: diff, visit: visit, includeCode: false, source: source)
            else { return }
            let added = try? await chat.insert(text, isCurrent: isCurrent)
            guard isCurrent() else { return }
            if added == true {
                position.receipt = "Added to chat"
            } else {
                controller.error = "Couldn’t add the selection. Check that the agent is attached and try again."
            }
        }
    }
}

private struct ReviewCheckpointPanel: View {
    let controller: ReviewController
    let visit: UUID
    let file: UUID
    let checkpoint: ReviewCheckpoint

    @State private var difference: ReviewCheckpointDifference?
    @State private var unavailable = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                if let difference {
                    Text("Last viewed \(difference.viewedAt.formatted())").foregroundStyle(.secondary)
                    if difference.sides.contains(where: { $0.patch == nil }) {
                        Text(
                            "Earlier comparison contents are unavailable for one or more sides. Re-review the full diff below."
                        )
                        .foregroundStyle(.orange)
                    }
                    ForEach(difference.sides) { side in
                        Text(side.title).fontWeight(.semibold)
                        Text(verbatim: "Viewed  " + describe(side.previous, at: side.previousPath))
                        Text(verbatim: "Current " + describe(side.current, at: side.currentPath))
                        if let viewed = side.viewedLineEndings, let current = side.currentLineEndings, viewed != current
                        {
                            Text(verbatim: "Viewed line endings · " + viewed)
                            Text(verbatim: "Current line endings · " + current)
                        }
                        if let patch = side.patch {
                            if patch.changes.lines.isEmpty {
                                Text("No text changes").foregroundStyle(.secondary)
                            }
                            ForEach(Array(patch.changes.lines.enumerated()), id: \.offset) { _, line in
                                Text(verbatim: line.sign + line.displayText)
                                    .foregroundStyle(
                                        line.old == nil && line.new != nil
                                            ? .green
                                            : (line.old != nil && line.new == nil ? .red : .primary))
                            }
                        }
                    }
                } else if unavailable {
                    Label(
                        "Changes since viewed are unavailable. Refresh and re-review the full diff.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .foregroundStyle(.orange)
                } else {
                    ProgressView("Comparing with viewed versions…").controlSize(.small)
                }
            }
            .font(.caption.monospaced()).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }
        .frame(height: 200)
        .task(id: checkpoint) {
            difference = nil
            unavailable = false
            do {
                let result = try await controller.changesSinceViewed(file, visit: visit)
                if !Task.isCancelled { difference = result }
            } catch is CancellationError {
                if !Task.isCancelled { unavailable = true }
            } catch {
                if !Task.isCancelled { unavailable = true }
            }
        }
    }

    private func describe(_ version: ReviewBlob?, at path: Data) -> String {
        let name = ReviewFile.display(String(decoding: path, as: UTF8.self))
        return version.map { name + " · " + $0.mode + " · " + $0.oid } ?? name + " · Absent"
    }
}

private struct ReviewFindBar: View {
    let diff: ReviewDiff
    let position: ReviewPosition
    let close: () -> Void
    @FocusState private var focused: Bool
    @ViewState private var query = ""
    @ViewState private var matches: [Int] = []
    @ViewState private var index = 0

    var body: some View {
        HStack {
            TextField("Find in displayed lines", text: $query)
                .textFieldStyle(.roundedBorder).focused($focused).disableAutocorrection(true)
                .onSubmit { select(index + 1) }
                .onExitCommand(perform: close)
            if !query.isEmpty {
                Text(matches.isEmpty ? "No matches" : "\(index + 1) of \(matches.count)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Button("Previous match", systemImage: "chevron.up") { select(index - 1) }
                .workspaceShortcut(ContextShortcut.previousMatch).disabled(matches.isEmpty)
            Button("Next match", systemImage: "chevron.down") { select(index + 1) }
                .workspaceShortcut(ContextShortcut.nextMatch).disabled(matches.isEmpty)
            Button("Close find", systemImage: "xmark", action: close).buttonStyle(.borderless)
        }
        .labelStyle(.iconOnly).controlSize(.small).padding(8)
        .onAppear { focused = true }
        .task(id: [query, diff.id.uuidString]) {
            matches = []
            guard !query.isEmpty else { return }
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            let search = Task.detached { [diff, query] in diff.matches(query) }
            let results = await withTaskCancellationHandler {
                await search.value
            } onCancel: {
                search.cancel()
            }
            guard !Task.isCancelled else { return }
            matches = results
            select(0)
        }
    }

    private func select(_ next: Int) {
        guard let table = position.table, !matches.isEmpty else { return }
        index = (next + matches.count) % matches.count
        let row = matches[index]
        guard row < diff.count else { return }
        table.coordinator?.reveal(row, selecting: true)
    }
}

@MainActor @Observable
final class ReviewPosition {
    var selection = IndexSet() {
        didSet { if selection != oldValue { selectionRevision = UUID() } }
    }
    private(set) var selectionRevision = UUID()
    var document: UUID?
    var hunk = 0
    var receipt: String?
    @ObservationIgnored weak var table: ReviewCodeTable.Table?

    func move(_ delta: Int, in diff: ReviewDiff) {
        guard diff.hunks.indices.contains(hunk + delta), let table else { return }
        hunk += delta
        table.coordinator?.reveal(diff.hunks[hunk], selecting: false)
    }
}
