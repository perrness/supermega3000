import AppKit
import Observation

@MainActor
@Observable
final class ReviewController {
    enum Source {
        case managed(ManagedWorktree)
        case repository(LocalRepository)
        case folder(URL)
    }

    struct Preview: Identifiable {
        let id = UUID()
        let scope: ReviewScope
        let title: String
        let body: String
    }

    private let git: ReviewGit
    private let workflows: WorkflowStore
    private let store: ReviewStore
    private let jira: JiraController?
    private let pasteboard: NSPasteboard?

    private(set) var task: WorkspaceTask?
    private(set) var visit = UUID()
    private(set) var busy = false
    private(set) var target: ReviewTarget?
    private(set) var snapshot: ReviewSnapshot?
    private(set) var checked: Date?
    private(set) var stale: String?
    private(set) var report: ReviewReport?
    private(set) var reportProblem: String?
    private(set) var versions: [ReviewVersion] = []
    private(set) var versionProblem: String?
    private(set) var workflow: ReviewWorkflow?
    private(set) var workflowProblem: String?
    private(set) var document: ReviewDocument?
    private(set) var draft: ReviewDraft?
    private(set) var preview: Preview?
    private(set) var savedTasks: [WorkspaceTask] = []
    private(set) var indexProblem: String?
    private(set) var dirty = false
    private(set) var saveProblem: String?
    private(set) var notice: String?
    var error: String?

    private var evidenceID = UUID()
    @ObservationIgnored private var indexRequest: UUID?
    @ObservationIgnored private var checkRequest: UUID?
    @ObservationIgnored private var editID = UUID()
    @ObservationIgnored private var delayedSave: Task<Void, Never>?
    @ObservationIgnored private var writing: Task<Bool, Never>?

    init(git: ReviewGit = ReviewGit(), jira: JiraController? = nil, pasteboard: NSPasteboard? = nil) {
        self.git = git
        self.jira = jira
        workflows = WorkflowStore(support: git.store)
        store = ReviewStore(support: git.store)
        self.pasteboard = pasteboard
    }

    var pending: Bool { dirty || writing != nil }

    var issue: ReviewIssue? {
        guard let task, let jira, jira.issue?.id == task.source else { return nil }
        return ReviewIssue(field: jira.criteria, details: jira.details)
    }

    var criteria: [ReviewCriterion] {
        (draft?.localCriteria ?? []) + (issue?.criteria ?? []) + (workflow?.criteria ?? [])
    }

    var scope: ReviewScope? {
        guard let snapshot, snapshot.complete, stale == nil, reportProblem == nil, workflowProblem == nil,
            workflow?.run.unavailable == nil, report == nil || report?.snapshot == snapshot.digest
        else { return nil }
        return ReviewScope(
            visit: evidenceID, snapshot: snapshot.digest, jira: issue?.details?.version,
            run: workflow?.version.id, attempt: workflow?.version.attempt, revision: workflow?.version.revision,
            report: report?.digest, imported: report?.id)
    }

    func jiraChanged() {
        guard snapshot != nil else { return }
        evidenceChanged()
        notice = "Jira context changed. Check the current criteria and reassess earlier decisions."
    }

    private func evidenceChanged() {
        evidenceID = UUID()
        checkRequest = nil
        preview = nil
        notice = nil
    }

    private func resetSelection() {
        evidenceChanged()
        visit = UUID()
        busy = false
        draft = nil
        target = nil
        snapshot = nil
        checked = nil
        stale = nil
        report = nil
        reportProblem = nil
        versions = []
        versionProblem = nil
        workflow = nil
        workflowProblem = nil
        error = nil
    }

    func leave() {
        resetSelection()
        task = nil
        if pending { Task { await flush() } }
    }

    func refreshTasks() async {
        let request = UUID()
        indexRequest = request
        do {
            let tasks = try await Task.detached { [store] in try store.savedTasks() }.value
            guard indexRequest == request else { return }
            savedTasks = tasks
            indexProblem = nil
        } catch {
            if indexRequest == request { indexProblem = error.localizedDescription }
        }
    }

