import Foundation

struct WorkflowDocument: Codable, Sendable {
    let task: WorkspaceTask
    var run: WorkflowRun?
    var otherRuns: [WorkflowRun] = []
    var revision: String?
    enum CodingKeys: CodingKey { case task, run, otherRuns }

    enum Change: Sendable {
        case start(WorkflowDefinition)
        case select(UUID)
        case stage(WorkflowRun.Action)
    }

    func validate(for expected: WorkspaceTask) throws {
        guard task == expected, WorkspaceTask(metadata: task.id) == task, let run else { throw WorkflowError.damaged }
        var ids = Set<UUID>()
        for saved in otherRuns + [run] {
            guard ids.insert(saved.id).inserted else { throw WorkflowError.damaged }
            try saved.validate()
            let versions = saved.history + saved.accepted + [saved.current]
            guard versions.count <= 256, versions.reduce(0, { $0 + $1.artifacts.count }) <= 256 else {
                throw WorkflowError("This run has reached the history limit. Keep it and start another run.")
            }
        }
    }
}

extension WorkflowStore {
    private static let record = "runs-v1.json"
    private static let recordLimit = 16 * 1024 * 1024

    private struct Record: Codable {
        let document: WorkflowDocument
        let checksum: String
    }

    func savedTasks() throws -> [WorkspaceTask] {
        let root = try directory("Workflow Runs", create: false)
        return try root?.names(limit: 4096).compactMap(WorkspaceTask.init(metadata:)) ?? []
    }

    private func runs(for task: WorkspaceTask, create: Bool) throws -> WorkflowDirectory? {
        guard WorkspaceTask(metadata: task.id) == task else { throw WorkflowError.damaged }
        return try directory("Workflow Runs", create: create)?.child(task.id, create: create)
    }

    struct Deletion: Sendable {
        let task: WorkspaceTask
        let workflow: String
        let runCount: Int
        fileprivate let directory: DirectoryID
        fileprivate let revision: String
    }

    func prepareDeletion(of task: WorkspaceTask) throws -> Deletion {
        guard let folder = try runs(for: task, create: false) else { throw WorkflowError.changed }
        let directory = try DirectoryID(folder.path)
        let document = try open(task, readArtifacts: false)
        guard let run = document.run, let revision = document.revision else { throw WorkflowError.changed }
        return Deletion(
            task: task, workflow: run.definition.title, runCount: 1 + document.otherRuns.count,
            directory: directory, revision: revision)
    }

    func delete(_ deletion: Deletion) throws {
        guard let folder = try runs(for: deletion.task, create: false) else { throw WorkflowError.changed }
        try folder.locked {
            // The confirmation belongs to this exact local folder and revision.
            try compare(deletion.revision, in: folder)
            guard try DirectoryID(folder.path) == deletion.directory else { throw WorkflowError.changed }
            try moveToTrash(URL(fileURLWithPath: folder.path, isDirectory: true))
        }
    }

    func open(_ task: WorkspaceTask, readArtifacts: Bool = true) throws -> WorkflowDocument {
        guard let folder = try runs(for: task, create: false) else { return WorkflowDocument(task: task) }
        guard let data = try folder.read(Self.record, limit: Self.recordLimit),
            let record = try? JSONDecoder().decode(Record.self, from: data),
            record.checksum == (try WorkflowText.hash(WorkflowText.encode(record.document)))
        else { throw WorkflowError.damaged }
        var document = record.document
        try document.validate(for: task)
        document.revision = WorkflowText.hash(data)
        if readArtifacts {
            document.run?.readArtifacts(in: folder, includingHistory: true)
            document.run?.updateDraftHeadings()
        }
        return document
    }

    func outputFiles(for document: WorkflowDocument) throws -> WorkflowOutputFiles {
        guard let run = document.run, document.revision != nil,
            let folder = try runs(for: document.task, create: false)
        else { throw WorkflowError.changed }
        return try WorkflowOutputFiles(in: run.outputDirectory(in: folder), names: run.stage.outputs)
    }

    func check(_ document: WorkflowDocument) throws -> WorkflowRun {
        guard var run = document.run, let revision = document.revision,
            let folder = try runs(for: document.task, create: false)
        else { throw WorkflowError.changed }
        try compare(revision, in: folder)
        try run.validate()
        run.readArtifacts(in: folder, includingHistory: false)
        return run
    }

    private func compare(_ revision: String?, in folder: WorkflowDirectory) throws {
        let data = try folder.read(Self.record, limit: Self.recordLimit)
        guard data.map(WorkflowText.hash) == revision else { throw WorkflowError.changed }
    }

