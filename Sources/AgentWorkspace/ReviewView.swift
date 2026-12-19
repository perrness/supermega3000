import SwiftUI

struct ReviewView: View {
    let controller: ReviewController
    let context: ReviewContext
    var terminal: TerminalController?
    var chat: ReviewChat?

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.workspacePalette) private var palette
    @ViewState private var compactCheckoutPicker = false
    @ViewState private var details = false
    @ViewState private var finding = false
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
                if let error = controller.error {
                    HStack {
                        ReviewWarning(error)
                        Spacer()
                        Button("Dismiss", systemImage: "xmark") { controller.error = nil }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                    .padding(10)
                }
                content
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background { WorkspaceCanvas() }
        .task(id: context) {
            finding = false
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
            if let comparison, let snapshot = comparison.snapshot {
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
                        controller.browser.markViewedAndAdvance()
                    }
                    .workspaceShortcut(ContextShortcut.markViewed)
                    .disabled(browser.viewedCount == browser.changeCount)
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
                .workspaceShortcut(ContextShortcut.refreshReview).help("Refresh uncommitted changes (⌘R)")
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
                        ? "All uncommitted lines added and removed in this checkout"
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
                chat: chat?.sessionID == context.sessionID ? chat : nil, wrap: wrap, finding: $finding)
                .id(visit)
        } else if controller.busy {
            ProgressView("Reading working tree…").controlSize(.small)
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
                Label("Working tree clean", systemImage: "checkmark.circle")
            } description: {
                Text("New edits will appear here automatically.")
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
            Text("Uncommitted work").font(.headline)
            if let checked { Text("Last checked \(checked.formatted())").foregroundStyle(.secondary) }
            value("Repository", target.checkout.repository.path)
            if let tree = target.checkout.managed {
                value("Worktree", tree.path)
                if target.branch != tree.branch { ReviewWarning("Different from the saved branch \(tree.branch).") }
            }
            if let linked = target.checkout.linked { value("Worktree", linked.path) }
            value("Branch", target.branch ?? "Detached HEAD")
            value("HEAD", target.unborn ? "No commits yet" : target.head)
            Text("Unstaged edits compare disk with the index. Staged edits compare the index with HEAD. Untracked files appear separately.")
                .font(.caption).foregroundStyle(.secondary)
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
