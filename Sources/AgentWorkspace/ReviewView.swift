import SwiftUI

struct ReviewView: View {
    let controller: ReviewController
    let context: ReviewContext
    var terminal: TerminalController?
    var chat: ReviewChat?
    var task: ReviewPrompt.TaskContext?
    var guideIssue: ReviewRequirements.Issue = .none

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.workspacePalette) private var palette
    @ViewState private var compactCheckoutPicker = false
    @ViewState private var details = false
    @ViewState private var finding = false
    @State private var guiding = false
    @State private var guideLanding: ReviewController.GuideLanding?
    @State private var guideFileNavigation: UUID?
    @AppStorage("reviewWrapLines") private var wrap = true

    var body: some View {
        let choices = terminal?.reviewChoices(for: context) ?? SessionReviewChoices(context: context, inventory: nil)
        let active = scenePhase == .active && controller.context == context && !controller.comparisons.isEmpty
        let target = active ? ReviewMonitor.Target(controller) : nil
        VStack(spacing: 0) {
            if controller.context == context {
                GeometryReader { space in
                    header(compact: space.size.width < 420)
                }
                .frame(height: 44)
                Divider()
                if context.sessionID != nil, !choices.alternatives.isEmpty || controller.usingSessionWorktree {
                    sessionCheckoutPicker(choices)
                    Divider()
                }
                if !controller.comparisons.isEmpty {
                    ReviewComparisonPicker(controller: controller).id(controller.visit)
                    Divider()
                }
                if controller.canRequestGuide || controller.guideRequest != nil || guiding {
                    HStack {
                        Picker("Review mode", selection: $guiding) {
                            Text("All Files").tag(false)
                            Text("Guide").tag(true)
                        }
                        .pickerStyle(.segmented).labelsHidden().fixedSize()
                        Spacer()
                    }
                    .controlSize(.small).padding(.horizontal, 12).padding(.vertical, 5)
                    Divider()
                }
                if let error = controller.error {
                    HStack {
                        ReviewWarning(error)
                        Spacer()
                        Button("Dismiss", systemImage: "xmark") { controller.error = nil }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                    .padding(10)
                }
                if guiding {
                    ReviewGuideView(controller: controller,
                        chat: chat?.sessionID == context.sessionID ? chat : nil, task: task
                    ) { change in
                        guard controller.openGuideChange(change) else { return }
                        guideLanding = nil
                        guideFileNavigation = controller.browser.navigation
                        guiding = false
                    } showAnchor: { anchor, criterion in
                        guard let landing = controller.openGuideAnchor(anchor, criterion: criterion) else { return }
                        guideLanding = landing
                        guideFileNavigation = nil
                        guiding = false
                    }
                } else {
                    content
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background { WorkspaceCanvas() }
        .onChange(of: guideIssue, initial: true) { controller.guideIssue = guideIssue }
        .task(id: context) {
            finding = false
            guiding = false
            guideLanding = nil
            guideFileNavigation = nil
            await controller.open(context) { isCurrent in
                await terminal?.initialReviewCheckout(for: context, isCurrent: isCurrent)
            }
        }
        .task(id: target) {
            if let target { await ReviewMonitor().watch(target, controller: controller) }
        }
        .onDisappear { if controller.context == context { controller.leave() } }
    }

    private func sessionCheckoutPicker(_ choices: SessionReviewChoices) -> some View {
        let visit = controller.visit
        let choice = controller.primaryCheckout
        let selectedPath = choice.map { ReviewFile.display($0.path) } ?? "Launched checkout"
        let selectedBranch = controller.snapshot.map { $0.target.branch ?? "Detached HEAD" }
            ?? (controller.usingSessionWorktree ? nil : choices.launch?.branch)
        let selectedLabel = selectedBranch.map { ReviewFile.display($0) + " · " + selectedPath } ?? selectedPath
        return HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.branch").foregroundStyle(palette.accent)
            Text("Review checkout").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .fixedSize()
            Menu {
                Button {
                    Task { await controller.chooseSessionCheckout(nil, visit: visit) }
                } label: {
                    let label = choices.launch.map { SessionReviewChoices.Choice(location: $0, evidence: nil).label }
                        ?? context.checkout.map { ReviewFile.display($0.path) }
                    Label(
                        label.map { "Launched checkout · " + $0 } ?? "Launched checkout",
                        systemImage: controller.usingSessionWorktree ? "location" : "checkmark")
                }
                ForEach(choices.alternatives) { alternative in
                    Button {
                        Task { await controller.chooseSessionCheckout(alternative.location, visit: visit) }
                    } label: {
                        Label(
                            alternative.label,
                            systemImage: choice.map(alternative.location.matchesCheckout) == true
                                ? "checkmark" : "arrow.triangle.branch")
                    }
                }
            } label: {
                Text(verbatim: choices.compactLabel(for: choice?.path))
                    .lineLimit(1).truncationMode(.middle)
            }
            .controlSize(.small)
            .accessibilityLabel("Review checkout")
            .accessibilityValue(Text(verbatim: selectedLabel))
            .help(selectedLabel)
            if controller.usingSessionWorktree, controller.stale != nil {
                Group {
                    if compactCheckoutPicker {
                        Image(systemName: "exclamationmark.circle")
                            .accessibilityLabel("Unavailable")
                            .help("Unavailable")
                    } else {
                        Label("Unavailable", systemImage: "exclamationmark.circle")
                    }
                }
                .font(.caption).foregroundStyle(.secondary).fixedSize()
            }
            Spacer(minLength: 0)
            if controller.usingSessionWorktree {
                Button("Back to Launch", systemImage: "arrow.uturn.backward") {
                    Task { await controller.chooseSessionCheckout(nil, visit: visit) }
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless).fixedSize()
                .help("Back to launched checkout")
            }
        }
        .disabled(controller.busy)
        .padding(.horizontal, 12).padding(.vertical, 5)
        .onGeometryChange(for: Bool.self) { $0.size.width < 420 } action: { compact in
            compactCheckoutPicker = compact
        }
        .background(palette.accent.opacity(0.055))
    }

    private func header(compact: Bool) -> some View {
        let comparison = controller.selectedComparison
        let browser = controller.browser
        let visit = controller.visit
        let request = browser.loadRequest
        return HStack(spacing: compact ? 5 : 10) {
            if let comparison, comparison.problem == nil, let snapshot = comparison.snapshot {
                let branch = ReviewFile.display(snapshot.target.branch ?? "Detached HEAD")
                Button {
                    details.toggle()
                } label: {
                    HStack(spacing: 5) {
                        if !compact { Image(systemName: "arrow.triangle.branch") }
                        Text(verbatim: branch).font(.callout.monospaced().weight(.medium))
                            .lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(palette.accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help("\(ReviewFile.display(comparison.id)) · Show checkout details")
                .popover(isPresented: $details) {
                    ReviewLocation(snapshot: snapshot, checked: comparison.checked).padding().frame(width: 400)
                }
            } else {
                Text("Working tree").font(.headline).lineLimit(1)
            }
            Spacer(minLength: 0)
            if let index = browser.index {
                let viewed = browser.currentIsViewed
                let action = viewed ? "Next unviewed change" : "Mark viewed and go to next unviewed change"
                HStack(spacing: compact ? 4 : 6) {
                    Button("Previous file", systemImage: "chevron.left") { controller.browser.step(-1) }
                        .workspaceShortcut(ContextShortcut.previousFile)
                        .disabled(index == 0).help("Previous file (⌥⌘↑)")
                    Text("\(index + 1) / \(browser.matches.count)").font(.caption.monospacedDigit()).fixedSize()
                    Button("Next file", systemImage: "chevron.right") { controller.browser.step(1) }
                        .workspaceShortcut(ContextShortcut.nextFile)
                        .disabled(index + 1 == browser.matches.count).help("Next file (⌥⌘↓)")
                    Button(action, systemImage: viewed ? "arrow.right.circle" : "checkmark.circle") {
                        guard let id = browser.selection else { return }
                        Task { await controller.markViewedAndAdvance(id, visit: visit) }
                    }
                    .workspaceShortcut(ContextShortcut.markViewed)
                    .disabled(browser.viewedCount == browser.changeCount || controller.marking != nil
                        || (!viewed && browser.selection.map { !controller.canMarkViewed($0) } == true))
                    .help("\(action) (⇧⌘↩)")
                }
                Divider().frame(height: 16)
                Button("Wrap lines", systemImage: "return") { wrap.toggle() }
                    .foregroundStyle(wrap ? palette.accent : Color.secondary)
                    .workspaceShortcut(ContextShortcut.wrap)
                    .help(wrap ? "Turn off line wrapping (⌥Z)" : "Wrap long lines (⌥Z)")
                    .accessibilityValue(wrap ? "On" : "Off")
                Button("Find in diff", systemImage: "magnifyingglass") { finding.toggle() }
                    .workspaceShortcut(ContextShortcut.find).help("Find in displayed lines (⌘F)")
            }
            if controller.busy {
                ProgressView().controlSize(.small)
            } else {
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task {
                        guard controller.context == context, controller.visit == visit else { return }
                        await controller.refresh(visit: visit)
                    }
                }
                .workspaceShortcut(ContextShortcut.refreshReview).help("Refresh comparison (⌘R)")
                .disabled(context.checkout == nil)
            }
            if let totals = controller.selectedLineTotals {
                switch totals {
                case .pending:
                    if !controller.busy {
                        ProgressView().controlSize(.small).accessibilityLabel("Counting changed lines")
                    }
                case .ready(let stats, let unavailable):
                    HStack(spacing: 4) {
                        ReviewLineCounts(stats: stats)
                        if unavailable > 0 {
                            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                                .accessibilityLabel("Incomplete line counts")
                        }
                    }
                    .help(unavailable == 0
                        ? "All lines added and removed in this comparison"
                        : "Partial total. Some changes could not be counted.")
                }
            }
        }
        .buttonStyle(.borderless).labelStyle(.iconOnly)
        .controlSize(compact ? .small : .regular)
        .padding(.horizontal, compact ? 6 : 12).frame(maxHeight: .infinity)
        .background { WorkspaceBanner() }
        .background(.bar)
        .task(id: [request.uuidString, comparison?.id ?? ""]) {
            await controller.loadPreviews(visit: visit, request: request)
        }
    }

    @ViewBuilder private var content: some View {
        let browser = controller.browser
        let visit = controller.visit
        if !browser.matches.isEmpty {
            ReviewDiffView(controller: controller, visit: visit,
                chat: chat?.sessionID == context.sessionID ? chat : nil, task: task, wrap: wrap,
                finding: $finding, guideLanding: guideLanding, guideFileNavigation: guideFileNavigation)
                .id(visit)
        } else if controller.busy {
            ProgressView("Reading changes…").controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if context.checkout == nil {
            if context.sessionID != nil {
                ContentUnavailableView(
                    "Session checkout unavailable", systemImage: "folder.badge.questionmark",
                    description: Text("Check the session’s original repository or worktree."))
            } else {
                ContentUnavailableView(
                    "Choose a repository", systemImage: "folder",
                    description: Text("Open a repository or select a session to review local changes."))
            }
        } else if let problem = controller.comparisons.compactMap(\.problem).first {
            ContentUnavailableView(
                "Cannot read changes", systemImage: "exclamationmark.triangle",
                description: Text(verbatim: problem))
        } else if browser.hideViewed && browser.viewedCount > 0 {
            ContentUnavailableView {
                Label(
                    browser.hasPathOrStatusFilter ? "All matching changes viewed" : "All changes viewed",
                    systemImage: "checkmark.circle")
            } actions: {
                Button("Show viewed changes") { controller.browser.hideViewed = false }
            }
        } else if browser.filtering && controller.comparisons.contains(where: { $0.snapshot?.files.isEmpty == false }) {
            ContentUnavailableView {
                Label("No matching files", systemImage: "magnifyingglass")
            } actions: {
                Button("Clear filters") { controller.browser.clearFilters() }
            }
        } else {
            ContentUnavailableView {
                Label(
                    controller.comparisons.contains { $0.branchRequest != nil } ? "No changes to review" : "Working tree clean",
                    systemImage: "checkmark.circle")
            } description: {
                if controller.comparisons.contains(where: { $0.branchRequest?.includeWorkingTree == false }) {
                    Text("Turn on Include working tree to review uncommitted edits in Branch Review.")
                } else {
                    Text("New edits will appear here automatically.")
                }
            }
        }
    }
}

private struct ReviewWarning: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Label {
            Text(verbatim: text).textSelection(.enabled)
        } icon: {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
    }
}

private struct ReviewLocation: View {
    let snapshot: ReviewSnapshot
    let checked: Date?

    var body: some View {
        let target = snapshot.target
        VStack(alignment: .leading, spacing: 8) {
            Text(snapshot.branch == nil ? "Local Changes" : "Branch Review").font(.headline)
            if let checked { Text("Last checked \(checked.formatted())").foregroundStyle(.secondary) }
            value("Repository", target.checkout.repository.path)
            if let tree = target.checkout.managed {
                value("Worktree", tree.path)
                if target.branch != tree.branch { ReviewWarning("Different from the saved branch \(tree.branch).") }
            }
            if let linked = target.checkout.linked { value("Worktree", linked.path) }
            value("Branch", target.branch ?? "Detached HEAD")
            value("HEAD", target.unborn ? "No commits yet" : target.head)
            if let branch = snapshot.branch {
                value("Base ref", branch.request.name)
                value("Merge base", branch.mergeBase)
                Text(branch.explanation).font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Unstaged edits compare disk with the index. Staged edits compare the index with HEAD. Untracked files appear separately.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func value(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).foregroundStyle(.secondary)
            Text(verbatim: ReviewFile.display(text)).font(.caption.monospaced())
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ReviewComparisonPicker: View {
    let controller: ReviewController
    @State private var checkoutPath: String?
    @State private var pickingBase = false
    @State private var baseRefs: [Data]?
    @State private var baseProblem: String?
    @State private var clearingCheckpoints = false

    var body: some View {
        if let comparison = controller.comparisons.first(where: { $0.id == checkoutPath }) ?? controller.selectedComparison {
            let checkout = comparison.checkout
            let request = comparison.branchRequest
            let visit = controller.visit
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    if controller.comparisons.count > 1 {
                        Picker("Comparison checkout", selection: Binding(
                            get: { comparison.id }, set: { checkoutPath = $0 }
                        )) {
                            ForEach(controller.comparisons) { item in
                                Text(verbatim: controller.label(for: item.checkout)).tag(item.id)
                            }
                        }
                        .labelsHidden().frame(maxWidth: 150)
                    }
                    Button(request == nil ? "Local Changes" : "Branch Review", systemImage: "chevron.down") {
                        checkoutPath = comparison.id
                        baseRefs = nil
                        baseProblem = nil
                        pickingBase.toggle()
                    }
                    .accessibilityLabel("Review comparison")
                    .accessibilityValue(request == nil ? "Local Changes" : "Branch Review")
                    .popover(isPresented: $pickingBase) {
                        VStack(alignment: .leading, spacing: 8) {
                            Button("Local Changes") { choose(nil, checkout: checkout, visit: visit) }
                                .disabled(request == nil)
                            Divider()
                            Text("Branch Review base").font(.headline)
                            if let baseRefs {
                                if baseRefs.isEmpty {
                                    Text("No local base refs are available.").foregroundStyle(.secondary)
                                } else {
                                    ScrollView {
                                        LazyVStack(alignment: .leading, spacing: 4) {
                                            ForEach(baseRefs, id: \.self) { ref in
                                                let option = ReviewBranchRequest(
                                                    ref: ref, includeWorkingTree: request?.includeWorkingTree ?? false)
                                                Button {
                                                    choose(option, checkout: checkout, visit: visit)
                                                } label: {
                                                    Text(verbatim: ReviewFile.display(option.name)).font(.caption.monospaced())
                                                        .frame(maxWidth: .infinity, alignment: .leading)
                                                }
                                                .buttonStyle(.borderless)
                                                .disabled(request == option)
                                            }
                                        }
                                    }
                                    .frame(maxHeight: 260)
                                }
                            } else if let baseProblem {
                                Text(verbatim: baseProblem).foregroundStyle(.orange)
                            } else {
                                ProgressView("Reading local refs…").controlSize(.small)
                            }
                        }
                        .padding().frame(width: 340)
                        .task(id: checkout) {
                            do {
                                let refs = try await controller.baseRefs(for: checkout)
                                if !Task.isCancelled { baseRefs = refs }
                            } catch {
                                if !Task.isCancelled { baseProblem = error.localizedDescription }
                            }
                        }
                    }
                    if let request {
                        Toggle("Include working tree", isOn: Binding(
                            get: { request.includeWorkingTree },
                            set: { value in
                                var updated = request
                                updated.includeWorkingTree = value
                                choose(updated, checkout: checkout, visit: visit)
                            }))
                    }
                    Spacer(minLength: 0)
                    Menu("Review options", systemImage: "ellipsis.circle") {
                        Button("Clear all local review checkpoints…", role: .destructive) { clearingCheckpoints = true }
                    }
                    .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("Review options")
                    .confirmationDialog("Clear all local review checkpoints?", isPresented: $clearingCheckpoints) {
                        Button("Clear Checkpoints", role: .destructive) { controller.clearCheckpoints() }
                    } message: {
                        Text("This clears viewed marks and saved versions for every checkout and session.")
                    }
                }
                .disabled(controller.busy)
                if let request {
                    Text(verbatim: "Base · " + ReviewFile.display(request.name))
                        .lineLimit(1).truncationMode(.middle)
                        .help(ReviewFile.display(request.name))
                    if comparison.problem == nil, let branch = comparison.snapshot?.branch {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 12) {
                                Text(verbatim: "Merge base " + branch.mergeBase)
                                Text(verbatim: "HEAD " + branch.head)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: "Merge base " + branch.mergeBase)
                                Text(verbatim: "HEAD " + branch.head)
                            }
                        }
                        .font(.caption.monospaced()).textSelection(.enabled)
                        Text(branch.explanation).foregroundStyle(.secondary)
                    } else if let problem = comparison.problem {
                        Text(verbatim: problem).foregroundStyle(.orange)
                    }
                }
            }
            .font(.caption)
            .controlSize(.small)
            .padding(.horizontal, 12).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func choose(_ request: ReviewBranchRequest?, checkout: ReviewCheckout, visit: UUID) {
        pickingBase = false
        Task { await controller.chooseComparison(request, at: checkout, visit: visit) }
    }
}
