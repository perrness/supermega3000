import Foundation

struct ReviewVersion: Identifiable, Equatable, Sendable {
    let task: WorkspaceTask
    let revision: String
    let id: UUID
    let attempt: UUID
    let label: String
}

struct ReviewWorkflow: Sendable {
    let version: ReviewVersion
    let run: WorkflowRun

    var attempts: [WorkflowAttempt] { run.accepted + [run.current] }

    var criteria: [ReviewCriterion] {
        zip(run.definition.stages, attempts).map { stage, version in
            ReviewCriterion(
                source: .workflow, label: "Workflow · \(version.label)", text: stage.criteria,
                key: "\(run.id):\(version.id)")
        }
    }
}

extension WorkflowStore {
    func reviewVersions(_ task: WorkspaceTask) throws -> [ReviewVersion] {
        let document = try open(task, readArtifacts: false)
        guard let run = document.run, let revision = document.revision else { return [] }
        return ([run] + document.otherRuns.reversed()).map { item in
            ReviewVersion(
                task: task, revision: revision, id: item.id, attempt: item.current.id,
                label: "\(item.definition.title) · \(item.id.uuidString.prefix(8)) · \(item.current.label)")
        }
    }

    func review(_ version: ReviewVersion) throws -> ReviewWorkflow {
        var document = try open(version.task, readArtifacts: false)
        guard document.revision == version.revision, let current = document.run,
            let chosen = ([current] + document.otherRuns).first(where: { $0.id == version.id }),
            chosen.current.id == version.attempt
        else { throw WorkflowError.changed }
        // Change only this read's copy. Never select a run, submit, approve or advance in M5.
        document.run = chosen
        return ReviewWorkflow(version: version, run: try check(document))
    }
}

struct ReviewCriterion: Identifiable, Sendable {
    enum Source: String, Codable, Sendable { case local, jira, workflow }

    let id: String
    let source: Source
    let label: String
    let text: String

    init(source: Source, label: String, text: String, key: String) {
        self.source = source
        self.label = label
        self.text = text
        id = source == .local ? key : WorkflowText.hash(Data("\(source.rawValue):\(key)\0\(text)".utf8))
    }
}

struct ReviewIssue {
    let field: CriteriaField
    let details: JiraDetails?

    private func supported(_ text: String) -> Bool {
        (try? WorkflowText.check(text, limit: WorkflowText.sourceLimit, field: "Jira text")) != nil
    }

    var description: String? {
        guard let text = details?.description?.value, supported(text) else { return nil }
        return text
    }

    var criteriaProblem: String? {
        guard let text = details?.criteria?.value else { return nil }
        if !supported(text) || text.split(maxSplits: 64, whereSeparator: \.isNewline).count > 64 {
            return "Mapped criteria omitted. Check Issue Details. Review supports 64 lines and 32 KiB of plain text."
        }
        return nil
    }

    var criteria: [ReviewCriterion] {
        guard case .mapped(let id) = field, let text = details?.criteria?.value, criteriaProblem == nil else {
            return []
        }
        let lines = text.split(whereSeparator: \.isNewline)
        return lines.enumerated().compactMap { index, line in
            guard !line.allSatisfy(\.isWhitespace) else { return nil }
            let label = "Jira · \(id) · \(index + 1)"
            return ReviewCriterion(source: .jira, label: label, text: String(line), key: "\(id):\(index)")
        }
    }
}

struct ReviewScope: Codable, Equatable, Sendable {
    let visit: UUID
    let snapshot: String
    let jira: UUID?
    let run: UUID?
    let attempt: UUID?
    let revision: String?
    let report: String?
    let imported: UUID?
}

struct ReviewAssessment: Codable, Identifiable, Sendable {
    enum Decision: String, Codable, CaseIterable, Sendable {
        case unverified = "Unverified"
        case manual = "Manual check"
        case failed = "Not met"
        case met = "Met"
    }

    let id: String
    let source: ReviewCriterion.Source
    var localText = ""
    var note = ""
    var decision = Decision.unverified
    var scope: ReviewScope?
    var assessed: Date?

    mutating func resetDecision() {
        decision = .unverified
        scope = nil
        assessed = nil
    }

    func effective(in current: ReviewScope?) -> Decision {
        guard let current, current == scope else { return .unverified }
        return decision
    }
}
