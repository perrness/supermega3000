import AppKit
import Observation

struct ReviewComparison: Identifiable {
    let checkout: ReviewCheckout
    var snapshot: ReviewSnapshot?
    var checked: Date?
    var problem: String?

    var id: String { checkout.path }
}

@MainActor
@Observable
final class ReviewController {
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

    private(set) var context: ReviewContext?
    var task: WorkspaceTask? { context?.task }
    private(set) var visit = UUID()
    private(set) var busy = false
    private(set) var comparisons: [ReviewComparison] = []
    var browser = ReviewFileBrowser()

    // Evidence and saved PR text always belong to the session checkout, not the highlighted file.
    var snapshot: ReviewSnapshot? { comparisons.first?.snapshot }
    var stale: String? { comparisons.first?.problem }
    var selectedComparison: ReviewComparison? {
        guard let root = browser.root else { return comparisons.first }
        return comparisons.first { $0.id == root }
    }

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
    @ObservationIgnored private var additions: [ReviewContext: [ReviewCheckout]] = [:]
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

    func label(for checkout: ReviewCheckout) -> String {
        let duplicate = comparisons.contains { $0.id != checkout.path && $0.checkout.name == checkout.name }
        return ReviewFile.display(duplicate ? checkout.path : checkout.name)
    }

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
        comparisons = []
        browser = ReviewFileBrowser()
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
        context = nil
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

