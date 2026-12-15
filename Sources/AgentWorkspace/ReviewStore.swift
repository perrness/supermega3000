import Foundation

struct ReviewDraft: Codable, Identifiable, Sendable {
    static let template = """
        ## Scope
        What problem does this solve, and what is out of scope?

        ## Changes
        Describe committed changes only. Local edits are not included.

        ## Verification
        Not verified. Record the revision, checks actually run, failures, skips and remaining manual checks.

        ## Risks
        What could regress? How can the change be rolled back?

        ## Open questions
        What still needs a decision or a closer look?
        """

    enum Edit {
        case title, body, notes
        case local(String)
        case note(ReviewCriterion)
    }

    let id: UUID
    let checkoutID: String
    let path: String
    let branch: String?
    let base: String
    var title = ""
    var body = template
    var notes = ""
    var assessments: [ReviewAssessment] = []

    init(_ snapshot: ReviewSnapshot) {
        id = UUID()
        checkoutID = snapshot.checkoutID
        path = snapshot.target.checkout.path
        branch = snapshot.target.branch
        base = snapshot.base.name
    }

    func matches(_ snapshot: ReviewSnapshot) -> Bool {
        checkoutID == snapshot.checkoutID && base.utf8.elementsEqual(snapshot.base.name.utf8)
            && snapshot.target.sameBranch(as: branch)
    }

    var localCriteria: [ReviewCriterion] {
        assessments.filter { $0.source == .local }.map {
            ReviewCriterion(source: .local, label: "Local criterion", text: $0.localText, key: $0.id)
        }
    }

    func assessment(_ item: ReviewCriterion) -> ReviewAssessment {
        assessments.first { $0.id == item.id } ?? ReviewAssessment(id: item.id, source: item.source)
    }

    mutating func update(_ entry: ReviewAssessment) throws {
        if let index = assessments.firstIndex(where: { $0.id == entry.id }) {
            assessments[index] = entry
        } else {
            guard assessments.count < 256 else { throw WorkspaceError("Limit: 256 stored criteria per comparison.") }
            assessments.append(entry)
        }
    }

    mutating func edit(_ field: Edit, text: String) throws {
        switch field {
        case .title:
            try Self.checkTitle(text)
            title = text
        case .body:
            try WorkflowText.check(text, limit: 64 * 1024, field: "Description", allowEmpty: true)
            body = text
        case .notes:
            try WorkflowText.check(text, limit: 32 * 1024, field: "Manual notes", allowEmpty: true)
            notes = text
        case .local(let id):
            try WorkflowText.check(text, limit: 4096, field: "Criterion", allowEmpty: true)
            guard let index = assessments.firstIndex(where: { $0.source == .local && $0.id == id }) else {
                throw WorkspaceError.changed
            }
            assessments[index].localText = text
            assessments[index].resetDecision()
        case .note(let item):
            try WorkflowText.check(text, limit: 8192, field: "Evidence note", allowEmpty: true)
            var entry = assessment(item)
            entry.note = text
            entry.resetDecision()
            try update(entry)
        }
    }

    private static func checkTitle(_ text: String) throws {
        try WorkflowText.check(text, limit: 512, field: "Title", allowEmpty: true)
        if text.contains(where: \.isNewline) { throw WorkspaceError("Use one line for the PR title.") }
    }

    func validate() throws {
        guard checkoutID.wholeMatch(of: /[0-9a-f]{64}/) != nil, path.hasPrefix("/"), !base.isEmpty,
            assessments.count <= 256, Set(assessments.map(\.id)).count == assessments.count
        else { throw ReviewStore.damaged }
        try Self.checkTitle(title)
        try WorkflowText.check(body, limit: 64 * 1024, field: "Description", allowEmpty: true)
        try WorkflowText.check(notes, limit: 32 * 1024, field: "Manual notes", allowEmpty: true)
        for entry in assessments {
            guard entry.source == .local ? UUID(uuidString: entry.id) != nil : entry.localText.isEmpty else {
                throw ReviewStore.damaged
            }
            try WorkflowText.check(entry.localText, limit: 4096, field: "Criterion", allowEmpty: true)
            try WorkflowText.check(entry.note, limit: 8192, field: "Evidence note", allowEmpty: true)
        }
    }
}

struct ReviewDocument: Codable, Sendable {
    let task: WorkspaceTask
    var drafts: [ReviewDraft] = []
    var revision: String?
    enum CodingKeys: CodingKey { case task, drafts }

    func validate() throws {
        guard drafts.count <= 64, Set(drafts.map(\.id)).count == drafts.count else {
            throw WorkspaceError("Duplicate drafts or more than 64 saved comparisons. Preserve your edits.")
        }
        for draft in drafts { try draft.validate() }
    }
}

struct ReviewStore: Sendable {
    static let damaged = WorkspaceError("Unreadable review record. Preserve the saved file before restoring it.")
    static let changed = WorkspaceError("Saved review changed. Copy unsaved edits somewhere safe before reloading.")
    private static let limit = 4 * 1024 * 1024
    private struct Record: Codable {
        let document: ReviewDocument
        let checksum: String
    }

    let support: WorkspaceStore

    func savedTasks() throws -> [WorkspaceTask] {
        let folder = try support.directory("Reviews-v1", create: false)
        return try folder?.names(limit: 4096).compactMap { name in
            name.hasSuffix(".json") ? WorkspaceTask(metadata: String(name.dropLast(5))) : nil
        } ?? []
    }

    func open(_ task: WorkspaceTask) throws -> ReviewDocument {
        guard WorkspaceTask(metadata: task.id) == task else { throw Self.damaged }
        guard let folder = try support.directory("Reviews-v1", create: false),
            let data = try folder.read(task.id + ".json", limit: Self.limit)
        else { return ReviewDocument(task: task) }
        guard let record = try? JSONDecoder().decode(Record.self, from: data), record.document.task == task,
            try WorkflowText.hash(WorkflowText.encode(record.document)) == record.checksum
        else { throw Self.damaged }
        var document = record.document
        try document.validate()
        document.revision = WorkflowText.hash(data)
        return document
    }

    func save(_ document: ReviewDocument) throws -> String {
        guard WorkspaceTask(metadata: document.task.id) == document.task,
            let folder = try support.directory("Reviews-v1", create: document.revision == nil)
        else { throw Self.changed }
        try document.validate()
        let checksum = try WorkflowText.hash(WorkflowText.encode(document))
        let data = try WorkflowText.encode(Record(document: document, checksum: checksum))
        guard data.count <= Self.limit else {
            throw WorkspaceError("Review exceeds 4 MiB for this task. Preserve your edits before reloading.")
        }
        let name = document.task.id + ".json"
        return try folder.locked {
            guard try folder.read(name, limit: Self.limit).map(WorkflowText.hash) == document.revision,
                try folder.publish(data, as: name, replace: document.revision != nil)
            else { throw Self.changed }
            return WorkflowText.hash(data)
        }
    }
}
