import AppKit
import Darwin
import Foundation
import Testing

@testable import AgentWorkspace

private final class WorkflowFixture {
    let root = URL(fileURLWithPath: "/private/tmp/aw-flow-\(UUID())", isDirectory: true)
    var store: WorkflowStore {
        WorkflowStore(support: WorkspaceStore(location: root.appendingPathComponent("Support")))
    }
    var library: URL { root.appendingPathComponent("Support/Workflows") }

    func saved(_ task: WorkspaceTask) -> URL {
        root.appendingPathComponent("Support/Workflow Runs/\(task.id)")
    }

    init() throws {
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func definition(_ id: String = "structured") throws -> WorkflowDefinition {
        try #require(store.library().definitions.first { $0.id == id })
    }
}

private let example = """
    # Workflow with two results
    id: example
    title: "Investigate: then propose"
    stages:
      - id: inspect
        goal: >-
          Read with
          care
        prompt: inspect.md
        inputs: []
        outputs: [notes, options]
        criteria: Cite evidence.
        approval: false
        session: choice
      - id: plan
        goal: Plan only
        prompt: plan.md
        inputs:
          - notes
        outputs: [plan]
        criteria: Include tests.
        approval: true
        session: reuse
        model: preferred
        effort: high
    """

private func parse(_ source: String = example) throws -> WorkflowDefinition {
    try WorkflowDefinition(source: "example.yaml", yaml: source) { "Source of \($0)" }
}

struct WorkflowLibraryTests {
    @Test func acceptsOrderedStagesButNotCoercionAmbiguityOrExecutionSyntax() throws {
        let definition = try parse()
        #expect(definition.stages.map(\.goal) == ["Read with care", "Plan only"])
        #expect(definition.stages[1].inputs == ["notes"])
        #expect(definition.stages[1].model == "preferred")
        for (old, new) in [
            ("id: example", "id: example\nid: second"), ("id: plan", "id: inspect"),
            ("[plan]", "[notes]"), ("[notes, options]", "[notes, notes]"), ("[plan]", "[]"),
            ("- notes", "- unavailable"), ("inputs: []", "inputs: [plan]"),
            ("approval: true", "approval: yes"), ("approval: true", "approval: \"false\""),
            ("approval: true", "appr0val: false"), ("session: reuse", "session: automatic"),
            ("inspect.md", "!load inspect.md"), ("id: example", "id: &x example"),
            ("title: ", "title: *alias #"), ("id: example", "id: example\nexecute: false"),
            ("inputs: []", "inputs: " + String(repeating: "[", count: 2048)),
            ("[plan]", "[../unsafe]"), ("id: example", "id: \"a\\u0000b\""),
        ] {
            #expect(throws: WorkflowError.self) { try parse(example.replacingOccurrences(of: old, with: new)) }
        }
        #expect(throws: WorkflowError.self) { try parse(example + "\n---\n" + example) }
        for name in ["../plan.md", "/tmp/plan.md", "sub/plan.md", "~user/plan.md", "plan.txt", "Plan.md"] {
            #expect(throws: WorkflowError.self) {
                let source = example.replacingOccurrences(of: "inspect.md", with: name)
                return try WorkflowDefinition(source: "unsafe.yaml", yaml: source) {
                    Issue.record("Read unsafe prompt \($0)")
                    return "unsafe"
                }
            }
        }
    }
}

