import AppKit
import Observation

struct WorkflowCheck: Identifiable, Sendable {
    let id = UUID()
    let date = Date()
    let task: WorkspaceTask
    let revision: String
    let run: UUID
    let stage: String
    let attempt: UUID
    let files: [String: WorkflowFileStatus]
}

@MainActor
@Observable
final class WorkflowController {
    private let store: WorkflowStore
    private let pasteboard: NSPasteboard?
    private(set) var library = WorkflowLibrary()
    private(set) var savedTasks: [WorkspaceTask] = []
    private(set) var indexProblem: String?
    private(set) var document: WorkflowDocument?
    private(set) var task = WorkspaceTask.explore
    private(set) var visit = UUID()
    private(set) var dirty = false
    private(set) var loading = false
    private(set) var deciding = false
    private(set) var resultCheck: WorkflowCheck?
    private(set) var saveProblem: String?
    var error: String?
    var notice: String?

    @ObservationIgnored private var editID = UUID()
    @ObservationIgnored private var delayedSave: Task<Void, Never>?
    @ObservationIgnored private var writing: Task<Bool, Never>?
    @ObservationIgnored private var indexRequest: UUID?

    init(store: WorkflowStore = WorkflowStore(), pasteboard: NSPasteboard? = nil) {
        self.store = store
        self.pasteboard = pasteboard
    }

    var busy: Bool { loading || deciding }
    var pending: Bool { dirty || writing != nil }
    var run: WorkflowRun? { document?.task == task ? document?.run : nil }
    var definitionChanged: Bool {
        guard let definition = run?.definition else { return false }
        guard let latest = library.definitions.first(where: { $0.id == definition.id }) else { return true }
        return (try? WorkflowText.encode(definition)) != (try? WorkflowText.encode(latest))
    }

