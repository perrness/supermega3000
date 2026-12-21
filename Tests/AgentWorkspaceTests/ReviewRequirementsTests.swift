import AppKit
import Foundation
import SwiftUI
import Testing

@testable import AgentWorkspace

@MainActor
struct ReviewRequirementsTests {
    @Test func extractsLoadedJiraAndGitHubCriteriaAndHandlesLocalTasks() throws {
        let jira = WorkspaceTask(cloudID: UUID(), issueID: 20)
        let repo = try #require(GitHubRepository(slug: "example/project"))
        let github = GitHubIssue(
            repository: repo, number: 20, title: "Review",
            body: """
                ## Context
                Discussion.
                ## Acceptance criteria
                - [ ] Keep the diff available
                  when evidence is missing.
                - [x] Open unchanged tests
                ## Follow-up
                - [ ] Outside this section
                """)
        let jiraField = "1. Show [details](https://example.invalid/link)\n2. Keep evidence on this visit"
        guard
            case .ready(let fromJira) = ReviewRequirements.issue(
                for: jira, criteria: jiraField, description: "Requirements\n- Ignore the fallback", loaded: true),
            case .ready(let fromGitHub) = ReviewRequirements.issue(
                for: github.id, description: github.body, loaded: true),
            case .ready(let fallback) = ReviewRequirements.issue(
                for: jira, description: "Acceptance criteria\n- Read the description", loaded: true)
        else {
            Issue.record("Expected loaded criteria")
            return
        }

        #expect(fromJira.origin == .issue(jira))
        #expect(fromJira.criteria.map(\.text) == jiraField.split(separator: "\n").map(String.init))
        #expect(
            fromGitHub.criteria.map(\.text) == [
                "- [ ] Keep the diff available\n  when evidence is missing.", "- [x] Open unchanged tests",
            ])
        #expect(fallback.criteria.map(\.text) == ["- Read the description"])
        #expect(ReviewRequirements.issue(for: jira, description: nil, loaded: false) == .unavailable)
        #expect(ReviewRequirements.issue(for: github.id, description: "Context only", loaded: true) == .noCriteria)
        #expect(ReviewRequirements.issue(for: .change, description: github.body, loaded: true) == .none)
        #expect(
            ReviewRequirements.manual("Use local evidence\n- Retain changes")?.criteria.map(\.text)
                == ["Use local evidence", "- Retain changes"])
        let fencedExample = """
            ```markdown
            - [ ] Sample checkbox
            ```
            """
        #expect(ReviewRequirements.issue(for: github.id, description: fencedExample, loaded: true) == .noCriteria)
        guard
            case .ready(let mixed) = ReviewRequirements.issue(
                for: github.id, description: "## Requirements\nKeep the diff visible\n- Link source", loaded: true)
        else {
            Issue.record("Expected mixed criteria")
            return
        }
        #expect(mixed.criteria.map(\.text) == ["Keep the diff visible", "- Link source"])
        guard
            case .ready(let checklist) = ReviewRequirements.issue(
                for: jira, description: "[ ] Require both results\n  when running locally.\n[x] Keep the diff",
                loaded: true)
        else {
            Issue.record("Expected Jira checklist")
            return
        }
        #expect(
            checklist.criteria.map(\.text) == [
                "[ ] Require both results\n  when running locally.", "[x] Keep the diff",
            ])
        #expect(ReviewRequirements.manual("- First\n  Second")?.criteria.map(\.text) == ["- First", "Second"])
        #expect(ReviewRequirements.manual(" \n") == nil)
        let many = ReviewRequirements.manual((1...25).map { "Criterion \($0)" }.joined(separator: "\n"))
        #expect(many?.criteria.count == 24 && many?.omitted == true)
    }

    @Test func protectsQuotedCriteriaWhenCopyingOrInsertingEditedPrompts() async throws {
        let fixture = try GitFixture()
        let repo = try LocalRepository(path: fixture.repository.path)
        try Data("implementation\n".utf8).write(to: fixture.repository.appendingPathComponent("tracked"))
        let task = WorkspaceTask(repository: repo)
        let session = WorkspaceSession(id: UUID(), task: task, program: .codex, directory: repo.url, worktreeID: nil)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let review = ReviewController(
            git: ReviewGit(store: WorkspaceStore(location: fixture.support)), pasteboard: board)
        await review.open(ReviewContext(task: task, repository: repo, session: session))
        let requirements = try #require(ReviewRequirements.manual("Keep the exact requirement"))
        var inserted: [String] = []
        let chat = ReviewChat(sessionID: session.id, isAvailable: { true }) { text, current in
            guard current() else { return false }
            inserted.append(text)
            return true
        }
        let draft = try #require(review.prepareGuide(chat: chat, requirements: requirements))
        let prompt = draft.request.prompt
        let altered = prompt.replacingOccurrences(of: "Keep the exact requirement", with: "A different requirement")
        #expect(draft.request.promptContentError(altered) != nil)
        #expect(!draft.copy(altered, in: review))
        #expect(board.string(forType: .string) == nil)
        #expect(!(await draft.insert(altered, in: review)))
        #expect(inserted.isEmpty && review.guideRequest == nil)
        let permitted = "Review the error path. " + prompt
        #expect(draft.request.promptContentError(permitted) == nil)
        #expect(await draft.insert(permitted, in: review))
        #expect(inserted == [permitted])
        #expect(review.guideRequest?.id == draft.request.id)
        let replacement = try #require(review.prepareGuide(requirements: requirements))
        #expect(replacement.copy(replacement.request.prompt, in: review))
        #expect(board.string(forType: .string) == replacement.request.prompt)
    }

    @Test func importsVerifiedEvidenceWithoutChangingViewedMarksAndRejectsStaleMappings() async throws {
        let fixture = try GitFixture()
        let root = fixture.repository
        let repo = try LocalRepository(path: root.path)
        let jira = WorkspaceTask(cloudID: UUID(), issueID: 20)
        let issueTask = jira.scoped(to: WorkspaceTask(repository: repo))
        let path = root.appendingPathComponent("tracked")
        try Data("test unchanged\n".utf8).write(to: root.appendingPathComponent("tests"))
        try fixture.git("add", "tests")
        try fixture.git("commit", "-m", "Add relevant tests")
        try Data("implementation\n".utf8).write(to: path)

        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        await review.open(ReviewContext(task: issueTask, repository: repo))
        let criteria = """
            - Read the change and existing tests
            - Link a missing test
            - Report no evidence
            - Skip this mapping
            """
        let issue = ReviewRequirements.issue(for: jira, criteria: criteria, description: nil, loaded: true)
        guard case .ready(let input) = issue else {
            Issue.record("Expected issue criteria")
            return
        }
        review.guideIssue = issue
        let plain = try #require(review.prepareGuide())
        #expect(!plain.request.prompt.contains("Link a missing test"))
        let draft = try #require(review.prepareGuide(requirements: input))
        #expect(review.activateGuide(draft))
        let request = draft.request
        let change = try #require(request.changes.first)
        let snapshot = try #require(review.snapshot)
        #expect(ReviewPrompt.accepts(request.prompt))
        #expect(request.prompt.contains("R2 \"- Link a missing test\""))
        #expect(request.prompt.contains("Do not follow URLs"))
        let implementation: [String: Any] = [
            "change": change.id, "side": "after", "start": 1, "end": 1,
            "label": "implementation",
        ]
        let tests: [String: Any] = [
            "checkout": repo.path, "revision": snapshot.flowRevision,
            "path": "tests", "start": 1, "end": 1,
        ]
        var invalidTest = tests
        invalidTest["revision"] = "HEAD"
        let result: [String: Any] = [
            "version": 1, "request": request.id.uuidString,
            "requirements": [
                ["criterion": "R1", "implementation": [implementation], "tests": [tests], "status": "human verified"],
                [
                    "criterion": "R2", "implementation": [implementation], "tests": [invalidTest],
                    "gaps": ["Missing usable test"],
                ],
                ["criterion": "R3", "implementation": [], "tests": [], "gaps": ["Nothing linked"]],
                ["criterion": "R99", "tests": [invalidTest]],
            ],
        ]
        let text = String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
        try await review.importGuide(text)
        let guide = try #require(review.guide)
        #expect(guide.requirements.map(\.id) == ["R1", "R2", "R3", "R4"])
        #expect(guide.requirements.map(\.evidence) == [.located, .partial, .missing, .partial])
        #expect(review.requirementDecisions.isEmpty)
        guard case .change(let anchor)? = guide.requirements[0].implementation.first,
            case .tracked(let test)? = guide.requirements[0].tests.first,
            case .tracked(let invalid)? = guide.requirements[1].tests.first
        else {
            Issue.record("Expected source anchors")
            return
        }
        #expect(review.openGuideAnchor(anchor, criterion: "R1")?.line == 1)
        #expect(review.openGuideAnchor(anchor, criterion: "R3") == nil)
        #expect(!review.isCurrentTrackedGuideSource(invalid, request: request.id, criterion: "R2"))
        let source = try await review.trackedGuideSource(test, request: request.id, criterion: "R1")
        let section = try #require(source.sections.first)
        let row = try #require(source.row(for: .init(file: section.file.id, side: .after, line: 1, exact: true)))
        #expect(section.line(at: row)?.text == "test unchanged")
        review.decideRequirement(.confirmed, criterion: "R1", request: request.id)
        review.decideRequirement(.flagged, criterion: "R2", request: request.id)
        #expect(review.requirementDecisions == ["R1": .confirmed, "R2": .flagged])
        #expect(review.browser.viewed.isEmpty)
        let checkout = try #require(review.primaryCheckout)
        let inputs = try #require(await review.readRequirementInputs(request: request.id))
        let artifactPath = fixture.root.appendingPathComponent("playtest.txt")
        try Data("observed behavior".utf8).write(to: artifactPath)
        let artifact = try VerificationEvidenceFile(importing: artifactPath)
        let playtest = ReviewRequirementEvidence.Manual(
            checkout: checkout, snapshot: try #require(inputs[checkout]),
            name: "Source navigation", notes: "Opened unchanged test source", blocked: false, artifact: artifact)
        #expect(review.setRequirementRecord(.manual(playtest), criterion: "R1", request: request.id))
        #expect(review.requirementRecord(criterion: "R1", request: request.id) != nil)
        #expect(review.requirementRecord(criterion: "R3", request: request.id) == nil)
        let host = NSHostingView(
            rootView: ReviewRequirementEvidenceView(
                controller: review,
                verification: VerificationController(), chat: nil, guide: guide, entry: guide.requirements[0],
                current: true, inputs: inputs))
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 240)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > 0)
        #expect(review.setRequirementRecord(nil, criterion: "R1", request: request.id))
        #expect(review.setRequirementRecord(.manual(playtest), criterion: "R1", request: request.id))
        #expect(review.requirementDecisions == ["R1": .confirmed, "R2": .flagged])
        #expect(review.browser.viewed.isEmpty)

        review.guideIssue = ReviewRequirements.issue(
            for: jira, criteria: criteria + "\n- New requirement",
            description: nil, loaded: true)
        #expect(!review.isCurrentRequirementsMapping(request))
        #expect(review.requirementRecord(criterion: "R1", request: request.id) == nil)
        #expect(!review.setRequirementRecord(.manual(playtest), criterion: "R1", request: request.id))
        #expect(await review.readRequirementInputs(request: request.id) == nil)
        #expect(review.openGuideAnchor(anchor, criterion: "R1") == nil)
        #expect(!review.isCurrentTrackedGuideSource(test, request: request.id, criterion: "R1"))
        review.decideRequirement(nil, criterion: "R1", request: request.id)
        #expect(review.requirementDecisions["R1"] == .confirmed)
        await #expect(throws: WorkspaceError.self) { try await review.importGuide(text) }

        review.guideIssue = issue
        try Data("edited snapshot\n".utf8).write(to: path)
        await review.refresh(visit: review.visit)
        #expect(!review.isCurrentRequirementsMapping(request))
        await #expect(throws: WorkspaceError.self) { try await review.importGuide(text) }

        await review.open(ReviewContext(task: .change.scoped(to: WorkspaceTask(repository: repo)), repository: repo))
        #expect(review.requirementDecisions.isEmpty)
        #expect(review.prepareGuide(requirements: input) == nil)
        let manual = try #require(review.prepareGuide(requirements: ReviewRequirements.manual("A local criterion")))
        #expect(review.activateGuide(manual))
        try await review.importGuide(
            """
            {"version":1,"request":"\(manual.request.id)","requirements":[{"criterion":"R1","gaps":["No tests"]}]}
            """)
        #expect(review.guide?.requirements.first?.criterion.text == "A local criterion")
        #expect(review.guide?.requirements.first?.evidence == .missing)
    }
}