struct WorkflowRunTests {
    @Test func usesOnlyDeclaredAcceptedInputsAndKeepsOptInContextOutOfTheDraft() throws {
        var run = try WorkflowRun(parse())
        let draft = run.current.prompt + "\nLocal context: inspect {{source}}"
        try run.edit(.prompt, text: draft)
        let repo = try #require(GitHubRepository(remote: "git@github.com:example/sample"))
        let issue = GitHubIssue(repository: repo, number: 12, title: "Title", body: "Private issue text")
        let link = try #require(IssueLink(github: issue))
        let handoff = try run.handoff(issueLink: link)
        #expect(handoff == draft + "\n\nIssue: https://github.com/example/sample/issues/12")
        #expect(try run.handoff() == draft)
        #expect(!String(decoding: try WorkflowText.encode(run), as: UTF8.self).contains("github.com"))
        var full = run
        try full.edit(.prompt, text: String(repeating: "a", count: WorkflowText.promptLimit))
        #expect(throws: WorkflowError.self) { try full.handoff(issueLink: link) }
        #expect(throws: WorkflowError.self) { try run.apply(.advance) }
        #expect(throws: WorkflowError.self) { try run.edit(.output("unknown"), text: "not a result") }
        try run.edit(.output("notes"), text: "# Cause\n{{source}}\n![](file:///example)")
        try run.edit(.output("options"), text: " \n")
        #expect(throws: WorkflowError.self) { try run.apply(.submit) }
        try run.edit(.output("options"), text: "Unrelated result")
        try run.apply(.submit)
        #expect(throws: WorkflowError.self) { try run.apply(.approve) }
        try run.apply(.advance)
        #expect(run.current.prompt.contains("> # Cause\n> {{source}}\n> ![](file:///example)"))
        #expect(!run.current.prompt.contains("Unrelated result"))
        #expect(run.current.inputs["notes"]?.attempt == run.accepted[0].id)
    }

    @Test func rejectedRevisedAndRetriedVersionsNeverInheritApproval() throws {
        var run = try WorkflowRun(WorkflowFixture().definition())
        try run.edit(.output("investigation"), text: "Evidence v1")
        try run.apply(.submit)
        try run.apply(.advance)
        try run.edit(.output("plan"), text: "Too broad")
        try run.apply(.submit)
        let first = run.current.id
        #expect(throws: WorkflowError.self) { try run.apply(.advance) }
        #expect(throws: WorkflowError.self) { try run.apply(.requestChanges) }
        try run.edit(.feedback, text: "Narrow the scope")
        #expect(throws: WorkflowError.self) { try run.apply(.approve) }
        try run.apply(.requestChanges)
        #expect(run.history[0].id == first)
        #expect(run.history[0].state == .changesRequested)
        #expect(run.current.id != first)
        #expect(run.current.prompt.contains("Narrow the scope"))
        #expect(run.current.prompt.contains("> Too broad"))
        #expect(run.current.drafts.isEmpty)
        #expect(throws: WorkflowError.self) { try run.apply(.approve) }
        try run.edit(.output("plan"), text: "Revised")
        try run.apply(.submit)
        try run.apply(.approve)
        #expect(run.stage.id == "plan")
        #expect(throws: WorkflowError.self) { try run.edit(.output("plan"), text: "unauthorized change") }
        try run.apply(.revise)
        #expect(run.current.result("plan") == "Revised")
        #expect(run.current.approval == nil)
        try run.edit(.output("plan"), text: "Reviewed again")
        try run.apply(.submit)
        #expect(throws: WorkflowError.self) { try run.apply(.advance) }
        try run.apply(.approve)
        try run.apply(.retry)
        #expect(run.current.approval == nil)
        #expect(run.current.drafts.isEmpty)
        try run.edit(.output("plan"), text: "Final approved plan")
        try run.apply(.submit)
        #expect(throws: WorkflowError.self) { try run.apply(.advance) }
        try run.apply(.approve)
        let approval = try #require(run.current.approval)
        try run.apply(.advance)
        #expect(run.current.prompt.contains("> Final approved plan"))
        #expect(!run.current.prompt.contains("Too broad"))
        try run.edit(.output("implementation"), text: "Actual result")
        try run.apply(.submit)
        try run.apply(.advance)
        try run.edit(.output("verification"), text: "Failed")
        try run.apply(.retry)
        #expect(run.history.last?.result("verification") == "Failed")
        try run.edit(.output("verification"), text: "Passed")
        try run.apply(.submit)
        try run.apply(.advance)
        #expect(run.finished)
        #expect(throws: WorkflowError.self) { try run.apply(.advance) }
        try run.apply(.reopen(run.accepted[0].id))
        #expect(run.stage.id == "investigate")
        #expect(!run.finished && run.accepted.isEmpty)
        #expect(run.history.contains { $0.approval == approval })
        #expect(run.history.last?.result("verification") == "Passed")
        try run.edit(.output("investigation"), text: "Evidence v2")
        try run.apply(.submit)
        try run.apply(.advance)
        #expect(run.current.prompt.contains("Evidence v2"))
        #expect(!run.current.prompt.contains("Evidence v1"))
        try run.edit(.output("plan"), text: "Final approved plan")
        try run.apply(.submit)
        run.current.approval = approval
        #expect(throws: WorkflowError.self) { try run.apply(.advance) }
    }
}