    func open(_ task: WorkspaceTask, discard: Bool = false) async {
        guard !Task.isCancelled else { return }
        resetSelection()
        self.task = task
        let request = visit
        busy = true
        defer { if request == visit { busy = false } }
        if discard {
            delayedSave?.cancel()
            if let writing { _ = await writing.value }
            guard visit == request else { return }
            dirty = false
            saveProblem = nil
        } else if !(await flush()) {
            return
        }
        guard visit == request else { return }
        let existed = savedTasks.contains(task) || (document?.task == task && document?.revision != nil)
        document = nil
        do {
            let saved = try await Task.detached { [store] in try store.open(task) }.value
            guard visit == request else { return }
            if existed && saved.revision == nil {
                throw WorkspaceError("The saved review disappeared. Restore it before continuing.")
            }
            document = saved
        } catch {
            if visit == request { self.error = error.localizedDescription }
        }
    }

    func recover(_ id: UUID, visit: UUID) {
        guard self.visit == visit, !busy, document?.task == task,
            let saved = document?.drafts.first(where: { $0.id == id })
        else { return }
        resetSelection()
        draft = saved
    }

    func inspect(_ source: Source, visit: UUID) async {
        guard self.visit == visit, !busy, let task, document?.task == task, saveProblem == nil else { return }
        resetSelection()
        let request = self.visit
        busy = true
        defer { if request == self.visit { busy = false } }
        do {
            let result = try await Task.detached { [git] in
                switch source {
                case .folder(let url): return try git.inspect(url, task: task)
                case .repository(let repository):
                    return try git.inspect(ReviewCheckout(task: task, repository: repository, managed: nil))
                case .managed(let tree):
                    return try git.inspect(ReviewCheckout(task: task, repository: tree.repository, managed: tree))
                }
            }.value
            if request == self.visit { target = result }
        } catch {
            if request == self.visit { self.error = error.localizedDescription }
        }
    }

    private func begin(_ token: UUID) -> Bool {
        guard visit == token, !busy, task != nil, document?.task == task else { return false }
        busy = true
        checkRequest = nil
        notice = nil
        error = nil
        return true
    }

    func compare(_ base: LocalBranch, visit: UUID) async {
        guard let target, snapshot == nil, target.bases.contains(base), begin(visit) else { return }
        defer { if visit == self.visit { busy = false } }
        do {
            let result = try await Task.detached { [git] in try git.read(target, base: base) }.value
            guard visit == self.visit else { return }
            self.target = result.target
            snapshot = result
            checked = result.date
            if let saved = document?.drafts.first(where: { $0.matches(result) }) {
                draft = saved
                notice = "Recovered local edits. Check the draft and reassess earlier decisions for this snapshot."
            } else {
                draft = ReviewDraft(result)
            }
            await listVersions(visit)
        } catch {
            if visit == self.visit { self.error = error.localizedDescription }
        }
    }

    func refresh(visit: UUID) async {
        guard let previous = snapshot, begin(visit) else { return }
        defer { if visit == self.visit { busy = false } }
        do {
            let result = try await Task.detached { [git] in
                try git.read(previous.target, base: previous.base, refresh: true)
            }.value
            guard visit == self.visit, draft?.matches(result) == true else { return }
            if stale != nil || previous.digest != result.digest || !result.complete {
                evidenceChanged()
                if report != nil { reportProblem = "Stale report. The reviewed checkout changed or is incomplete." }
                notice = "Snapshot refreshed. Reassess earlier decisions and check your draft."
            }
            snapshot = result
            target = result.target
            checked = result.date
            stale = nil
            await listVersions(visit)
            if visit == self.visit { _ = await checkSources(visit) }
        } catch {
            if visit == self.visit { invalidate(error.localizedDescription) }
        }
    }

    private func invalidate(_ reason: String) {
        evidenceChanged()
        stale = "Stale snapshot. " + reason
        if report != nil { reportProblem = "Stale report. Refresh the comparison and import again." }
    }

