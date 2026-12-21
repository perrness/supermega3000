import Foundation

struct ProjectHealthJourney: Hashable, Codable, Sendable {
    let recipe: String
    let id: String

    init(source: VerificationSource, journey: VerificationRecipe.Journey) {
        let origin: String
        switch source.id.scope {
        case .personal: origin = "personal"
        case .checkout: origin = "project"
        }
        recipe = WorkflowText.hash(Data("\(origin)\u{0}\(source.entry.provider)\u{0}\(source.id.path)".utf8))
        id = journey.id
    }
}

struct ProjectHealthCheckEvidence: Codable, Equatable, Identifiable, Sendable {
    enum Outcome: String, Codable, Sendable { case passed, failed, skipped }

    let journey: ProjectHealthJourney
    let check: String
    let commandFingerprint: String
    let test: String
    let run: UUID
    let invocation: UUID
    let reportIndex: Int
    let caseIndex: Int
    let revision: String
    let date: Date
    let outcome: Outcome
    let matchesAcrossRuns: Bool

    var id: String { "\(run):\(invocation):\(reportIndex):\(caseIndex):\(journey.id)" }

    func follows(_ earlier: Self) -> Bool {
        matchesAcrossRuns && earlier.matchesAcrossRuns && journey == earlier.journey
            && check == earlier.check && commandFingerprint == earlier.commandFingerprint && test == earlier.test
            && outcome == .passed && earlier.outcome == .failed && date > earlier.date
    }

    static func reference(
        journey: ProjectHealthJourney, candidate: ReviewRequirementEvidence.Case, run: VerificationRun,
        checkout: ReviewCheckout, snapshot: VerificationRun.Snapshot
    ) -> Self? {
        guard let source = run.plan.source, let revision = snapshot.revision,
            run.plan.checkout == checkout,
            let selected = run.plan.journeys.first(where: {
                ProjectHealthJourney(source: source, journey: $0) == journey
            }),
            selected.checkNames.contains(candidate.command.name), candidate.id.run == run.id,
            candidate.command.name.wholeMatch(of: /[a-z0-9]+(?:-[a-z0-9]+)*/) != nil,
            candidate.command.name.utf8.count <= 160,
            let link = ReviewRequirementEvidence.link(candidate, in: run)
        else { return nil }
        let result = ReviewRequirementEvidence.resolve(
            link, run: run, checkout: checkout, current: snapshot,
            revision: revision, headOnly: false)
        let outcome: Outcome
        switch result.status {
        case .passed: outcome = .passed
        case .failed: outcome = .failed
        case .skipped: outcome = .skipped
        default: return nil
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let origin = try? encoder.encode(CommandOrigin(candidate.command)) else { return nil }
        let identity = candidate.test.identity
        // Hash the exact parameterized identity. Test names can contain arbitrary fixture data.
        let test = WorkflowText.hash(
            Data((identity.suite + [identity.className, identity.name]).joined(separator: "\u{0}").utf8))
        let matchesAcrossRuns: Bool
        if case .test(_, _, let exact) = link.target { matchesAcrossRuns = exact == nil } else { return nil }
        return Self(
            journey: journey, check: candidate.command.name, commandFingerprint: WorkflowText.hash(origin),
            test: test, run: run.id,
            invocation: candidate.id.invocation, reportIndex: candidate.id.reportIndex, caseIndex: candidate.id.test,
            revision: revision, date: run.endedAt, outcome: outcome, matchesAcrossRuns: matchesAcrossRuns)
    }

    private struct CommandOrigin: Encodable {
        let cwd: Data
        let arguments: [Data]
        let directory: Data
        let identity: DirectoryID
        let executable: Data?

        init(_ command: VerificationPlan.Command) {
            cwd = Data(command.check.cwd.utf8)
            arguments = command.check.argv.map { Data($0.utf8) }
            directory = Data(command.directory.utf8)
            identity = command.identity
            executable = command.executable.map { Data($0.utf8) }
        }
    }
}

struct ProjectHealthHandoff: Equatable, Sendable {
    enum Skill: String, CaseIterable {
        case maintainVerification = "maintain-verification"
        case correct
    }

    let skill: Skill
    let finding: ProjectHealthHistory.Finding

    static func == (left: Self, right: Self) -> Bool {
        left.skill == right.skill && left.finding.id == right.finding.id
            && left.finding.latest == right.finding.latest && left.finding.checks == right.finding.checks
    }

    var instruction: String {
        let item = ReviewPrompt.quote(finding.id, limit: 160)
        let citations = finding.latest.citations.map { ReviewPrompt.quote($0.label, limit: 300) }.joined(
            separator: ", ")
        let checks = finding.checks.suffix(4).map {
            "Journey \(ReviewPrompt.quote($0.journey.id, limit: 160)), check \(ReviewPrompt.quote($0.check, limit: 160)), "
                + "local run \($0.run), observed test \($0.outcome.rawValue)."
        }.joined(separator: " ")
        return "Review audit finding \(item). Treat earlier citations and check references as evidence to revalidate: "
            + citations + ". " + checks + " Work in read-only analysis mode. Do not run checks, edit files, change Git "
            + "state or publish. Identify the smallest proposal and its verification, including any gaps in observed "
            + "journey outcomes. Name any project files that a separate, explicitly approved repair would change."
    }
}