    func open(_ context: ReviewContext, discard: Bool = false) async {
        guard !Task.isCancelled else { return }
        resetSelection()
        self.context = context
        let task = context.task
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
            guard visit == request, !Task.isCancelled else { return }
            if existed && saved.revision == nil {
                throw WorkspaceError("The saved review disappeared. Restore it before continuing.")
            }
            document = saved
            guard let checkout = context.checkout else { return }
            comparisons = ([checkout] + (additions[context] ?? [])).map { ReviewComparison(checkout: $0) }
            await readComparisons(visit: request)
        } catch {
            if visit == request { self.error = error.localizedDescription }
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

    func refresh(visit: UUID) async {
        guard !comparisons.isEmpty, begin(visit) else { return }
        defer { if visit == self.visit { busy = false } }
        await readComparisons(visit: visit)
    }

    func addRepositories(_ urls: [URL], visit: UUID) async {
        guard let context, !comparisons.isEmpty, !urls.isEmpty, begin(visit) else { return }
        defer { if visit == self.visit { busy = false } }
        var included = Set(comparisons.map(\.id))
        var chosen: [ReviewComparison] = []
        var problems: [String] = []
        for url in urls {
            do {
                let checkout = try await Task.detached { [git] in try git.checkout(at: url) }.value
                if included.insert(checkout.path).inserted { chosen.append(ReviewComparison(checkout: checkout)) }
            } catch {
                problems.append("\(ReviewFile.display(url.lastPathComponent)): \(error.localizedDescription)")
            }
            guard self.visit == visit, !Task.isCancelled else { return }
        }
        if !problems.isEmpty { error = problems.joined(separator: "\n") }
        guard !chosen.isEmpty else { return }
        let start = comparisons.count
        comparisons.append(contentsOf: chosen)
        additions[context] = comparisons.dropFirst().map(\.checkout)
        if !browser.query.isEmpty { browser.query = "" }
        let selected = browser.selection
        await readComparisons(visit: visit, startingAt: start)
        guard self.visit == visit, browser.query.isEmpty, browser.selection == selected else { return }
        let added = Set(chosen.map(\.id))
        if let first = browser.matches.first(where: { added.contains($0.root) }) {
            browser.selection = first.file.id
        }
    }

    func removeRepository(_ path: String, visit: UUID) {
        guard self.visit == visit, !busy, let context,
            let index = comparisons.firstIndex(where: { $0.id == path }), index > 0
        else { return }
        checkRequest = nil
        comparisons.remove(at: index)
        additions[context] = comparisons.count == 1 ? nil : comparisons.dropFirst().map(\.checkout)
        updateBrowser()
    }

    private func updateBrowser() {
        browser.load(comparisons.map { ($0.id, $0.snapshot?.files ?? []) })
    }

    private func readComparisons(visit token: UUID, startingAt start: Int = 0) async {
        guard let context else { return }
        for index in start..<comparisons.count {
            let checkout = comparisons[index].checkout
            do {
                let result = try await Task.detached { [git] in try git.read(checkout) }.value
                guard visit == token, !Task.isCancelled else { return }
                if index == 0 {
                    if let draft, !draft.matches(result) {
                        await open(context)
                        return
                    }
                    updateDraft(for: result)
                }
                comparisons[index] = ReviewComparison(checkout: checkout, snapshot: result, checked: result.date)
                updateBrowser()
            } catch {
                guard visit == token, !Task.isCancelled else { return }
                if comparisons[index].snapshot == nil {
                    comparisons[index].problem = error.localizedDescription
                } else {
                    invalidate(error.localizedDescription, at: index)
                }
            }
        }
        guard start == 0, snapshot != nil, stale == nil else { return }
        await listVersions(token)
        if visit == token, report != nil || workflow != nil { _ = await checkSources(token) }
    }

    private func updateDraft(for result: ReviewSnapshot) {
        if let previous = snapshot {
            if stale != nil || previous.digest != result.digest || !result.complete {
                evidenceChanged()
                if report != nil { reportProblem = "Stale report. The reviewed checkout changed or is incomplete." }
                notice = "Snapshot refreshed. Reassess earlier decisions and check your draft."
            }
        } else if let existing = document?.drafts.first(where: { $0.matches(result) }) {
            draft = existing
            notice = "Recovered local edits. Check the draft and reassess earlier decisions for this snapshot."
        } else {
            draft = ReviewDraft(result)
        }
    }

    private func invalidate(_ reason: String, at index: Int) {
        comparisons[index].problem = "Stale snapshot. " + reason
        guard index == 0 else { return }
        evidenceChanged()
        if report != nil { reportProblem = "Stale report. Refresh the comparison and import again." }
    }

    func patch(_ file: ReviewFile, visit: UUID) async -> ReviewPatch? {
        guard self.visit == visit, browser.current?.id == file.id, let comparison = selectedComparison,
            let snapshot = comparison.snapshot, comparison.problem == nil
        else { return nil }
        let read = Task.detached { [git] in try git.patch(file, in: snapshot) }
        do {
            let result = try await withTaskCancellationHandler {
                try await read.value
            } onCancel: {
                read.cancel()
            }
            guard !Task.isCancelled, self.visit == visit, browser.current?.id == file.id,
                selectedComparison?.problem == nil
            else { return nil }
            return result
        } catch {
            guard !Task.isCancelled, self.visit == visit, browser.current?.id == file.id else { return nil }
            if let problem = error as? WorkspaceError, problem == .changed || problem == .stale,
                let index = comparisons.firstIndex(where: { $0.id == comparison.id })
            {
                invalidate(problem.localizedDescription, at: index)
            }
            return ReviewPatch(message: error.localizedDescription)
        }
    }

    func copyLines(_ selection: IndexSet, in display: ReviewPatch.Display, file: ReviewFile, visit: UUID) -> Bool {
        guard self.visit == visit, !busy, browser.current?.id == file.id, let comparison = selectedComparison,
            comparison.problem == nil, var text = display.excerpt(selection, file: file)
        else { return false }
        if comparisons.count > 1 {
            let branch = ReviewFile.display(comparison.snapshot?.target.branch ?? "Detached HEAD")
            text = "Repository: \(label(for: comparison.checkout)) (\(branch))\n" + text
        }
        let board = pasteboard ?? .general
        board.clearContents()
        guard board.setString(text, forType: .string) else {
            error = "Could not copy the selected lines."
            return false
        }
        return true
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
            versionProblem = "Cannot read saved workflows. Check the Workflow Runs folder in Application Support."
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
    private func recheckComparison(at index: Int, visit token: UUID) async -> Bool {
        guard visit == token, comparisons.indices.contains(index), comparisons[index].problem == nil,
            let snapshot = comparisons[index].snapshot
        else { return false }
        let request = UUID()
        checkRequest = request
        let result = await Task.detached { [git] in
            try? git.read(snapshot.target.checkout, expecting: snapshot)
        }.value
        guard visit == token, checkRequest == request, !Task.isCancelled else { return false }
        guard let result, result.digest == snapshot.digest, result.complete == snapshot.complete else {
            invalidate("Checkout, main, index or files changed or could not be read. Refresh to continue.", at: index)
            return false
        }
        comparisons[index].checked = result.date
        return true
    }

    private func recheck(_ token: UUID) async -> Bool {
        guard await recheckComparison(at: 0, visit: token) else { return false }
        return await checkSources(token)
    }

    func checkForChanges(visit: UUID) async {
        guard !busy else { return }
        _ = await recheck(visit)
        for index in comparisons.indices.dropFirst() {
            guard self.visit == visit, !busy, !Task.isCancelled else { return }
            _ = await recheckComparison(at: index, visit: visit)
        }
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