struct WorkflowStoreTests {
    @Test func restoresPinnedRunsEditsAndSelectionsWithoutIssueOrDefinitionFiles() throws {
        let fixture = try WorkflowFixture()
        let store = fixture.store
        let task = WorkspaceTask(cloudID: UUID(), issueID: 17)
        let definition = try fixture.definition()
        var document = try store.save(store.open(task), change: .start(definition))
        let first = try #require(document.run?.id)
        try document.run?.edit(.output("investigation"), text: "# Actual result")
        document = try store.save(document, change: .stage(.submit))
        document = try store.save(document, change: .stage(.advance))
        try document.run?.edit(.output("plan"), text: "Plan")
        document = try store.save(document, change: .stage(.submit))
        document = try store.save(document, change: .stage(.approve))
        let reviewed = try #require(document.run?.current)
        document = try store.save(document, change: .start(try fixture.definition("investigation")))
        let second = try #require(document.run?.id)
        try document.run?.edit(.prompt, text: "Only my draft")
        document = try store.save(document)
        #expect(try store.open(.explore).run == nil)
        #expect(try store.open(WorkspaceTask(cloudID: UUID(), issueID: 17)).run == nil)
        #expect(try store.savedTasks() == [task])
        try FileManager.default.removeItem(at: fixture.library.appendingPathComponent("plan.md"))
        #expect(throws: WorkflowError.self) { try store.save(document, change: .start(definition)) }
        let reopened = try fixture.store.open(task)
        #expect(reopened.run?.id == second)
        #expect(reopened.run?.current.prompt == "Only my draft")
        _ = try store.save(reopened, change: .select(first))
        let back = try fixture.store.open(task)
        #expect(back.run?.current.id == reviewed.id)
        #expect(back.run?.current.approval == reviewed.approval)
        #expect(back.run?.current.result("plan") == "Plan")
        let advanced = try store.save(back, change: .stage(.advance))
        #expect(advanced.run?.current.prompt.contains("> # Actual result") == true)
        #expect(advanced.run?.current.prompt.contains("> Plan") == true)
    }

