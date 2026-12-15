import SwiftUI

struct ReviewInspector: View {
    private struct Selection: Equatable {
        let task: WorkspaceTask
        let repository: LocalRepository?
    }

    let controller: ReviewController
    let task: WorkspaceTask
    let managed: ManagedWorktree?
    let repository: LocalRepository?
    @Environment(\.scenePhase) private var scenePhase
    @ViewState private var discard = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Review").font(.headline)
                Text(verbatim: task.shortLabel)
                    .font(.caption).foregroundStyle(.secondary).help(task.id)
                Spacer()
                if controller.busy { ProgressView().controlSize(.small) }
                if controller.snapshot != nil || controller.draft != nil {
                    Button("Change...") { Task { await controller.open(task) } }
                        .help("Choose a different checkout or comparison. Keeps saved edits.")
                }
                if controller.snapshot != nil {
                    Button("Refresh") {
                        let visit = controller.visit
                        Task { await controller.refresh(visit: visit) }
                    }
                } else {
                    Button("Reload") { Task { await controller.open(task) } }
                }
            }
            .controlSize(.small).padding(12).disabled(controller.busy)
            Divider()
            if let problem = controller.saveProblem {
                VStack(alignment: .leading, spacing: 6) {
                    ReviewWarning("Unsaved edits: \(problem)")
                    HStack {
                        Button("Retry Save") { Task { await controller.open(task) } }
                        Button("Discard Unsaved Edits...") { discard = true }
                    }
                }
                .padding(12).controlSize(.small)
            }
            if let error = controller.error {
                HStack(alignment: .top) {
                    ReviewWarning(error)
                    Spacer()
                    Button("Dismiss", systemImage: "xmark") { controller.error = nil }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                .padding(12)
            }
            if controller.task == task, controller.document?.task == task,
                let snapshot = controller.snapshot, let draft = controller.draft
            {
                ReviewWorkspace(controller: controller, visit: controller.visit, snapshot: snapshot, draft: draft)
                    .id(controller.visit)
            } else if controller.task == task {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let message = controller.indexProblem { ReviewWarning(message) }
                        if controller.saveProblem != nil, let pending = controller.document {
                            Text("Preserve unsaved work for \(pending.task.id) before discarding.").font(.headline)
                            ForEach(pending.drafts) { draft in ReviewRecovery(draft: draft) }
                        } else if controller.document?.task == task {
                            ReviewChooser(
                                controller: controller, managed: managed, repository: repository,
                                visit: controller.visit
                            )
                            .id(controller.visit)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: Selection(task: task, repository: repository)) { await controller.open(task) }
        .task(id: scenePhase == .active && controller.snapshot != nil ? controller.visit : nil) {
            guard scenePhase == .active, controller.snapshot != nil else { return }
            let visit = controller.visit
            while !Task.isCancelled {
                await controller.checkForChanges(visit: visit)
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
        .onChange(of: controller.issue?.details?.version) { controller.jiraChanged() }
        .onDisappear { if controller.task == task { controller.leave() } }
        .confirmationDialog("Discard unsaved review edits?", isPresented: $discard, titleVisibility: .visible) {
            Button("Discard and Reload", role: .destructive) { Task { await controller.open(task, discard: true) } }
        } message: {
            Text("Copy your edits somewhere safe first. Only the saved versions will remain.")
        }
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

private struct ReviewChooser: View {
    let controller: ReviewController
    let managed: ManagedWorktree?
    let repository: LocalRepository?
    let visit: UUID
    @ViewState private var base: LocalBranch?

    var body: some View {
        Text("Choose what to review").font(.title3.bold())
        Text("Inspect a trusted local checkout. Review never follows the terminal folder, fetches or changes Git.")
            .foregroundStyle(.secondary)
        if let managed {
            GroupBox("Saved worktree") {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: ReviewFile.display(managed.path)).font(.callout).textSelection(.enabled)
                    Button("Inspect Worktree") {
                        Task { await controller.inspect(.managed(managed), visit: visit) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }
        }
        if let repository {
            Button("Inspect \(repository.name)", systemImage: "folder") {
                Task { await controller.inspect(.repository(repository), visit: visit) }
            }
            .help(repository.path)
        }
        Button("Choose Checkout...", systemImage: "folder") { choose() }
            .help("Choose the trusted root of a main checkout with a .git directory")
        if let target = controller.target {
            Divider()
            ReviewLocation(target: target)
            Picker("Local base", selection: $base) {
                Text("Choose a branch").tag(LocalBranch?.none)
                ForEach(target.bases, id: \.self) { branch in
                    Text(verbatim: "\(ReviewFile.display(branch.name)) · \(branch.tip.prefix(10))").tag(
                        Optional(branch))
                }
            }
            .onAppear {
                if let name = target.checkout.managed?.base.name {
                    base = target.bases.first { $0.name.utf8.elementsEqual(name.utf8) }
                }
            }
            if let base {
                Text(verbatim: "Base tip: " + base.tip).font(.caption.monospaced()).textSelection(.enabled)
                if target.branch == base.name {
                    ReviewWarning("This is the checked-out branch. Its committed comparison will be empty.")
                }
            }
            Text("Compare the common ancestor with HEAD. Local edits are shown separately. No remote is consulted.")
                .font(.callout)
            Button("Compare") {
                if let base { Task { await controller.compare(base, visit: visit) } }
            }
            .buttonStyle(.borderedProminent).disabled(base == nil)
        }
        if let drafts = controller.document?.drafts, !drafts.isEmpty {
            Divider()
            Menu("Recover Saved Text") {
                ForEach(drafts) { draft in
                    Button {
                        controller.recover(draft.id, visit: visit)
                    } label: {
                        let title = draft.title.isEmpty ? "Untitled" : draft.title
                        Text(verbatim: "\(title) · \(ReviewFile.display(draft.base)) · \(draft.checkoutID.prefix(8))")
                    }
                }
            }
            .fixedSize()
            if let draft = controller.draft { ReviewRecovery(draft: draft) }
        }
        Text("Edits and your comparison details are saved in plain text on this Mac. Never enter secrets.")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func choose() {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.resolvesAliases = false
        panel.message = "Select a trusted main checkout, not a subfolder or a linked checkout."
        panel.prompt = "Inspect Checkout"
        panel.beginSheetModal(for: window) { result in
            if result == .OK, let url = panel.url {
                Task { await controller.inspect(.folder(url), visit: visit) }
            }
        }
    }
}

private struct ReviewLocation: View {
    let target: ReviewTarget
    var snapshot: ReviewSnapshot?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            value("Task", target.checkout.task.id)
            value("Repository", target.checkout.repository.path)
            if let tree = target.checkout.managed {
                value("Worktree", tree.path)
                value("Started from", "\(tree.base.name) · \(tree.base.tip)")
                if target.branch != tree.branch { ReviewWarning("Different from the saved branch \(tree.branch).") }
            }
            value("Branch", target.branch ?? "Detached HEAD")
            value("HEAD", target.head)
            if let snapshot {
                value("Local base", "\(snapshot.base.name) · \(snapshot.base.tip)")
                value("Merge base", snapshot.mergeBase)
                value("Snapshot SHA-256", snapshot.digest)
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

private struct ReviewWorkspace: View {
    enum Area: String, CaseIterable {
        case changes = "Changes"
        case tests = "Tests"
        case criteria = "Criteria"
        case draft = "PR Draft"
    }

    let controller: ReviewController
    let visit: UUID
    let snapshot: ReviewSnapshot
    let draft: ReviewDraft
    @ViewState private var area = Area.changes
    @ViewState private var file: ReviewFile?

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                let branch = snapshot.target.branch ?? "Detached HEAD"
                Text(verbatim: ReviewFile.display("\(branch) → \(snapshot.base.name)"))
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                Text(verbatim: ReviewFile.display(snapshot.target.checkout.path))
                    .font(.caption).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                HStack {
                    Text("HEAD \(snapshot.target.head.prefix(10))").monospaced()
                    Spacer()
                    if let date = controller.checked {
                        Text("Git read \(date.formatted(date: .omitted, time: .standard))").help(date.formatted())
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                if let stale = controller.stale {
                    ReviewWarning(stale)
                } else if !snapshot.complete {
                    ReviewWarning("Incomplete checkout. See Changes. Assessment and copy are unavailable.")
                } else if controller.scope == nil {
                    ReviewWarning("Evidence unavailable. Check Tests and Criteria, or clear the affected source.")
                }
                Picker("Review area", selection: $area) {
                    ForEach(Area.allCases, id: \.self) { item in Text(item.rawValue).tag(item) }
                }
                .labelsHidden().pickerStyle(.segmented)
            }
            .padding(12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let notice = controller.notice { Text(verbatim: notice).font(.callout.bold()) }
                    switch area {
                    case .changes: changes
                    case .tests: ReviewTestsView(controller: controller, visit: visit, draft: draft)
                    case .criteria: ReviewCriteriaView(controller: controller, visit: visit, draft: draft)
                    case .draft: ReviewDraftView(controller: controller, visit: visit, draft: draft, snapshot: snapshot)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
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
        .sheet(item: $file) { selected in
            ReviewPatchView(controller: controller, visit: visit, file: selected)
        }
    }

    @ViewBuilder private var changes: some View {
        DisclosureGroup("Comparison Details") {
            ReviewLocation(target: snapshot.target, snapshot: snapshot).padding(.vertical, 6)
        }
        Text("Only committed branch changes are candidates for a PR. The hosted comparison may differ.")
            .font(.callout)
        ForEach(ReviewFile.Group.allCases, id: \.self) { group in
            let files = snapshot.files.filter { $0.group == group }
            if group != .omitted || !files.isEmpty {
                Divider()
                Text("\(group.rawValue) (\(files.count))").font(.headline)
                if files.isEmpty {
                    Text(snapshot.complete ? "No changes listed" : "No entries listed · incomplete")
                        .foregroundStyle(.secondary)
                } else {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(files) { item in
                            Button {
                                file = item
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: item.label).font(.callout.monospaced())
                                            .lineLimit(2).truncationMode(.middle)
                                        Text(verbatim: item.change).font(.caption).foregroundStyle(.secondary)
                                        if let special = item.special {
                                            Text(verbatim: special).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Image(
                                        systemName: item.problem == nil ? "chevron.right" : "exclamationmark.triangle")
                                }
                                .padding(6).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text(verbatim: "\(item.change): \(item.label)"))
                            .help(item.problem ?? item.special ?? item.label)
                        }
                    }
                }
            }
        }
        Text(
            "Disk comparison uses raw bytes and executable bits. Repository ignores apply, not global excludes. "
                + "Submodule contents are excluded. Select a file for text or omission details."
        ).font(.caption).foregroundStyle(.secondary)
    }
}

private struct ReviewPatchView: View {
    let controller: ReviewController
    let visit: UUID
    let file: ReviewFile
    @ViewState private var text: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: file.group.rawValue).font(.headline)
            Text(verbatim: "\(file.change): \(file.label)").font(.body.monospaced()).textSelection(.enabled)
            if let before = file.before { Text(verbatim: "Before  \(before.mode)  \(before.oid)") }
            if let after = file.after {
                let label = file.group == .unstaged || file.group == .untracked ? "Disk (computed)" : "After"
                Text(verbatim: "\(label)  \(after.mode)  \(after.oid)")
            }
            if let stale = controller.stale { ReviewWarning(stale) }
            if let text {
                WorkflowTextView(label: "Change preview", text: text, diff: true)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Text("+ Added    − Removed    Space: context    \\r: carriage return").foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .font(.callout.monospaced()).textSelection(.enabled)
        .padding(20).frame(minWidth: 560, idealWidth: 740, minHeight: 380, idealHeight: 520)
        .task(id: file.id) {
            text = await controller.patch(file, visit: visit) ?? "Preview unavailable. Refresh the review."
        }
    }
}