    func patch(_ file: ReviewFile, visit: UUID) async -> String? {
        guard self.visit == visit, let snapshot, stale == nil else { return nil }
        do {
            let text = try await Task.detached { [git] in try git.patch(file, in: snapshot) }.value
            guard self.visit == visit, self.snapshot?.digest == snapshot.digest, stale == nil else { return nil }
            return text
        } catch {
            guard self.visit == visit, self.snapshot?.digest == snapshot.digest else { return nil }
            if let problem = error as? WorkspaceError, problem == .changed || problem == .stale {
                invalidate(problem.localizedDescription)
            }
            return error.localizedDescription
        }
    }

    private func listVersions(_ token: UUID) async {
        guard let task else { return }
        do {
            let choices = try await Task.detached { [workflows] in try workflows.reviewVersions(task) }.value
            guard visit == token else { return }
            versions = choices
            versionProblem = nil
        } catch {
            guard visit == token else { return }
            versions = []
            versionProblem = "Cannot read saved workflows. Check the saved runs in Workflow."
        }
    }

    func selectWorkflow(_ version: ReviewVersion?, visit: UUID) async {
        guard version == nil || versions.contains(where: { $0 == version }), begin(visit) else { return }
        defer { if self.visit == visit { busy = false } }
        evidenceChanged()
        workflow = nil
        workflowProblem = nil
        guard let version else { return }
        do {
            let selected = try await Task.detached { [workflows] in try workflows.review(version) }.value
            if self.visit == visit { workflow = selected }
        } catch {
            if self.visit == visit { workflowProblem = "Saved version unavailable. Refresh and choose again." }
        }
    }

    func importReport(_ url: URL?, visit: UUID) async {
        guard let snapshot, begin(visit) else { return }
        defer { if self.visit == visit { busy = false } }
        evidenceChanged()
        report = nil
        reportProblem = nil
        guard let url else { return }
        do {
            let imported = try await Task.detached { try ReviewReport(url: url, snapshot: snapshot.digest) }.value
            guard self.visit == visit else { return }
            report = imported
            if stale != nil || !snapshot.complete {
                reportProblem = "Unknown checkout. Refresh a complete comparison and import again."
            } else {
                _ = await recheck(visit)
            }
        } catch {
            if self.visit == visit { reportProblem = "Unknown results. " + error.localizedDescription }
        }
    }

    private func checkSources(_ token: UUID) async -> Bool {
        let version = workflow?.version
        let request = UUID()
        checkRequest = request
        let (valid, latest) = await Task.detached { [workflows, report] in
            let valid = report?.matchesSource() ?? true
            return (valid, version.flatMap { try? workflows.review($0) })
        }.value
        guard visit == token, checkRequest == request else { return false }
        if !valid && reportProblem == nil {
            evidenceChanged()
            reportProblem = "Stale report. Source changed, disappeared or cannot be read."
        }
        if version != nil, latest?.run.fileStatuses != workflow?.run.fileStatuses {
            evidenceChanged()
            workflow = latest
            workflowProblem = "Workflow version or files changed. Refresh and select a saved version again."
        }
        return scope != nil
    }

    // Polling and user actions share the same checks. Only the latest request may retire evidence.
    private func recheck(_ token: UUID) async -> Bool {
        guard visit == token, let snapshot, stale == nil else { return false }
        let request = UUID()
        checkRequest = request
        let result = await Task.detached { [git] in
            try? git.read(snapshot.target, base: snapshot.base)
        }.value
        guard visit == token, checkRequest == request else { return false }
        guard let result, result.digest == snapshot.digest, result.complete == snapshot.complete else {
            invalidate("Checkout, base, index or files changed or could not be read. Refresh before continuing.")
            return false
        }
        checked = result.date
        return await checkSources(token)
    }

    func checkForChanges(visit: UUID) async {
        guard !busy else { return }
        _ = await recheck(visit)
    }