    @Test func refusesReplacedOrMissingResultsBeforeApprovalAdvanceAndHandoff() throws {
        let fixture = try WorkflowFixture()
        let store = fixture.store
        let task = WorkspaceTask.change
        var document = try store.save(store.open(task), change: .start(fixture.definition()))
        try document.run?.edit(.output("investigation"), text: "café")
        document = try store.save(document, change: .stage(.submit))
        let attempt = try #require(document.run?.current)
        let artifact = try #require(attempt.artifacts["investigation"])
        let file = fixture.saved(task).appendingPathComponent(
            artifact.filename(attempt: attempt.id, name: "investigation"))
        document = try store.save(document, change: .stage(.advance))
        try Data("cafe\u{301}".utf8).write(to: file)
        #expect(throws: WorkflowError.self) { try store.check(document).handoff() }
        try Data("café".utf8).write(to: file)
        try document.run?.edit(.output("plan"), text: "Only reviewed content")
        document = try store.save(document, change: .stage(.submit))
        try FileManager.default.removeItem(at: file)
        #expect(throws: WorkflowError.self) { try store.save(document, change: .stage(.approve)) }
        try Data("café".utf8).write(to: file)
        document = try store.save(document, change: .stage(.approve))
        try Data("Replaced".utf8).write(to: file)
        #expect(throws: WorkflowError.self) { try store.save(document, change: .stage(.advance)) }
        let restored = try store.open(task)
        #expect(restored.run?.unavailable?.id == attempt.id)
        let recovered = try store.save(restored, change: .stage(.reopen(attempt.id)))
        #expect(recovered.run?.stage.id == "investigate")
        #expect(recovered.run?.current.drafts.isEmpty == true)
        #expect(recovered.run?.history.last?.result("plan") == "Only reviewed content")
        #expect(try String(contentsOf: file, encoding: .utf8) == "Replaced")
    }

    @Test func staleWritersInterruptedReviewAndDamagedRecordsNeverOverwriteWork() throws {
        let fixture = try WorkflowFixture()
        let store = fixture.store
        let task = WorkspaceTask.investigate
        var document = try store.save(store.open(task), change: .start(fixture.definition("investigation")))
        let stale = document
        try document.run?.edit(.output("investigation"), text: "Pending")
        document = try store.save(document)
        #expect(throws: WorkflowError.changed) { try store.save(stale, change: .stage(.retry)) }
        let folder = fixture.saved(task)
        let id = try #require(document.run?.current.id)
        let name = WorkflowArtifact("Pending").filename(attempt: id, name: "investigation")
        let conflict = folder.appendingPathComponent(name)
        try Data("Other work".utf8).write(to: conflict)
        #expect(throws: WorkflowError.self) { try store.save(document, change: .stage(.submit)) }
        #expect(try String(contentsOf: conflict, encoding: .utf8) == "Other work")
        #expect(try store.open(task).run?.current.state == .editing)
        try Data("Pending".utf8).write(to: conflict)
        document = try store.save(document, change: .stage(.submit))
        #expect(document.run?.current.state == .review)
        let record = folder.appendingPathComponent("runs-v1.json")
        let data = try String(contentsOf: record, encoding: .utf8)
        let altered = data.replacingOccurrences(of: "Investigation only", with: "A different title")
        try Data(altered.utf8).write(to: record)
        #expect(throws: WorkflowError.damaged) { try store.open(task) }
        #expect(throws: WorkflowError.changed) { try store.save(document, change: .stage(.advance)) }
        #expect(try String(contentsOf: record, encoding: .utf8) == altered)
    }
}

