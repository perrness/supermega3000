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
    private static let recentMarkdownKey = "recentWorkflowMarkdownPaths"
    private static let recentMarkdownLimit = 10
    private let store: WorkflowStore
    private let pasteboard: NSPasteboard?
    private let defaults: UserDefaults
    private(set) var recentMarkdown: [URL] {
        didSet {
            if recentMarkdown != oldValue {
                defaults.set(recentMarkdown.map(\.path), forKey: Self.recentMarkdownKey)
            }
        }
    }
    private(set) var library = WorkflowLibrary()
    private(set) var savedTasks: [WorkspaceTask] = []
    private(set) var indexProblem: String?
    private(set) var document: WorkflowDocument?
    private(set) var task = WorkspaceTask.explore
    private(set) var visit = UUID() {
        didSet {
            outputFiles = nil
            outputProblem = nil
            following.removeAll()
        }
    }
    private(set) var dirty = false
    private(set) var loading = false
    private(set) var deciding = false
    private(set) var resultCheck: WorkflowCheck?
    private(set) var outputFiles: WorkflowOutputFiles?
    private(set) var outputProblem: String?
    private(set) var saveProblem: String?
    var error: String?
    var notice: String?

    @ObservationIgnored private var editID = UUID()
    @ObservationIgnored private var delayedSave: Task<Void, Never>?
    @ObservationIgnored private var writing: Task<Bool, Never>?
    @ObservationIgnored private var indexRequest: UUID?
    @ObservationIgnored private var outputRequest: UUID?
    @ObservationIgnored private var following = Set<String>()

    init(store: WorkflowStore = WorkflowStore(), pasteboard: NSPasteboard? = nil, defaults: UserDefaults = .standard) {
        self.store = store
        self.pasteboard = pasteboard
        self.defaults = defaults
        let paths = defaults.stringArray(forKey: Self.recentMarkdownKey) ?? []
        var seen = Set<String>()
        recentMarkdown = paths.prefix(Self.recentMarkdownLimit).compactMap { path in
            guard path.hasPrefix("/"), seen.insert(path).inserted else { return nil }
            let url = URL(fileURLWithPath: path, isDirectory: false)
            return WorkflowDirectory.isMarkdownFile(url) ? url : nil
        }
    }

    var busy: Bool { loading || deciding }
    var pending: Bool { dirty || writing != nil }
    var run: WorkflowRun? { document?.task == task ? document?.run : nil }
    var chatOnly: Bool { run?.current.state == .chatDraft }
    var outputInstructions: String? { chatOnly ? WorkflowPrompt.chatOutput : outputFiles?.instructions }
    var definitionChanged: Bool {
        guard let definition = run?.definition else { return false }
        guard let latest = library.definitions.first(where: { $0.id == definition.id }) else { return true }
        return (try? WorkflowText.encode(definition)) != (try? WorkflowText.encode(latest))
    }

    func setChatOnly(_ enabled: Bool, visit: UUID) {
        guard self.visit == visit, !busy, run != nil, enabled != chatOnly else { return }
        do {
            try document?.run?.setChatOnly(enabled)
            outputRequest = nil
            recordEdit()
            if !enabled { Task { await refreshOutputFiles(visit: visit) } }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func examples() async -> [WorkflowStep: String] {
        await Task.detached { [store] in store.examples() }.value
    }

    func updateRecentMarkdown(_ url: URL, opened: Bool) {
        var files = recentMarkdown.filter { $0.path != url.path }
        if opened { files.insert(url, at: 0) }
        recentMarkdown = Array(files.prefix(Self.recentMarkdownLimit))
    }

    func clearRecentMarkdown() {
        recentMarkdown = []
    }

    func copyPrompt(
        _ prompt: String, for task: WorkspaceTask, selectedLink: IssueLink? = nil, availableLink: IssueLink? = nil
    ) throws {
        guard self.task == task else { throw WorkflowError("The selected task changed.") }
        guard selectedLink == nil || (selectedLink == availableLink && selectedLink?.source == task.source) else {
            throw WorkflowError("The issue link changed. Review the prompt again.")
        }
        try WorkflowText.check(prompt, limit: WorkflowText.promptLimit, field: "Prompt")
        var text = prompt
        if let selectedLink {
            text += "\n\n" + selectedLink.promptLine
            try WorkflowText.check(text, limit: WorkflowText.promptLimit, field: "Full prompt")
        }
        let board = pasteboard ?? .general
        board.clearContents()
        guard board.setString(text, forType: .string) else { throw WorkflowError("Could not copy the prompt.") }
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

    func prepareDeletion(of task: WorkspaceTask) async throws -> WorkflowStore.Deletion {
        guard savedTasks.contains(task) else { throw WorkflowError.changed }
        if document?.task == task, !(await flush()) {
            throw WorkflowError(saveProblem ?? "Save the pending workflow edits before deleting this task.")
        }
        return try await Task.detached { [store] in try store.prepareDeletion(of: task) }.value
    }

    func delete(_ deletion: WorkflowStore.Deletion) async throws {
        guard savedTasks.contains(deletion.task), !busy, document?.task != deletion.task || !pending else {
            throw WorkflowError.changed
        }
        deciding = true
        defer { deciding = false }
        try await Task.detached { [store] in try store.delete(deletion) }.value
        // A read started before the move must not put the row back.
        indexRequest = nil
        savedTasks.removeAll { $0 == deletion.task }
        if document?.task == deletion.task {
            document = nil
            resultCheck = nil
            visit = UUID()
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
            loading = false
            await refreshOutputFiles(visit: request)
        } catch {
            if request == visit { self.error = error.localizedDescription }
        }
    }

    @discardableResult
    func edit(_ field: WorkflowRun.Edit, text: String, visit: UUID) -> Bool {
        guard self.visit == visit, !busy, run != nil else { return false }
        do {
            try document?.run?.edit(field, text: text)
            if case .output(let name) = field { following.remove(name) }
            recordEdit()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func recordEdit() {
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
    }

    // Follow a new file until the developer edits its draft. Even an intentionally cleared draft is an edit.
    func refreshOutputFiles(visit: UUID, replacing selected: String? = nil) async {
        guard self.visit == visit, !busy, let snapshot = document, let run, run.current.state == .editing else {
            return
        }
        let request = UUID()
        outputRequest = request
        let version = editID
        do {
            let files = try await Task.detached { [store] in try store.outputFiles(for: snapshot) }.value
            guard self.visit == visit, outputRequest == request, editID == version, !busy, !Task.isCancelled else {
                return
            }
            if files != outputFiles { outputFiles = files }
            if outputProblem != nil { outputProblem = nil }
            if let selected, files.contents[selected] == nil {
                error = files.problems[selected] ?? "Missing \(selected).md. Your draft is unchanged."
            }
            for (name, text) in files.contents {
                let draft = run.current.drafts[name]
                guard name == selected || draft == nil || following.contains(name),
                    draft?.utf8.elementsEqual(text.utf8) != true
                else {
                    continue
                }
                if edit(.output(name), text: text, visit: visit) { following.insert(name) }
            }
        } catch {
            guard self.visit == visit, outputRequest == request, !busy, !Task.isCancelled else { return }
            if outputFiles != nil { outputFiles = nil }
            if outputProblem != error.localizedDescription { outputProblem = error.localizedDescription }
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
        notice = nil
        error = nil
        guard await flush(), self.visit == visit else {
            deciding = false
            return
        }
        let saved = await commit(change)
        deciding = false
        if saved, self.visit == visit {
            self.visit = UUID()
            await refreshOutputFiles(visit: self.visit)
        }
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
        await refreshOutputFiles(visit: visit)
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

    func copyPrompt(visit: UUID, issueLink: () -> IssueLink? = { nil }) async {
        guard self.visit == visit, !busy, run != nil, let outputInstructions else { return }
        resultCheck = nil
        deciding = true
        defer { deciding = false }
        let selected = issueLink()
        guard await flush(), self.visit == visit, let snapshot = document else { return }
        do {
            let checked = try await refreshResults(snapshot, visit: visit)
            if !chatOnly {
                let files = try await Task.detached { [store] in try store.outputFiles(for: snapshot) }.value
                guard self.visit == visit else { return }
                guard files.instructions == outputInstructions, files.problems.isEmpty else {
                    throw WorkflowError("Check the result folder in Results before copying the prompt.")
                }
            }
            let text = try checked.handoff(outputInstructions: outputInstructions)
            try copyPrompt(text, for: snapshot.task, selectedLink: selected, availableLink: issueLink())
            error = nil
            notice = chatOnly ? "Copied. Paste into your chat." : "Copied. Paste into your CLI to save the results."
        } catch {
            if self.visit == visit { self.error = error.localizedDescription }
        }
    }
}