    func assess(_ item: ReviewCriterion, as decision: ReviewAssessment.Decision, visit: UUID) async {
        guard let scope, let entry = draft?.assessment(item),
            criteria.contains(where: { $0.id == item.id && $0.text.utf8.elementsEqual(item.text.utf8) }),
            !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            decision == .unverified || !entry.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            begin(visit)
        else { return }
        defer { if self.visit == visit { busy = false } }
        guard await recheck(visit), scope == self.scope else { return }
        change { draft in
            var result = entry
            result.decision = decision
            result.assessed = Date()
            result.scope = scope
            try draft.update(result)
        }
    }

    func addCriterion(visit: UUID) {
        guard visit == self.visit, !busy else { return }
        change { try $0.update(ReviewAssessment(id: UUID().uuidString, source: .local)) }
    }

    func removeCriterion(_ id: String, visit: UUID) {
        guard visit == self.visit, !busy else { return }
        change { $0.assessments.removeAll { $0.id == id && $0.source == .local } }
    }

    @discardableResult
    func edit(_ field: ReviewDraft.Edit, text: String, visit: UUID) -> Bool {
        guard visit == self.visit, !busy else { return false }
        let edited = change { try $0.edit(field, text: text) }
        if case .notes = field, edited { evidenceChanged() }
        return edited
    }

    func resetDraft(visit: UUID) {
        guard visit == self.visit, !busy else { return }
        change {
            $0.title = ""
            $0.body = ReviewDraft.template
        }
    }

    @discardableResult
    private func change(_ action: (inout ReviewDraft) throws -> Void) -> Bool {
        guard var draft, snapshot != nil, document?.task == task else { return false }
        do {
            try action(&draft)
            if let index = document?.drafts.firstIndex(where: { $0.id == draft.id }) {
                document?.drafts[index] = draft
            } else {
                document?.drafts.append(draft)
            }
            self.draft = draft
            editID = UUID()
            dirty = true
            preview = nil
            notice = nil
            error = nil
            delayedSave?.cancel()
            delayedSave = Task {
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                await flush()
            }
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func flush() async -> Bool {
        delayedSave?.cancel()
        while dirty || writing != nil {
            if let writing {
                if !(await writing.value) { return false }
                continue
            }
            guard let document else { return false }
            let version = editID
            let write = Task {
                defer { writing = nil }
                do {
                    let revision = try await Task.detached { [store] in try store.save(document) }.value
                    self.document?.revision = revision
                    dirty = version != editID
                    saveProblem = nil
                    if !savedTasks.contains(document.task) {
                        indexRequest = nil
                        savedTasks.append(document.task)
                    }
                    return true
                } catch {
                    saveProblem = error.localizedDescription
                    return false
                }
            }
            writing = write
            if !(await write.value) { return false }
        }
        return true
    }

    func prepare(visit: UUID) async {
        guard let scope, let draft, begin(visit) else { return }
        defer { if self.visit == visit { busy = false } }
        guard await flush(), await recheck(visit), scope == self.scope else { return }
        preview = Preview(scope: scope, title: draft.title, body: draft.body)
    }

    func editPreview() {
        preview = nil
        notice = nil
    }

    func copy(title: Bool, previewID: UUID, visit: UUID) async {
        guard let preview, preview.id == previewID, preview.scope == scope, let document, begin(visit) else { return }
        defer { if self.visit == visit { busy = false } }
        let text = title ? preview.title : preview.body
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, await recheck(visit) else { return }
        let saved = try? await Task.detached { [store] in try store.open(document.task) }.value
        guard self.visit == visit, self.preview?.id == previewID, preview.scope == scope else { return }
        guard let saved, saved.revision == document.revision else {
            self.preview = nil
            error = ReviewStore.changed.localizedDescription
            return
        }
        let board = pasteboard ?? .general
        board.clearContents()
        guard board.setString(text, forType: .string) else {
            error = "Could not copy the draft."
            return
        }
        notice = title ? "Title copied. Nothing published." : "Description copied. Nothing published."
    }
}