@MainActor
struct WorkflowControllerTests {
    @Test func checksSavedAttemptWithoutSubmittingAndInvalidatesOnEditsDecisionsAndNewVisits() async throws {
        let fixture = try WorkflowFixture()
        let flows = WorkflowController(store: fixture.store)
        await flows.load(.explore)
        await flows.perform(.start(try fixture.definition()), visit: flows.visit)
        let visit = flows.visit
        await flows.checkResults(visit: visit)
        #expect(flows.resultCheck?.files == ["investigation": .empty])
        flows.edit(.output("investigation"), text: "Done! All tests passed.", visit: visit)
        #expect(flows.resultCheck == nil)
        await flows.checkResults(visit: visit)
        #expect(flows.resultCheck?.files == ["investigation": .draft])
        #expect(flows.run?.current.state == .editing)
        await flows.perform(.stage(.submit), visit: visit)
        #expect(flows.resultCheck == nil)
        await flows.perform(.stage(.advance), visit: flows.visit)
        flows.edit(.output("plan"), text: "Draft", visit: flows.visit)
        await flows.perform(.stage(.submit), visit: flows.visit)
        let pending = try #require(flows.run)
        let saved = flows.document?.revision
        await flows.checkResults(visit: flows.visit)
        let report = try #require(flows.resultCheck)
        #expect(report.task == .explore && report.run == pending.id)
        #expect(report.stage == "plan" && report.attempt == pending.current.id)
        #expect(report.files == ["investigation": .matches, "plan": .matches])
        #expect(try fixture.store.open(.explore).revision == saved)
        #expect(flows.run?.current.approval == nil && flows.run?.outstanding != nil)
        await flows.perform(.stage(.approve), visit: flows.visit)
        #expect(flows.resultCheck == nil && flows.run?.current.id == pending.current.id)
        await flows.checkResults(visit: flows.visit)
        await flows.perform(.stage(.revise), visit: flows.visit)
        #expect(flows.resultCheck == nil && flows.run?.current.approval == nil)
        await flows.checkResults(visit: flows.visit)
        #expect(flows.resultCheck?.attempt != pending.current.id)
        #expect(flows.resultCheck?.files["plan"] == .draft)
        let oldVisit = flows.visit
        await flows.perform(.stage(.retry), visit: oldVisit)
        await flows.checkResults(visit: oldVisit)
        #expect(flows.resultCheck == nil)
        await flows.checkResults(visit: flows.visit)
        #expect(flows.resultCheck?.files["plan"] == .empty)
        await flows.perform(.stage(.reopen(pending.accepted[0].id)), visit: flows.visit)
        #expect(flows.resultCheck == nil && flows.run?.stage.id == "investigate")
        await flows.checkResults(visit: flows.visit)
        await flows.load(.explore)
        #expect(flows.resultCheck == nil)
    }

    @Test func invalidatesChecksOnChangedInputMissingResultAndAnotherWritersRevision() async throws {
        let fixture = try WorkflowFixture()
        let flows = WorkflowController(store: fixture.store)
        await flows.load(.change)
        await flows.perform(.start(try fixture.definition()), visit: flows.visit)
        flows.edit(.output("investigation"), text: "Original", visit: flows.visit)
        await flows.perform(.stage(.submit), visit: flows.visit)
        await flows.perform(.stage(.advance), visit: flows.visit)
        flows.edit(.output("plan"), text: "Plan", visit: flows.visit)
        await flows.perform(.stage(.submit), visit: flows.visit)
        let run = try #require(flows.run)
        func file(_ name: String, _ attempt: WorkflowAttempt) throws -> URL {
            let artifact = try #require(attempt.artifacts[name])
            return fixture.saved(.change).appendingPathComponent(artifact.filename(attempt: attempt.id, name: name))
        }
        let input = try file("investigation", run.accepted[0])
        let plan = try file("plan", run.current)
        await flows.checkResults(visit: flows.visit)
        try Data("Replaced".utf8).write(to: input)
        await flows.invalidateChangedResults()
        #expect(flows.resultCheck == nil && flows.run?.unavailable?.id == run.accepted[0].id)
        try FileManager.default.removeItem(at: plan)
        await flows.checkResults(visit: flows.visit)
        #expect(flows.resultCheck?.files == ["investigation": .changed, "plan": .missing])
        await flows.perform(.stage(.approve), visit: flows.visit)
        #expect(flows.run?.current.approval == nil)
        try Data("Original".utf8).write(to: input)
        try Data("Plan".utf8).write(to: plan)
        await flows.checkResults(visit: flows.visit)
        await flows.perform(.stage(.approve), visit: flows.visit)
        #expect(flows.run?.current.approval != nil)
        await flows.checkResults(visit: flows.visit)
        try Data("Another plan".utf8).write(to: plan)
        await flows.perform(.stage(.advance), visit: flows.visit)
        #expect(flows.resultCheck == nil && flows.run?.stage.id == "plan")
        try FileManager.default.removeItem(at: plan)
        try FileManager.default.createSymbolicLink(at: plan, withDestinationURL: input)
        await flows.checkResults(visit: flows.visit)
        #expect(flows.resultCheck?.files["plan"] == .unreadable)
        _ = try fixture.store.save(fixture.store.open(.change), change: .stage(.retry))
        await flows.invalidateChangedResults()
        #expect(flows.resultCheck == nil && flows.error != nil)
        await flows.checkResults(visit: flows.visit)
        #expect(flows.resultCheck == nil)
    }

