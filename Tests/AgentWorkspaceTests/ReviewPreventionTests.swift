import Foundation
import Testing

@testable import AgentWorkspace

@MainActor
struct ReviewPreventionTests {
    @Test func explicitImplementationNamesItsWorktreeSafeguardAndAllowedFiles() async throws {
        let fixture = try GitFixture()
        let worktree = try await fixture.create()
        let context = ReviewContext(task: worktree.task, repository: worktree.repository, managed: worktree)
        let checkout = try #require(context.checkout)
        let request = ReviewPrevention(
            context: context,
            comparisons: [.init(checkout: checkout, branch: nil, digest: "digest")],
            selection: "Original example in old.swift.")
        let behavior = ReviewPrevention.Behavior(
            expected: "Keep zero.", validExample: "One still works.",
            criterion: "Exit 0 with a zero input.")
        let analysis = request.render(
            behavior: behavior, implementation: nil, additional: "Show the caller.", skill: nil)
        #expect(ReviewPrompt.accepts(analysis))
        #expect(analysis.contains("Respond with analysis only. Do not edit files"))
        #expect(analysis.contains(ReviewPrompt.quote(behavior.expected)))
        #expect(analysis.contains(ReviewPrompt.quote(behavior.validExample)))
        #expect(analysis.contains(ReviewPrompt.quote(behavior.criterion)))
        let implementation = ReviewPrevention.Implementation(
            safeguard: "Add a test for zero.", files: "Tests/Zero.swift")
        #expect(implementation.isSpecified)
        let followUp = request.render(behavior: behavior, implementation: implementation, additional: "", skill: nil)
        #expect(ReviewPrompt.accepts(followUp))
        #expect(!followUp.contains("Respond with analysis only"))
        #expect(followUp.contains("existing orchestrate route"))
        #expect(followUp.contains("workspace choice is Use worktree"))
        #expect(followUp.contains("Worktree Git administration directory identity"))
        #expect(followUp.contains(ReviewPrompt.quote(worktree.path)))
        #expect(followUp.contains("Allowed files: \"Tests/Zero.swift\""))
        #expect(
            followUp.contains("Do not edit team instructions, commit, publish, submit a review or resolve a finding."))
        #expect(followUp.contains("Stop after local verification."))
    }

    @Test(arguments: [
        "../file", "nested/AGENTS.md", "a/b/AgEnTs.OvErRiDe.Md", "AGENTS.override.md", ".agent/VERIFY.md", "/tmp/other",
        ".github/copilot-instructions.md",
    ])
    func teamInstructionAndOutOfCheckoutFilesAreExcluded(_ path: String) {
        #expect(!ReviewPrevention.Implementation(safeguard: "Add a test.", files: path).isSpecified)
        #expect(!ReviewPrevention.Behavior(expected: " \n ").isSpecified)
    }

    @Test func providerAmbiguityAndMissingSkillKeepPlainRequestAvailable() throws {
        let fixture = try GitFixture()
        let repository = try LocalRepository(path: fixture.repository.path)
        let context = ReviewContext(task: .explore, repository: repository)
        let checkout = try #require(context.checkout)
        let request = ReviewPrevention(
            context: context,
            comparisons: [.init(checkout: checkout, branch: nil, digest: "digest")],
            selection: "Original example.")
        let reader = LibraryCatalog(home: fixture.root.path, environment: [:])
        let selected = LibraryCheckout(checkout)
        func lookup(_ provider: Program) -> SkillPrompt? {
            let chat = ReviewChat(
                sessionID: UUID(), provider: provider, isAvailable: { true }, paste: { _, _ in false })
            let launch = SkillLaunch(
                checkout: selected, issue: nil, taskTitle: "Local Review",
                handoff: GuardedPromptHandoff(chat: chat) { true }, reader: reader)
            return ReviewPrevention.correct(in: reader.scan(checkout: selected), launch: launch)
        }
        #expect(lookup(.codex) == nil)
        let plain = request.render(
            behavior: .init(expected: "Keep zero."), implementation: nil, additional: "", skill: nil)
        #expect(plain.hasPrefix("Respond with analysis only"))
        #expect(ReviewPrompt.accepts(plain))
        try writeSkill("correct", to: fixture.repository)
        try writeSkill("correct", to: fixture.repository, location: ".codex/skills")
        #expect(lookup(.codex) == nil)
        #expect(lookup(.copilot)?.command == "/correct")
    }

    @Test func originalEvidenceSurvivesLeavingReviewAndShowsLaterVerification() async throws {
        let fixture = try GitFixture()
        let repository = try LocalRepository(path: fixture.repository.path)
        let context = ReviewContext(task: .explore, repository: repository)
        let checkout = try #require(context.checkout)
        let store = WorkspaceStore(location: fixture.support)
        let git = ReviewGit(store: store)
        let review = ReviewController(git: git)
        let verification = VerificationController(
            runner: VerificationRunner(library: LibraryCatalog(home: fixture.root.path, environment: [:]), store: store)
        )
        try Data("bad input\n".utf8).write(to: fixture.repository.appendingPathComponent("tracked"))
        await review.open(context)
        await review.loadPreviews(visit: review.visit, request: review.browser.loadRequest)
        let diff = review.browser.diff
        let section = try #require(diff.sections.first)
        let request = try #require(
            review.prevention(
                IndexSet(integersIn: section.lines),
                in: diff, visit: review.visit, source: nil))
        verification.retainPrevention(
            .init(
                request: request, behavior: .init(expected: "Require the marker."),
                date: Date(), implementation: nil))
        review.leave()
        let command = try VerificationPlan.Command(
            name: "Marker check",
            check: .init(argv: ["/bin/test", "-f", "marker"], cwd: "."),
            checkout: LibraryCheckout(checkout), path: fixture.environment["PATH"] ?? "")
        let plan = VerificationPlan(
            context: context, checkout: checkout, source: nil, profile: nil,
            commands: [command], journeys: [], evidenceRoot: nil)
        await verification.execute(plan)
        let original = try #require(verification.preventionEvidence[context])
        #expect(original.request == request)
        let failed = try #require(request.observedRun(in: verification.completed, after: original.date))
        #expect(failed.invocations.first?.exitCode == 1)
        try Data().write(to: fixture.repository.appendingPathComponent("marker"))
        await verification.execute(
            .init(
                context: context, checkout: checkout, source: nil, profile: nil,
                commands: [command], journeys: [], evidenceRoot: nil))
        await review.open(context)
        let retained = try #require(verification.preventionEvidence[context])
        #expect(retained.request.selection == request.selection)
        let passed = try #require(retained.request.observedRun(in: verification.completed, after: retained.date))
        #expect(passed.id != failed.id && passed.invocations.first?.exitCode == 0)
    }

    @Test func crossCheckoutScopeCanBeCopiedWithoutAnInsertionTarget() throws {
        let fixture = try GitFixture()
        let other = try GitFixture()
        let repository = try LocalRepository(path: fixture.repository.path)
        let otherRepository = try LocalRepository(path: other.repository.path)
        let context = ReviewContext(task: .explore, repository: repository)
        let first = try #require(context.checkout)
        let second = ReviewCheckout(task: .explore, repository: otherRepository, managed: nil)
        let request = ReviewPrevention(
            context: context,
            comparisons: [
                .init(checkout: first, branch: nil, digest: "first"),
                .init(checkout: second, branch: nil, digest: "second"),
            ], selection: "Selected locations in two checkouts.")
        #expect(request.checkout == nil)
        #expect(
            ReviewPrompt.accepts(
                request.render(
                    behavior: .init(expected: "Keep both working."),
                    implementation: nil, additional: "", skill: nil)))
    }
}