    // Only the caller's returned copy reflects a committed decision. Unreferenced files are never adopted.
    func save(_ original: WorkflowDocument, change: WorkflowDocument.Change? = nil) throws -> WorkflowDocument {
        var document = original
        if case .start(let definition) = change {
            guard let fresh = try library().definitions.first(where: { $0.id == definition.id }),
                try WorkflowText.encode(fresh) == WorkflowText.encode(definition)
            else { throw WorkflowError("The workflow files changed. Reload and choose a workflow again.") }
            if let run = document.run { document.otherRuns.append(run) }
            document.run = try WorkflowRun(definition)
        }
        guard document.run != nil, let folder = try runs(for: document.task, create: document.revision == nil)
        else { throw WorkflowError.changed }
        return try folder.locked {
            try compare(document.revision, in: folder)
            switch change {
            case .select(let id):
                guard let index = document.otherRuns.firstIndex(where: { $0.id == id }), let current = document.run
                else { throw WorkflowError.changed }
                document.run = document.otherRuns.remove(at: index)
                document.otherRuns.append(current)
                document.run?.readArtifacts(in: folder, includingHistory: true)
            case .stage(let action):
                document.run?.readArtifacts(in: folder, includingHistory: false)
                // Reopening an intact result and starting over with a missing one are different decisions.
                guard original.run?.unavailable?.id == document.run?.unavailable?.id else {
                    throw WorkflowError("Saved results changed. Check the affected stage before trying again.")
                }
                try document.run?.apply(action)
            case .start, nil: break
            }

            if change != nil { document.run?.updateDraftHeadings() }
            try document.validate(for: original.task)
            let checksum = try WorkflowText.hash(WorkflowText.encode(document))
            let data = try WorkflowText.encode(Record(document: document, checksum: checksum))
            guard data.count <= Self.recordLimit else {
                throw WorkflowError(
                    "Workflow records exceed 16 MiB for this task. Preserve your drafts before reloading.")
            }
            if case .stage(.submit) = change, let run = document.run {
                try run.current.publish(in: folder, working: run.outputDirectory(in: folder))
            }
            try compare(document.revision, in: folder)
            guard try folder.publish(data, as: Self.record, replace: document.revision != nil) else {
                throw WorkflowError.changed
            }
            document.revision = WorkflowText.hash(data)
            return document
        }
    }
}

extension WorkflowRun {
    fileprivate mutating func updateDraftHeadings() {
        guard current.editing else { return }
        current.prompt = WorkflowPrompt.updatingHeadings(in: current.prompt, for: stage)
    }

    fileprivate func outputDirectory(in folder: WorkflowDirectory) throws -> WorkflowDirectory {
        guard let run = try folder.child(id.uuidString, create: true),
            let attempt = try run.child("\(stage.id)-\(current.id.uuidString)", create: true)
        else { throw WorkflowError.changed }
        return attempt
    }

    fileprivate mutating func readArtifacts(in folder: WorkflowDirectory, includingHistory: Bool) {
        for index in accepted.indices { accepted[index].readArtifacts(in: folder) }
        current.readArtifacts(in: folder)
        if includingHistory {
            for index in history.indices { history[index].readArtifacts(in: folder) }
        }
    }
}

extension WorkflowAttempt {
    fileprivate mutating func readArtifacts(in folder: WorkflowDirectory) {
        for (name, artifact) in artifacts {
            let file = artifact.filename(attempt: id, name: name)
            artifacts[name]?.text = nil
            do {
                guard let data = try folder.read(file, limit: WorkflowText.resultLimit) else {
                    artifacts[name]?.status = .missing
                    continue
                }
                guard WorkflowText.hash(data) == artifact.digest else {
                    artifacts[name]?.status = .changed
                    continue
                }
                artifacts[name]?.text = try WorkflowDirectory.decode(data, name: file, limit: WorkflowText.resultLimit)
                artifacts[name]?.status = .matches
            } catch {
                artifacts[name]?.status = .unreadable
            }
        }
    }

    fileprivate func publish(in folder: WorkflowDirectory, working: WorkflowDirectory) throws {
        for (name, artifact) in artifacts {
            guard let text = artifact.text else { throw WorkflowError.damaged }
            let data = Data(text.utf8)
            // Manual results get a plain filename too. Never overwrite an agent's file with edits from the app.
            _ = try working.publish(data, as: "\(name).md")
            let file = artifact.filename(attempt: id, name: name)
            if try !folder.publish(data, as: file) {
                // Retrying after an interrupted publication is safe only for byte-identical content.
                guard try folder.read(file, limit: WorkflowText.resultLimit) == data else {
                    throw WorkflowError(
                        "A different \(name).md exists for this attempt. Inspect it or retry the stage.")
                }
            }
        }
    }
}