    @Test func manualCopyAndImportNeverSubmitAndStaleActionsCannotCrossTasks() async throws {
        let fixture = try WorkflowFixture()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("untouched", forType: .string)
        let flows = WorkflowController(store: fixture.store, pasteboard: board)
        let issue = WorkspaceTask(cloudID: UUID(), issueID: 342)
        await flows.load(issue)
        let choice = try #require(flows.library.definitions.first { $0.id == "structured" })
        await flows.perform(.start(choice), visit: flows.visit)
        let id = try #require(flows.run?.id)
        let prompt = "Developer context\n`{{literal}}`"
        let visit = flows.visit
        flows.edit(.prompt, text: prompt, visit: visit)
        #expect(board.string(forType: .string) == "untouched")
        let jira = JiraIssue(
            id: issue, number: 342, key: "WEB-17", summary: "Private summary", status: "Open", project: nil)
        let link = try #require(IssueLink(jira: jira, site: "fixture.atlassian.net"))
        await flows.copyPrompt(visit: visit) { link }
        #expect(board.string(forType: .string) == prompt + "\n\nIssue: https://fixture.atlassian.net/browse/WEB-17")
        #expect(flows.run?.current.state == .editing)
        let file = fixture.root.appendingPathComponent("report.md")
        try Data("Imported <script>literal</script>".utf8).write(to: file)
        flows.edit(.output("investigation"), text: "Typed first", visit: visit)
        await flows.importOutput("investigation", url: file, visit: visit)
        try FileManager.default.removeItem(at: file)
        await flows.load(.explore)
        #expect(flows.run == nil)
        await flows.perform(.start(choice), visit: flows.visit)
        #expect(!flows.edit(.prompt, text: "Late editor", visit: visit))
        await flows.perform(.stage(.submit), visit: visit)
        await flows.importOutput("investigation", url: file, visit: visit)
        #expect(flows.run?.id != id)
        #expect(flows.run?.current.drafts.isEmpty == true)
        #expect(flows.error == nil)
        let reopened = WorkflowController(store: fixture.store, pasteboard: board)
        await reopened.refreshTasks()
        #expect(reopened.savedTasks.contains(issue))
        await reopened.load(issue)
        #expect(reopened.run?.id == id)
        #expect(reopened.run?.current.prompt == prompt)
        #expect(reopened.run?.current.result("investigation") == "Typed first\n\nImported <script>literal</script>")
        let record = fixture.saved(issue).appendingPathComponent("runs-v1.json")
        #expect(try !String(contentsOf: record, encoding: .utf8).contains("WEB-17"))
        await reopened.copyPrompt(visit: reopened.visit)
        #expect(board.string(forType: .string) == prompt)
        await reopened.perform(.stage(.submit), visit: reopened.visit)
        #expect(reopened.run?.current.state == .review)
        await reopened.perform(.stage(.advance), visit: reopened.visit)
        #expect(reopened.run?.stage.id == "plan")
    }

