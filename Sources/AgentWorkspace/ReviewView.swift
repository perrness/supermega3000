import SwiftUI

enum ReviewArea: String, CaseIterable {
    case changes = "Changes"
    case tests = "Tests"
    case criteria = "Criteria"
    case draft = "PR Draft"
}

struct ReviewView: View {
    let controller: ReviewController
    let context: ReviewContext
    @Binding var area: ReviewArea
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.workspaceTheme) private var theme
    @ViewState private var discard = false
    @ViewState private var recovered: ReviewDraft?
    @ViewState private var details = false

    private var comparison: ReviewComparison? {
        area == .changes ? controller.selectedComparison : controller.comparisons.first
    }

    var body: some View {
        VStack(spacing: 0) {
            if controller.context == context {
                header
                Divider()
                if let problem = controller.saveProblem {
                    VStack(alignment: .leading, spacing: 6) {
                        ReviewWarning("Unsaved edits: \(problem)")
                        HStack {
                            Button("Retry Save") { Task { await controller.open(context) } }
                            Button("Discard Unsaved Edits...") { discard = true }
                        }
                    }
                    .padding(12).controlSize(.small)
                }
                if let error = controller.error, !controller.comparisons.isEmpty {
                    HStack {
                        ReviewWarning(error)
                        Spacer()
                        Button("Dismiss", systemImage: "xmark") { controller.error = nil }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                    .padding(10)
                }
                if let comparison, let snapshot = comparison.snapshot {
                    if let stale = comparison.problem {
                        ReviewWarning(stale).padding(10)
                    } else if !snapshot.complete {
                        let message =
                            comparison.id == context.checkout?.path
                            ? "Some entries could not be compared. Assessment and PR copy are unavailable."
                            : "Some entries in this repository could not be compared."
                        ReviewWarning(message).padding(10)
                    }
                    if area == .changes {
                        changes
                    } else if let draft = controller.draft {
                        evidence(snapshot, draft: draft, visit: controller.visit)
                    }
                } else if controller.busy {
                    ProgressView("Reading changes against main...").controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    unavailable
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background { WorkspaceCanvas() }
        .task(id: context) {
            area = .changes
            await controller.open(context)
        }
        .task(id: scenePhase == .active && !controller.comparisons.isEmpty ? controller.visit : nil) {
            guard scenePhase == .active, !controller.comparisons.isEmpty else { return }
            let visit = controller.visit
            while !Task.isCancelled {
                await controller.checkForChanges(visit: visit)
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
        .onChange(of: controller.issue?.details?.version) { controller.jiraChanged() }
        .onDisappear { if controller.context == context { controller.leave() } }
        .sheet(item: $recovered) { draft in
            VStack(alignment: .trailing) {
                ScrollView { ReviewRecovery(draft: draft) }
                Button("Done") { recovered = nil }.keyboardShortcut(.cancelAction)
            }
            .padding(20).frame(width: 580, height: 480)
        }
        .confirmationDialog("Discard unsaved review edits?", isPresented: $discard, titleVisibility: .visible) {
            Button("Discard and Reload", role: .destructive) {
                Task { await controller.open(context, discard: true) }
            }
        } message: {
            Text("Copy your edits somewhere safe first. Only the saved versions will remain.")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            if let comparison, let snapshot = comparison.snapshot {
                Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    let branch = ReviewFile.display(snapshot.target.branch ?? "Detached HEAD")
                    Text(verbatim: branch == "main" ? "On main" : "\(branch) → main").font(.headline)
                    Text(verbatim: ReviewFile.display(comparison.id))
                        .font(.caption).foregroundStyle(.secondary)
                }
                .lineLimit(1).truncationMode(.middle).help(ReviewFile.display(comparison.id))
                Button("Comparison Details", systemImage: "info.circle") { details.toggle() }
                    .buttonStyle(.borderless).labelStyle(.iconOnly).help("Comparison details")
                    .popover(isPresented: $details) {
                        ReviewLocation(snapshot: snapshot, checked: comparison.checked).padding().frame(width: 410)
                    }
                Spacer(minLength: 0)
                if controller.snapshot != nil {
                    Picker("Review area", selection: $area) {
                        ForEach(ReviewArea.allCases, id: \.self) { item in Text(item.rawValue).tag(item) }
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                }
            } else {
                Text("Review against main").font(.headline)
                Spacer()
            }
            if controller.document?.task == context.task, let drafts = controller.document?.drafts, !drafts.isEmpty {
                Menu("Recover Saved Text", systemImage: "clock.arrow.circlepath") {
                    ForEach(drafts) { draft in
                        Button {
                            recovered = draft
                        } label: {
                            let title = draft.title.isEmpty ? "Untitled" : draft.title
                            let branch = ReviewFile.display(draft.branch ?? "Detached HEAD")
                            Text(verbatim: "\(title) · \(branch) → \(ReviewFile.display(draft.base))")
                        }
                    }
                }
                .fixedSize().menuStyle(.borderlessButton).labelStyle(.iconOnly).help("Recover saved text")
            }
            if controller.busy { ProgressView().controlSize(.small) }
            Button("Refresh", systemImage: "arrow.clockwise") {
                let visit = controller.visit
                Task {
                    guard controller.context == context, controller.visit == visit else { return }
                    if controller.comparisons.isEmpty {
                        await controller.open(context)
                    } else {
                        await controller.refresh(visit: visit)
                    }
                }
            }
            .keyboardShortcut("r").help("Read the latest local changes against main (⌘R)")
        }
        .controlSize(.small).padding(12)
        .background { theme.palette?.banner }
        .background(.bar).disabled(controller.busy)
    }

    @ViewBuilder private var unavailable: some View {
        if controller.saveProblem != nil, let pending = controller.document {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Preserve unsaved work for \(pending.task.id) before discarding.").font(.headline)
                    ForEach(pending.drafts) { draft in ReviewRecovery(draft: draft) }
                }
                .padding()
            }
        } else {
            if let message = controller.indexProblem { ReviewWarning(message).padding() }
            if let error = controller.comparisons.first?.problem ?? controller.error {
                ContentUnavailableView(
                    "Cannot read changes", systemImage: "exclamationmark.triangle",
                    description: Text(verbatim: error))
            } else if context.sessionID != nil {
                ContentUnavailableView(
                    "Session checkout unavailable", systemImage: "folder.badge.questionmark",
                    description: Text("Check the original repository or worktree. No other checkout was substituted."))
            } else {
                ContentUnavailableView(
                    "Choose a repository", systemImage: "folder",
                    description: Text("Open a repository or select a session to review its changes against main."))
            }
        }
    }

    @ViewBuilder private var changes: some View {
        if let file = controller.browser.current {
            ReviewDiffView(controller: controller, file: file, visit: controller.visit)
                .id(file.id)
        } else if controller.busy {
            ProgressView("Reading changes against main...").controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if controller.comparisons.contains(where: { $0.snapshot?.files.isEmpty == false }) {
            ContentUnavailableView.search(text: controller.browser.query)
        } else if controller.comparisons.contains(where: { $0.problem != nil }) {
            ContentUnavailableView(
                "Comparison incomplete", systemImage: "exclamationmark.triangle",
                description: Text("Check the repositories in the sidebar, then refresh."))
        } else {
            ContentUnavailableView(
                "No changes against main", systemImage: "checkmark.circle",
                description: Text("No branch changes, staged edits, unstaged edits or untracked files."))
        }
    }

    private func evidence(_ snapshot: ReviewSnapshot, draft: ReviewDraft, visit: UUID) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if controller.comparisons.count > 1 {
                        let name = controller.label(for: snapshot.target.checkout)
                        Text(verbatim: "Tests, criteria and PR text apply to \(name) only.")
                            .font(.callout.bold())
                    }
                    if snapshot.complete, controller.stale == nil, controller.scope == nil {
                        ReviewWarning("Evidence unavailable. Check Tests and Criteria, or clear the affected source.")
                    }
                    if let notice = controller.notice { Text(verbatim: notice).font(.callout.bold()) }
                    switch area {
                    case .changes: EmptyView()
                    case .tests: ReviewTestsView(controller: controller, visit: visit, draft: draft)
                    case .criteria: ReviewCriteriaView(controller: controller, visit: visit, draft: draft)
                    case .draft: ReviewDraftView(controller: controller, visit: visit, draft: draft, snapshot: snapshot)
                    }
                }
                .frame(maxWidth: 840, alignment: .leading).padding(16)
            }
            .id(area).disabled(controller.busy)
            Divider()
            HStack {
                if controller.saveProblem != nil {
                    Text("Unsaved changes")
                } else if controller.dirty {
                    Text("Saving...")
                } else if controller.document?.drafts.contains(where: { $0.id == draft.id }) == true {
                    Text("Saved locally")
                } else {
                    Text("No edits yet")
                }
                Spacer()
                Text("Local only · Nothing published")
            }
            .font(.caption).foregroundStyle(.secondary).padding(10)
        }
        .id(visit)
    }
}

struct ReviewWarning: View {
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
        VStack(alignment: .leading, spacing: 6) {
            Text("Comparison details").font(.headline)
            if let checked { Text("Last checked \(checked.formatted())").foregroundStyle(.secondary) }
            value("Task", target.checkout.task.id)
            value("Repository", target.checkout.repository.path)
            if let tree = target.checkout.managed {
                value("Worktree", tree.path)
                value("Started from", "\(tree.base.label) · \(tree.base.tip)")
                if target.branch != tree.branch { ReviewWarning("Different from the saved branch \(tree.branch).") }
            }
            value("Branch", target.branch ?? "Detached HEAD")
            value("HEAD", target.head)
            value("Local base", "\(snapshot.base.name) · \(snapshot.base.tip)")
            value("Merge base", snapshot.mergeBase)
            value("Snapshot SHA-256", snapshot.digest)
            Text(
                "No fetch. Disk comparison uses raw bytes and executable bits. Repository ignores apply, "
                    + "not global excludes. Submodule contents are excluded."
            ).font(.caption).foregroundStyle(.secondary)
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