    func showFiles(saved: Bool = false) {
        do {
            let root = try store.directory(saved ? "Workflow Runs" : "Workflows", create: false)
            let folder = try saved ? root?.child(task.id, create: false) : root
            guard let folder, NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.path) else {
                throw WorkflowError("Couldn't show the folder in Finder. Reload to check its location.")
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func refreshTasks() async {
        let request = UUID()
        indexRequest = request
        do {
            let saved = try await Task.detached { [store] in try store.savedTasks() }.value
            guard indexRequest == request else { return }
            savedTasks = saved
            indexProblem = nil
        } catch {
            if indexRequest == request { indexProblem = error.localizedDescription }
        }
    }

    func leave() {
        resultCheck = nil
        visit = UUID()
        loading = false
        notice = nil
        if dirty { Task { await flush() } }
    }

    func select(_ task: WorkspaceTask) {
        guard self.task != task else { return }
        leave()
        self.task = task
    }

    func load(_ task: WorkspaceTask, installMissing: Bool = false, discard: Bool = false) async {
        guard !Task.isCancelled else { return }
        select(task)
        resultCheck = nil
        let request = UUID()
        visit = request
        loading = true
        defer { if request == visit { loading = false } }
        if discard {
            delayedSave?.cancel()
            if let writing { _ = await writing.value }
            guard request == visit else { return }
            dirty = false
            saveProblem = nil
        } else if !(await flush()) {
            return
        }
        guard request == visit else { return }
        error = nil
        notice = nil
        let previous = document?.task == task ? document?.revision : nil
        document = nil
        do {
            let library = try await Task.detached { [store] in try store.library(installMissing: installMissing) }.value
            guard request == visit else { return }
            self.library = library
        } catch {
            guard request == visit else { return }
            library = WorkflowLibrary(problems: [error.localizedDescription])
        }
        do {
            let saved = try await Task.detached { [store] in try store.open(task) }.value
            guard request == visit else { return }
            guard saved.run != nil || (previous == nil && !savedTasks.contains(task)) else {
                throw WorkflowError("The task's saved workflow folder is missing. Restore it before continuing.")
            }
            document = saved
        } catch {
            if request == visit { self.error = error.localizedDescription }
        }
    }

    @discardableResult
    func edit(_ field: WorkflowRun.Edit, text: String, visit: UUID) -> Bool {
        guard self.visit == visit, !busy, run != nil else { return false }
        do {
            try document?.run?.edit(field, text: text)
            resultCheck = nil
            editID = UUID()
            dirty = true
            error = nil
            notice = nil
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

    func importOutput(_ name: String, url: URL, visit: UUID) async {
        guard self.visit == visit, !busy, let prior = run?.current, prior.state == .editing else { return }
        let version = editID
        do {
            let text = try await Task.detached { try WorkflowDirectory.importMarkdown(url) }.value
            guard self.visit == visit else { return }
            guard version == editID, !busy else {
                throw WorkflowError("The draft changed during import. Select the file again.")
            }
            let original = prior.drafts[name] ?? ""
            edit(.output(name), text: original.isEmpty ? text : original + "\n\n" + text, visit: visit)
        } catch {
            if self.visit == visit { self.error = error.localizedDescription }
        }
    }

    @discardableResult
    func flush() async -> Bool {
        delayedSave?.cancel()
        while let writing {
            if !(await writing.value), dirty { return false }
        }
        guard dirty else { return true }
        return await commit(nil)
    }

    func perform(_ change: WorkflowDocument.Change, visit: UUID) async {
        guard self.visit == visit, !busy, document?.task == task else { return }
        resultCheck = nil
        deciding = true
        defer { deciding = false }
        notice = nil
        error = nil
        guard await flush(), self.visit == visit else { return }
        if await commit(change), self.visit == visit { self.visit = UUID() }
    }

    private func commit(_ change: WorkflowDocument.Change?) async -> Bool {
        guard let snapshot = document else { return false }
        let version = editID
        let request = visit
        let write = Task {
            defer { writing = nil }
            do {
                let saved = try await Task.detached { [store] in try store.save(snapshot, change: change) }.value
                if editID == version {
                    document = saved
                    dirty = false
                } else {
                    // Edits made during an autosave belong to the next write, not the old snapshot.
                    document?.revision = saved.revision
                }
                if !savedTasks.contains(saved.task) {
                    indexRequest = nil
                    savedTasks.append(saved.task)
                }
                saveProblem = nil
                return true
            } catch {
                if change == nil {
                    saveProblem = error.localizedDescription
                } else {
                    if case .stage = change { _ = try? await refreshResults(snapshot, visit: request) }
                    if request == visit { self.error = error.localizedDescription }
                }
                return false
            }
        }
        writing = write
        return await write.value
    }

    private func refreshResults(_ snapshot: WorkflowDocument, visit: UUID) async throws -> WorkflowRun {
        let checked = try await Task.detached { [store] in try store.check(snapshot) }.value
        guard self.visit == visit else { throw CancellationError() }
        document?.run = checked
        return checked
    }

    func checkResults(visit: UUID) async {
        guard self.visit == visit, !busy, run != nil else { return }
        resultCheck = nil
        deciding = true
        defer { deciding = false }
        error = nil
        guard await flush(), self.visit == visit, let snapshot = document, let revision = snapshot.revision else {
            return
        }
        do {
            let checked = try await refreshResults(snapshot, visit: visit)
            guard self.visit == visit else { return }
            resultCheck = WorkflowCheck(
                task: snapshot.task, revision: revision, run: checked.id, stage: checked.stage.id,
                attempt: checked.current.id, files: checked.fileStatuses)
        } catch {
            if self.visit == visit { self.error = error.localizedDescription }
        }
    }

    // A visible report can expire, but only the developer can request a new one.
    func invalidateChangedResults() async {
        guard let check = resultCheck, let snapshot = document else { return }
        do {
            let checked = try await Task.detached { [store] in try store.check(snapshot) }.value
            guard resultCheck?.id == check.id, checked.fileStatuses != check.files else { return }
            document?.run = checked
            throw WorkflowError("Saved files changed since the last check. Check Results again.")
        } catch {
            guard resultCheck?.id == check.id else { return }
            resultCheck = nil
            self.error = error.localizedDescription
        }
    }

    func copyPrompt(visit: UUID, excerpt: () -> String? = { nil }) async {
        guard self.visit == visit, !busy, run != nil else { return }
        resultCheck = nil
        deciding = true
        defer { deciding = false }
        let selected = excerpt()
        guard await flush(), self.visit == visit, let snapshot = document else { return }
        do {
            let checked = try await refreshResults(snapshot, visit: visit)
            guard selected.map({ Data($0.utf8) }) == excerpt().map({ Data($0.utf8) }) else {
                throw WorkflowError("The issue context changed. Review the prompt again.")
            }
            let text = try checked.handoff(excerpt: selected, source: task.issueSource)
            let board = pasteboard ?? .general
            board.clearContents()
            guard board.setString(text, forType: .string) else { throw WorkflowError("Could not copy the prompt.") }
            error = nil
            notice = "Copied. Paste into your CLI and submit there."
        } catch {
            if self.visit == visit { self.error = error.localizedDescription }
        }
    }
}