    @Test func gitHubLinkIsTemporaryAndRecheckedBeforeWritingToThePasteboard() async throws {
        let fixture = try WorkflowFixture()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let flows = WorkflowController(store: fixture.store, pasteboard: board)
        let repo = try #require(GitHubRepository(remote: "https://github.com/team/example"))
        let other = try #require(GitHubRepository(remote: "https://github.com/team/other"))
        let issue = GitHubIssue(repository: repo, number: 8, title: "Title", body: "Private GitHub text")
        let checkout = try GitFixture()
        let local = try LocalRepository(path: checkout.repository.path)
        let task = issue.id.scoped(to: WorkspaceTask(repository: local))
        await flows.load(task)
        let definition = try #require(flows.library.definitions.first)
        await flows.perform(.start(definition), visit: flows.visit)
        let draft = try #require(flows.run?.current.prompt)
        let link = try #require(IssueLink(github: issue))
        let wrong = GitHubIssue(repository: other, number: 8, title: "Other", body: "")
        board.setString("untouched", forType: .string)
        await flows.copyPrompt(visit: flows.visit) { IssueLink(github: wrong) }
        #expect(flows.error != nil && board.string(forType: .string) == "untouched")
        var visible: IssueLink? = link
        await flows.copyPrompt(visit: flows.visit) {
            defer { visible = nil }
            return visible
        }
        #expect(flows.error != nil && board.string(forType: .string) == "untouched")
        await flows.copyPrompt(visit: flows.visit) { link }
        #expect(board.string(forType: .string) == draft + "\n\nIssue: https://github.com/team/example/issues/8")
        await flows.load(WorkspaceTask(github: other, number: 8))
        #expect(flows.run == nil)
        await flows.load(task)
        #expect(flows.run?.current.prompt == draft)
        let record = fixture.saved(task).appendingPathComponent("runs-v1.json")
        #expect(try !String(contentsOf: record, encoding: .utf8).contains("github.com/team/example"))
    }

    @Test func reloadPinsEditedTemplateAndFailedSavesKeepUnsavedText() async throws {
        let fixture = try WorkflowFixture()
        let controller = WorkflowController(store: fixture.store)
        await controller.load(.explore)
        let first = try #require(controller.library.definitions.first { $0.id == "investigation" })
        await controller.perform(.start(first), visit: controller.visit)
        let original = controller.run?.current.prompt
        try Data("Changed".utf8).write(to: fixture.library.appendingPathComponent("investigate.md"))
        await controller.load(.explore)
        #expect(controller.definitionChanged)
        #expect(controller.run?.current.prompt == original)
        let competing = try fixture.store.open(.explore)
        _ = try fixture.store.save(competing, change: .stage(.retry))
        controller.edit(.prompt, text: "Keep my work", visit: controller.visit)
        await controller.load(.change)
        #expect(controller.dirty && controller.saveProblem != nil)
        #expect(controller.document?.run?.current.prompt == "Keep my work")
        #expect(controller.run == nil)
        #expect(try fixture.store.open(.explore).run?.current.prompt == original)
        await controller.load(.explore, discard: true)
        #expect(!controller.dirty)
        #expect(controller.run?.history.count == 1)
        let updated = try #require(controller.library.definitions.first { $0.id == "investigation" })
        await controller.perform(.start(updated), visit: controller.visit)
        #expect(controller.run?.current.prompt.hasPrefix("Changed") == true)
    }

    @Test func missingResultCannotSilentlyTurnAReopenIntoAnEmptyAttempt() async throws {
        let fixture = try WorkflowFixture()
        let flows = WorkflowController(store: fixture.store)
        await flows.load(.explore)
        await flows.perform(.start(try fixture.definition()), visit: flows.visit)
        flows.edit(.output("investigation"), text: "Evidence", visit: flows.visit)
        await flows.perform(.stage(.submit), visit: flows.visit)
        await flows.perform(.stage(.advance), visit: flows.visit)
        flows.edit(.output("plan"), text: "Plan in progress", visit: flows.visit)
        let plan = try #require(flows.run?.current.id)
        let investigation = try #require(flows.run?.accepted.first)
        let result = try #require(investigation.artifacts["investigation"])
        let file = result.filename(attempt: investigation.id, name: "investigation")
        try FileManager.default.removeItem(at: fixture.saved(.explore).appendingPathComponent(file))

        await flows.perform(.stage(.reopen(investigation.id)), visit: flows.visit)
        #expect(flows.error != nil)
        #expect(flows.run?.unavailable?.id == investigation.id)
        #expect(flows.run?.current.id == plan)
        #expect(try fixture.store.open(.explore).run?.current.result("plan") == "Plan in progress")

        await flows.perform(.stage(.reopen(investigation.id)), visit: flows.visit)
        #expect(flows.run?.stage.id == "investigate")
        #expect(flows.run?.current.drafts.isEmpty == true)
        #expect(flows.run?.history.last?.result("plan") == "Plan in progress")
    }
}

struct WorkflowFileTests {
    @Test func reloadAndInstallPreserveEditsAndIsolateBrokenOrDuplicateDefinitions() throws {
        let fixture = try WorkflowFixture()
        let installed = try fixture.store.library()
        #expect(installed.problems.isEmpty)
        #expect(installed.definitions.count == 4)
        let prompt = fixture.library.appendingPathComponent("plan.md")
        let source = fixture.library.appendingPathComponent("structured.yaml")
        let copy = fixture.library.appendingPathComponent("custom.yml")
        try Data("My changed instructions: **literal**".utf8).write(to: prompt)
        try FileManager.default.copyItem(at: source, to: copy)
        let duplicates = try fixture.store.library()
        #expect(duplicates.problems.contains { $0.contains("Duplicate workflow ID structured") })
        #expect(duplicates.definitions.count == 3)
        try Data("id: [bad".utf8).write(to: copy)
        let updated = try fixture.store.library(installMissing: true)
        #expect(updated.problems.contains { $0.contains("custom.yml") })
        #expect(try fixture.definition().stages[1].template == "My changed instructions: **literal**")
        try FileManager.default.removeItem(at: prompt)
        let missing = try fixture.store.library()
        #expect(missing.problems.contains { $0.contains("Missing plan.md") })
        #expect(!missing.definitions.contains { $0.id == "structured" })
        #expect(missing.definitions.contains { $0.id == "investigation" })
    }

    @Test func refusesLinksSpecialFilesInvalidEncodingAndOversizeWithoutReadingOutsideTheLibrary() throws {
        let fixture = try WorkflowFixture()
        let outside = fixture.root.appendingPathComponent("outside.md")
        try Data("Original".utf8).write(to: outside)
        let files = FileManager.default
        _ = try fixture.store.library()
        let prompt = fixture.library.appendingPathComponent("plan.md")
        try files.removeItem(at: prompt)
        try files.createSymbolicLink(at: prompt, withDestinationURL: outside)
        let loaded = try fixture.store.library(installMissing: true)
        #expect(!loaded.definitions.contains { $0.id == "structured" })
        #expect(try files.destinationOfSymbolicLink(atPath: prompt.path) == outside.path)
        #expect(throws: WorkflowError.self) { try WorkflowDirectory.importMarkdown(prompt) }
        try files.removeItem(at: prompt)
        try files.linkItem(at: outside, to: prompt)
        #expect(throws: WorkflowError.self) { try WorkflowDirectory.importMarkdown(prompt) }
        try files.removeItem(at: prompt)
        try #require(mkfifo(prompt.path, 0o600) == 0)
        #expect(throws: WorkflowError.self) { try WorkflowDirectory.importMarkdown(prompt) }
        try files.removeItem(at: prompt)
        for data in [Data([255]), Data(repeating: 65, count: 65537), Data([27, 93, 10])] {
            try data.write(to: prompt)
            #expect(throws: WorkflowError.self) { try WorkflowDirectory.importMarkdown(prompt) }
        }
        try files.moveItem(at: fixture.library, to: fixture.root.appendingPathComponent("old"))
        try files.createSymbolicLink(at: fixture.library, withDestinationURL: fixture.root)
        #expect(throws: WorkflowError.self) { try fixture.store.library(installMissing: true) }
        #expect(try String(contentsOf: outside, encoding: .utf8) == "Original")
        #expect(!files.fileExists(atPath: fixture.root.appendingPathComponent("structured.yaml").path))
    }
}
