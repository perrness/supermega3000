import Foundation
import Testing

@testable import AgentWorkspace

private struct AuditFixture {
    let gitFixture: GitFixture
    let git: ReviewGit
    let checkout: ReviewCheckout
    let original: Data

    static func payload(_ name: String) throws -> Data {
        let root = try #require(Bundle.module.resourceURL)
        return try Data(contentsOf: root.appendingPathComponent("ProjectAudit/reports/\(name).json"))
    }

    init(_ name: String = "complete") throws {
        let fixture = try GitFixture()
        let resources = try #require(Bundle.module.resourceURL)
        let sources = resources.appendingPathComponent("ProjectAudit/checkouts/\(name)")
        for file in try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil) {
            try FileManager.default.copyItem(at: file, to: fixture.repository.appendingPathComponent(file.lastPathComponent))
        }
        try fixture.git("add", "--all")
        try fixture.git("commit", "-qm", "producer fixtures")
        gitFixture = fixture
        git = ReviewGit(store: WorkspaceStore(location: fixture.support))
        checkout = try git.checkout(at: fixture.repository)
        original = try Self.payload(name)
    }

    func request(id: String? = nil) throws -> ProjectAuditRequest {
        let report = try ProjectAudit.decode(original)
        let snapshot = try ProjectAuditCheckout.read(checkout, scope: report.scope, git: git, includeWorkingPaths: true)
        return ProjectAuditRequest(id: id ?? report.requestId, scope: report.scope, checkout: snapshot)
    }

    func response(_ request: ProjectAuditRequest, change: (inout [String: Any]) -> Void = { _ in }) throws -> Data {
        try Self.edited(original) { json in
            json["requestId"] = request.id
            if !(json["revision"] is NSNull) { json["revision"] = request.checkout.revision }
            change(&json)
        }
    }

    static func edited(_ original: Data, _ change: (inout [String: Any]) -> Void) throws -> Data {
        var object = try #require(try JSONSerialization.jsonObject(with: original) as? [String: Any])
        change(&object)
        return try JSONSerialization.data(withJSONObject: object)
    }

    func clone(_ name: String) throws -> ReviewCheckout {
        let destination = gitFixture.root.appendingPathComponent(name)
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        command.environment = gitFixture.environment.merging(["GIT_ALLOW_PROTOCOL": "file"]) { _, new in new }
        command.arguments = ["clone", "--quiet", "--no-local", gitFixture.repository.path, destination.path]
        #expect(try CommandOutput(command, timeout: 8).status == 0)
        return try git.checkout(at: destination)
    }
}

struct ProjectAuditTests {
    @Test(arguments: ["complete", "partial", "empty"])
    func producerReport(_ name: String) throws {
        let fixture = try AuditFixture(name)
        let original = try ProjectAudit.decode(fixture.original)
        let request = try fixture.request()
        #expect(request.instruction.contains(request.id))
        #expect(request.instruction.contains(request.scope))
        #expect(request.instruction.contains(fixture.checkout.path))
        #expect(request.instruction.contains(try #require(request.checkout.revision)))
        #expect(request.instruction.contains("read-only"))
        let result = try request.validate(fixture.response(request), git: fixture.git)
        #expect(result.report.findings.isEmpty == (name != "complete"))
        #expect(original.incomplete == (name == "partial"))
        #expect(result.freshness == (name == "partial" ? .unverified : .verified))
        #expect(try fixture.git.read(fixture.checkout).files.isEmpty)
        for citation in original.evidence {
            let source = try result.source(citation, in: fixture.checkout)
            #expect(source.firstLine <= citation.line)
            #expect(source.firstLine + source.lines.count > citation.line)
        }
    }

    @Test func rejectsInvalidFormatAndLimits() throws {
        let sample = try AuditFixture.payload("complete")
        let whitespace = Data(repeating: 32, count: ProjectAudit.limit - sample.count)
        #expect(try ProjectAudit.decode(sample + whitespace).version == 1)
        for invalid in [Data("{}".utf8), Data("[]".utf8), Data([0xff]), sample + whitespace + Data([32])] {
            #expect(throws: WorkspaceError.self) { try ProjectAudit.decode(invalid) }
        }
        let invalidFields: [[String: Any?]] = [
            ["version": 2], ["version": true], ["version": "1"], ["version": 1.25], ["requestId": ""],
            ["revision": nil], ["revision": "HEAD"], ["revision": String(repeating: "A", count: 40)],
            ["scope": "../nested"], ["scope": "/absolute"], ["scope": "C:/nested"], ["scope": "a//b"],
            ["scope": "a/./b"], ["scope": "a/\\b"], ["scope": "/\u{301}outside"],
            ["scope": "\\\u{301}outside"], ["scope": ".git/refs"], ["truncated": 1],
        ]
        for fields in invalidFields {
            let bad = try AuditFixture.edited(sample) { object in
                for (key, value) in fields { object[key] = value }
            }
            #expect(throws: WorkspaceError.self) { try ProjectAudit.decode(bad) }
        }
        let parsed = try #require(try JSONSerialization.jsonObject(with: sample) as? [String: Any])
        let areas = try #require(parsed["areas"] as? [[String: Any]])
        let finding = try #require((parsed["findings"] as? [[String: Any]])?.first)
        for evidence: [[String: Any]] in [[], [["path": "a", "line": 0]], [["path": "a", "line": true]],
            [["path": "a", "line": 1.5]], [["path": "a", "line": 1, "extra": 2]], [["path": "../a", "line": 1]]]
        {
            let invalid = try AuditFixture.edited(sample) { $0["findings"] = [finding.merging(["evidence": evidence]) { _, n in n }] }
            #expect(throws: WorkspaceError.self) { try ProjectAudit.decode(invalid) }
        }
        let before = finding.merging(["id": "runtime-verification.a"]) { _, n in n }
        let invalidReport: [[String: Any]] = [
            ["areas": Array(areas.reversed())], ["areas": Array(areas.dropLast())],
            ["findings": [finding, finding]], ["findings": [finding, before]],
            ["findings": [finding.merging(["id": "tests.bad_id"]) { _, n in n }]],
            ["findings": (0...20).map { number in finding.merging(["id": "runtime-verification.\(number)"]) { _, n in n } }],
            ["gaps": [["reason": "missing area key"]]],
        ]
        for fields in invalidReport {
            let bad = try AuditFixture.edited(sample) { $0.merge(fields) { _, changed in changed } }
            #expect(throws: WorkspaceError.self) { try ProjectAudit.decode(bad) }
        }
    }

    @Test func checksRequestIdentityAndCitationContainment() throws {
        let fixture = try AuditFixture()
        let request = try fixture.request()
        for mismatch: [String: Any] in [["requestId": UUID().uuidString], ["scope": "src"], ["revision": String(repeating: "1", count: 40)]] {
            let report = try fixture.response(request) { $0.merge(mismatch) { _, changed in changed } }
            #expect(throws: WorkspaceError.self) { try request.validate(report, git: fixture.git) }
        }
        let outside = fixture.gitFixture.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try Data("outside\n".utf8).write(to: outside.appendingPathComponent("text"))
        let link = fixture.gitFixture.repository.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        #expect(throws: WorkspaceError.self) {
            try ProjectAuditCheckout.checkedScope("escape", in: fixture.checkout.path)
        }
        for evidence: [String: Any] in [["path": "escape/text", "line": 1], ["path": "README.md", "line": 9999],
            ["path": "nonexistent", "line": 1], ["path": outside.path + "/text", "line": 1]]
        {
            let report = try fixture.response(request) { object in
                var areas = object["areas"] as? [[String: Any]] ?? []
                areas[0]["evidence"] = [evidence]
                object["areas"] = areas
            }
            #expect(throws: WorkspaceError.self) { try request.validate(report, git: fixture.git) }
        }
    }
}

@MainActor
private extension ProjectHealthController {
    func prepareActive(_ scope: String, current: () -> Bool) async -> ProjectAuditRequest? {
        guard let draft = await prepare(scope, current: current), activate(draft) else { return nil }
        return draft
    }
}

@MainActor
struct ProjectHealthTests {
    @Test func dirtySnapshotAndChangedBranchAgeFindings() async throws {
        let fixture = try AuditFixture()
        let controller = ProjectHealthController(git: fixture.git)
        controller.select(fixture.checkout)
        let repo = fixture.gitFixture
        func write(_ name: String, _ value: String) throws {
            try Data(value.utf8).write(to: repo.repository.appendingPathComponent(name))
        }
        try write("tracked", "index change\n")
        try repo.git("add", "tracked")
        try write("tracked", "working change\n")
        try write("new", "untracked\n")
        let groups = Set(try fixture.git.read(fixture.checkout).files.map(\.group))
        #expect(groups == [.staged, .unstaged, .untracked])
        let prepared = await controller.prepareActive("", current: { true })
        let request = try #require(prepared)
        let bytes = try fixture.response(request)
        #expect(await controller.importReport(bytes, current: { true }))
        #expect(controller.result?.freshness == .verified)
        let citation = try #require(controller.result?.report.findings.first?.evidence.first)
        await controller.open(citation, current: { true })
        #expect(controller.source?.citation == citation)

        try write("new", "revised untracked\n")
        await controller.refresh(current: { true })
        #expect(controller.result?.freshness == .stale && controller.source == nil)
        #expect(await controller.importReport(bytes, current: { true }))
        #expect(controller.result?.freshness == .stale)

        let next = await controller.prepareActive(".", current: { true })
        let branchRequest = try #require(next)
        #expect(await controller.importReport(try fixture.response(branchRequest), current: { true }))
        try repo.git("switch", "-qc", "other")
        await controller.refresh(current: { true })
        #expect(controller.result?.freshness == .stale)
    }

    @Test func tracksScopeAndUnverifiableCheckoutAcrossSessions() async throws {
        let fixture = try AuditFixture("partial")
        let controller = ProjectHealthController(git: fixture.git)
        controller.select(fixture.checkout)
        let prepared = await controller.prepareActive("services/billing", current: { true })
        let request = try #require(prepared)
        let bytes = try fixture.response(request)
        let anotherTask = ReviewCheckout(task: .explore, repository: fixture.checkout.repository, managed: nil)
        controller.select(anotherTask)
        #expect(controller.request?.id == request.id)
        #expect(await controller.importReport(bytes, current: { true }))
        #expect(controller.result?.freshness == .unverified)

        let scope = fixture.gitFixture.repository.appendingPathComponent("services/billing")
        let moved = fixture.gitFixture.root.appendingPathComponent("billing")
        try FileManager.default.moveItem(at: scope, to: moved)
        try FileManager.default.copyItem(at: moved, to: scope)
        await controller.refresh(current: { true })
        #expect(controller.result?.freshness == .stale)

        let complete = try AuditFixture()
        let active = ProjectHealthController(git: complete.git)
        active.select(complete.checkout)
        let clean = await active.prepareActive(".", current: { true })
        #expect(await active.importReport(try complete.response(try #require(clean)), current: { true }))
        let lock = complete.gitFixture.repository.appendingPathComponent(".git/index.lock")
        try Data().write(to: lock)
        await active.refresh(current: { true })
        #expect(active.result?.freshness == .unverified)
    }

    @Test func monitoredAuditBecomesStaleAfterLocalEdit() async throws {
        let fixture = try AuditFixture()
        let controller = ProjectHealthController(git: fixture.git)
        controller.select(fixture.checkout)
        let prepared = await controller.prepareActive(".", current: { true })
        let request = try #require(prepared)
        #expect(await controller.importReport(try fixture.response(request), current: { true }))
        #expect(controller.result?.freshness == .verified)
        let polling = Task { await controller.monitor(interval: .milliseconds(15), current: { true }) }
        defer { polling.cancel() }
        try Data("edited in CLI\n".utf8).write(to: fixture.gitFixture.repository.appendingPathComponent("tracked"))
        for _ in 0..<100 {
            if controller.result?.freshness == .stale { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller.result?.freshness == .stale)
        #expect(!controller.busy)
    }

    @Test func ignoredEvidenceAndSymlinkAliasesAreUnverified() async throws {
        let fixture = try AuditFixture()
        let repo = fixture.gitFixture.repository
        let ignored = repo.appendingPathComponent("ignored")
        try FileManager.default.createDirectory(at: ignored, withIntermediateDirectories: false)
        let file = ignored.appendingPathComponent("notes")
        try Data("initial\n".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(atPath: repo.appendingPathComponent("alias").path,
            withDestinationPath: "ignored/notes")
        let request = try fixture.request()
        try Data("changed after preparation\n".utf8).write(to: file)
        for name in ["ignored/notes", "alias"] {
            let bytes = try fixture.response(request) { object in
                var areas = object["areas"] as? [[String: Any]] ?? []
                areas[0]["evidence"] = [["path": name, "line": 1]]
                object["areas"] = areas
            }
            #expect(try request.validate(bytes, git: fixture.git).freshness == .unverified)
        }
    }

    @Test func stagedPromptPreservesActiveReportUntilSuccessfulHandoff() async throws {
        let fixture = try AuditFixture()
        let controller = ProjectHealthController(git: fixture.git)
        controller.select(fixture.checkout)
        let initial = await controller.prepareActive(".", current: { true })
        let request = try #require(initial)
        let originalReport = try fixture.response(request)
        #expect(await controller.importReport(originalReport, current: { true }))
        let draft = await controller.prepare(".github", current: { true })
        let proposed = try #require(draft)
        #expect(proposed.id != request.id && proposed.scope != request.scope)
        #expect(controller.request?.id == request.id && controller.result != nil)
        var isOpen = true
        let checking = Task { await controller.checkPrompt(proposed, finding: false, current: { isOpen }) }
        for _ in 0..<1_000 {
            if controller.busy { break }
            await Task.yield()
        }
        #expect(controller.busy)
        isOpen = false
        #expect(await checking.value == false)
        #expect(controller.request?.id == request.id && controller.result != nil)
        #expect(await controller.importReport(originalReport, current: { true }))
        let unavailable = ReviewChat(sessionID: UUID(), isAvailable: { true }, paste: { _, _ in false })
        let handoff = GuardedPromptHandoff(chat: unavailable, isCurrent: { true })
        let inserted = await handoff.insert(proposed.instruction) {
            await controller.checkPrompt(proposed, finding: false, current: { true })
        }
        if inserted { controller.activate(proposed) }
        #expect(!inserted && controller.request?.id == request.id && controller.result != nil)

        #expect(await controller.checkPrompt(proposed, finding: false, current: { true }))
        #expect(controller.activate(proposed))
        #expect(controller.request?.id == proposed.id && controller.result == nil)
    }

    @Test func rejectsOldAndLateResponsesAcrossClones() async throws {
        let fixture = try AuditFixture()
        let first = try fixture.clone("clone one")
        let second = try fixture.clone("clone two")
        #expect(try fixture.git.inspect(first).head == fixture.git.inspect(second).head)
        let controller = ProjectHealthController(git: fixture.git)
        controller.select(first)
        let starting = await controller.prepareActive(".", current: { true })
        let request = try #require(starting)
        let bytes = try fixture.response(request)
        let importing = Task { await controller.importReport(bytes, current: { true }) }
        for _ in 0..<1_000 {
            if controller.busy { break }
            await Task.yield()
        }
        #expect(controller.busy)
        controller.select(second)
        #expect(await importing.value == false)
        #expect(controller.result == nil)
        let replacement = await controller.prepareActive(".", current: { true })
        #expect(replacement?.id != request.id)
        #expect(await !controller.importReport(bytes, current: { true }))
        #expect(controller.result == nil)
    }

    @Test func decisionsPersistPrivatelyAndChangedFindingsResurface() async throws {
        let fixture = try AuditFixture()
        let controller = ProjectHealthController(git: fixture.git)
        controller.select(fixture.checkout)
        let initial = await controller.prepareActive(".", current: { true })
        let request = try #require(initial)
        let bytes = try fixture.response(request)
        #expect(await controller.importReport(bytes, current: { true }))
        let imported = try #require(controller.result)
        let finding = try #require(imported.report.findings.first)
        await controller.decide("Already tracked", finding: finding, current: { true })
        #expect(controller.dismissed[finding.id] == "Already tracked")

        let reopened = ProjectHealthController(git: fixture.git)
        reopened.select(fixture.checkout)
        let reopenedRequest = await reopened.prepareActive(".", current: { true })
        let new = try #require(reopenedRequest)
        #expect(await reopened.importReport(try fixture.response(new), current: { true }))
        #expect(reopened.dismissed[finding.id] == "Already tracked")
        await reopened.decide(nil, finding: finding, current: { true })
        #expect(reopened.dismissed.isEmpty)
        await reopened.decide("Handled separately", finding: finding, current: { true })

        let edited = try fixture.response(new) { object in
            var findings = object["findings"] as? [[String: Any]] ?? []
            findings[0]["impact"] = "A materially different observation."
            object["findings"] = findings
        }
        #expect(await reopened.importReport(edited, current: { true }))
        #expect(reopened.dismissed.isEmpty)
        #expect(await reopened.importReport(try fixture.response(new), current: { true }))
        #expect(reopened.dismissed[finding.id] == "Handled separately")

        let clone = try fixture.clone("independent clone")
        let other = ProjectHealthController(git: fixture.git)
        other.select(clone)
        let cloneRequest = await other.prepareActive(".", current: { true })
        #expect(await other.importReport(try fixture.response(try #require(cloneRequest)), current: { true }))
        #expect(other.dismissed.isEmpty)
        let support = fixture.gitFixture.support.appendingPathComponent("ProjectHealth-v1")
        let permissions = try FileManager.default.attributesOfItem(atPath: support.path)[.posixPermissions] as? NSNumber
        #expect(permissions?.intValue == 0o700)

        let cited = try #require(finding.evidence.first)
        let url = fixture.gitFixture.repository.appendingPathComponent(cited.path)
        var content = try Data(contentsOf: url)
        content += Data("\n# changed source\n".utf8)
        try content.write(to: url)
        let updated = await reopened.prepareActive(".", current: { true })
        #expect(await reopened.importReport(try fixture.response(try #require(updated)), current: { true }))
        #expect(reopened.dismissed.isEmpty)
        #expect(try fixture.gitFixture.git("status", "--porcelain").contains(cited.path))
    }
}

@MainActor
struct ProjectImprovementTests {
    private let smokeID = "runtime-verification.cli-smoke-test"
    private let workflow = ".github/workflows/checks.yml"

    @Test func planAndLocalProfileKeepProjectReadOnly() async throws {
        let fixture = try AuditFixture()
        let controller = ProjectHealthController(git: fixture.git)
        controller.select(fixture.checkout)
        let request = try #require(await controller.prepareActive(".", current: { true }))
        #expect(await controller.importReport(try fixture.response(request), current: { true }))
        let finding = try #require(controller.result?.report.findings.first)
        #expect(controller.improvements.items.isEmpty)
        controller.improvements.include(finding, from: request)
        let item = try #require(controller.improvements.items.first)
        let chat = ReviewChat(sessionID: UUID(), isAvailable: { true }) { text, current in
            #expect(current())
            #expect(text.contains("Stop after delivering"))
            #expect(text.hasPrefix("Use the orchestrate skill."))
            #expect(text.contains("Keep this request read-only") && text.contains("workspace choice is Current"))
            #expect(text.contains(finding.id) && text.contains(finding.acceptanceCheck))
            #expect(text.contains(fixture.checkout.task.id))
            return true
        }
        let handoff = GuardedPromptHandoff(chat: chat, isCurrent: { true })
        #expect(await handoff.insert(item.prompt(for: .plan, using: nil, additionalContext: "")) {
            await controller.checkImprovement(item, endpoint: .plan, current: { true })
        })
        #expect(!item.canImplement)
        let profiles = LibraryProfileStore(support: fixture.gitFixture.support)
        let local = LibraryCheckout(fixture.checkout)
        _ = try profiles.update(local) { $0.client = .codex }
        #expect(try profiles.profile(for: local)?.client == .codex)
        #expect(try fixture.gitFixture.git("status", "--porcelain", "--untracked-files=all").isEmpty)
    }

    @Test func selectedSmokeCheckInExistingWorktree() async throws {
        let fixture = try AuditFixture()
        let repo = fixture.gitFixture
        let tree = try await repo.create(.change)
        let context = ReviewContext(task: tree.task, repository: tree.repository, managed: tree)
        let checkout = try #require(context.checkout)
        let inventory = try repo.git("worktree", "list", "--porcelain")
        let primaryStatus = try repo.git("status", "--porcelain")
        let local = tree.url.appendingPathComponent("local-notes")
        try Data("keep my notes\n".utf8).write(to: local)
        let controller = ProjectHealthController(git: fixture.git)
        controller.select(checkout)
        let request = try #require(await controller.prepareActive(".", current: { true }))
        let bytes = try fixture.response(request) { json in
            guard let findings = json["findings"] as? [[String: Any]], let smoke = findings.first else { return }
            json["findings"] = findings + [
                smoke.merging(["id": "runtime-verification.unselected"]) { _, new in new },
                smoke.merging(["id": "runtime-verification.z-dismissed"]) { _, new in new },
            ]
        }
        #expect(await controller.importReport(bytes, current: { true }))
        let findings = try #require(controller.result?.report.findings)
        let smoke = try #require(findings.first { $0.id == smokeID })
        let unselected = try #require(findings.first { $0.id.hasSuffix(".unselected") })
        let dismissed = try #require(findings.first { $0.id.hasSuffix(".z-dismissed") })
        controller.improvements.include(smoke, from: request)
        controller.improvements.include(unselected, from: request)
        controller.improvements.move(unselected.id, by: -1)
        #expect(controller.improvements.items.map(\.id) == [unselected.id, smokeID])
        controller.improvements.exclude(unselected.id)
        await controller.decide("Tracked separately", finding: dismissed, current: { true })
        var item = try #require(controller.improvements.items.first)
        item.dependencies = "Python 3, already provided by the job"
        item.decisions = "None"
        item.proposal = "Add a CI step asserting the CLI output."
        item.paths = workflow
        controller.improvements.update(item)
        item.approved = true
        controller.improvements.update(item)
        let checkedItem = item
        let reservations = ProjectImprovementReservations()
        var insertedPrompt: String?
        let chat = ReviewChat(sessionID: UUID(), isAvailable: { true }) { text, current in
            guard current() else { return false }
            insertedPrompt = text
            return true
        }
        let handoff = GuardedPromptHandoff(chat: chat, isCurrent: { true })
        #expect(await reservations.insert(checkedItem) {
            await handoff.insert(checkedItem.prompt(for: .implement, using: nil, additionalContext: "")) {
                await controller.checkImprovement(checkedItem, endpoint: .implement, current: { true })
            }
        })
        let prompt = try #require(insertedPrompt)
        #expect(prompt.contains(tree.task.id) && prompt.contains(tree.path) && prompt.contains(smokeID))
        #expect(prompt.contains(workflow) && prompt.contains(smoke.acceptanceCheck))
        #expect(!prompt.contains(unselected.id) && !prompt.contains(dismissed.id))
        #expect(await !reservations.insert(checkedItem) { true })

        // Local stand-in for the explicitly submitted agent instruction.
        let file = tree.url.appendingPathComponent(workflow)
        let command = #"test "$(python3 greet.py)" = "Hello, world""#
        let original = try String(contentsOf: file, encoding: .utf8)
        try (original + "      - run: " + command + "\n").write(to: file, atomically: true, encoding: .utf8)
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/bin/sh")
        check.environment = repo.environment
        check.currentDirectoryURL = tree.url
        check.arguments = ["-c", command]
        #expect(try CommandOutput(check, timeout: 5).status == 0)
        let unstaged = try repo.git("diff", "--name-only", at: tree.url)
        let staged = try repo.git("diff", "--cached", "--name-only", at: tree.url)
        let untracked = try repo.git("ls-files", "--others", "--exclude-standard", at: tree.url)
        #expect(unstaged == workflow)
        #expect(staged.isEmpty)
        #expect(untracked == "local-notes")
        #expect(try Data(contentsOf: local) == Data("keep my notes\n".utf8))
        #expect(try repo.git("status", "--porcelain") == primaryStatus)
        #expect(try repo.git("worktree", "list", "--porcelain") == inventory)

        let review = ReviewController(git: fixture.git)
        await review.open(context)
        #expect(review.primaryCheckout == checkout)
        #expect(Set(review.snapshot?.files.map(\.name) ?? []) == Set([workflow, "local-notes"]))
        #expect(await !controller.checkImprovement(checkedItem, endpoint: .implement, current: { true }))
        #expect(controller.result?.freshness == .stale)
        let reservation = try #require(reservations.reservation(for: checkout))
        reservations.release(reservation, in: checkout)
        #expect(reservations.reservation(for: checkout) == nil)

        let followUp = try #require(await controller.prepare(".", current: { true }))
        #expect(controller.activate(followUp, focusedOn: smokeID))
        #expect(await !controller.importReport(try fixture.response(followUp) { json in
            guard var findings = json["findings"] as? [[String: Any]] else { return }
            findings[0]["id"] = unselected.id
            json["findings"] = findings
        }, focused: true, current: { true }))
        #expect(await controller.importReport(try fixture.response(followUp) { json in
            json["findings"] = []
            guard var areas = json["areas"] as? [[String: Any]],
                let index = areas.firstIndex(where: { $0["area"] as? String == "runtime-verification" }) else { return }
            areas[index]["status"] = "established"
            areas[index]["summary"] = "The job now asserts the documented CLI output."
            areas[index]["evidence"] = [["path": workflow, "line": 10]]
            json["areas"] = areas
        }, focused: true, current: { true }))
        #expect(controller.followUpResult?.freshness == .verified)
        #expect(controller.followUpResult?.report.findings.isEmpty == true)
        #expect(controller.result?.report.findings.map(\.id) == findings.map(\.id))
        #expect(controller.improvements.items.map(\.id) == [smokeID])
        await controller.refresh(current: { true })
        #expect(controller.dismissed[dismissed.id] == "Tracked separately")
    }

    @Test func verifiesWritePathsAndCancelsReservationBeforePaste() async throws {
        let fixture = try AuditFixture()
        let controller = ProjectHealthController(git: fixture.git)
        controller.select(fixture.checkout)
        let request = try #require(await controller.prepareActive(".", current: { true }))
        #expect(await controller.importReport(try fixture.response(request), current: { true }))
        let finding = try #require(controller.result?.report.findings.first)
        controller.improvements.include(finding, from: request)
        var draft = try #require(controller.improvements.items.first)
        draft.proposal = "Add the smoke check"
        draft.dependencies = "None"
        draft.decisions = "None"
        draft.approved = true
        for unsafe in ["../file", "README.md\nREADME.md", "/tmp/path", ".git/config", "README.md\n"] {
            draft.paths = unsafe
            #expect(!draft.canImplement)
        }
        let outside = fixture.gitFixture.root.appendingPathComponent("out")
        let alias = fixture.gitFixture.repository.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)
        draft.paths = "alias/unsafe"
        #expect(throws: WorkspaceError.self) { try draft.verifyWritePaths(git: fixture.git.git) }
        draft.paths = "alias/\u{0301}unsafe"
        #expect(throws: WorkspaceError.self) { try draft.verifyWritePaths(git: fixture.git.git) }
        draft.paths = "README.md"
        try draft.verifyWritePaths(git: fixture.git.git)
        let item = draft
        let reservations = ProjectImprovementReservations()
        let checkout = fixture.checkout
        var pasted = false
        let chat = ReviewChat(sessionID: UUID(), isAvailable: { true }) { _, _ in
            pasted = true
            return true
        }
        let pending = Task {
            await reservations.insert(item) {
                let handoff = GuardedPromptHandoff(chat: chat, isCurrent: { !Task.isCancelled })
                return await handoff.insert(item.instruction(for: .implement)) {
                    try? await Task.sleep(for: .seconds(5))
                    return true
                }
            }
        }
        while reservations.reservation(for: checkout) == nil { await Task.yield() }
        if let reservation = reservations.reservation(for: checkout) {
            reservations.release(reservation, in: checkout)
        }
        #expect(await !reservations.insert(item) { true })
        pending.cancel()
        #expect(await !pending.value && !pasted)
        #expect(reservations.reservation(for: checkout) == nil)
        let failed = GuardedPromptHandoff(chat: ReviewChat(sessionID: UUID(), isAvailable: { true }) { _, _ in false },
            isCurrent: { true })
        #expect(await !reservations.insert(item) { await failed.insert(item.instruction(for: .implement)) { true } })
        #expect(reservations.reservation(for: checkout) == nil)
    }

    @Test func rejectIgnoredAndNestedWriteTargets() throws {
        let fixture = try AuditFixture()
        let base = fixture.gitFixture.repository
        let ignored = base.appendingPathComponent("ignored")
        let nested = ignored.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try fixture.gitFixture.git("init", "-q", at: nested)
        try Data("keep private".utf8).write(to: ignored.appendingPathComponent("settings"))
        let request = try fixture.request()
        let finding = try #require(ProjectAudit.decode(fixture.original).findings.first)
        var draft = ProjectImprovement(finding: finding, request: request, dependencies: "None", decisions: "None",
            proposal: "Write a test", approved: true)
        for path in ["ignored/settings", "ignored/new", "ignored/nested/new"] {
            draft.paths = path
            #expect(throws: WorkspaceError.self) { try draft.verifyWritePaths(git: fixture.git.git) }
        }
        let visible = base.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: visible, withIntermediateDirectories: false)
        try fixture.gitFixture.git("init", "-q", at: visible)
        draft.paths = "nested/new"
        #expect(throws: WorkspaceError.self) { try draft.verifyWritePaths(git: fixture.git.git) }
        draft.paths = ":new-test.py"
        try draft.verifyWritePaths(git: fixture.git.git)
        draft.paths = "README.md"
        try draft.verifyWritePaths(git: fixture.git.git)
    }

    enum LateSelection: CaseIterable {
        case revoke, exclude, edit
    }

    @Test(arguments: LateSelection.allCases)
    func lateSelectionChangeRejectsPasteAndReleasesReservation(_ change: LateSelection) async throws {
        let fixture = try AuditFixture()
        try writeSkill("orchestrate", to: fixture.gitFixture.repository)
        let controller = ProjectHealthController(git: fixture.git)
        let checkout = fixture.checkout
        controller.select(checkout)
        let request = try #require(await controller.prepareActive(".", current: { true }))
        #expect(await controller.importReport(try fixture.response(request), current: { true }))
        let finding = try #require(controller.result?.report.findings.first)
        controller.improvements.include(finding, from: request)
        var draft = try #require(controller.improvements.items.first)
        draft.dependencies = "None"
        draft.decisions = "None"
        draft.proposal = "Add a smoke check"
        draft.paths = workflow
        controller.improvements.update(draft)
        draft.approved = true
        controller.improvements.update(draft)
        let item = draft
        let libraryCheckout = LibraryCheckout(checkout)
        let reader = LibraryCatalog(home: fixture.gitFixture.root.path, environment: [:])
        let snapshot = reader.scan(checkout: libraryCheckout)
        let entry = try #require(snapshot.entries.first { $0.title == "orchestrate" })
        var reachedForeground = false
        var pasted = false
        let chat = ReviewChat(sessionID: UUID(), provider: .codex, isAvailable: { true }) { _, current in
            try #require(current())
            reachedForeground = true
            await Task.yield()
            var updated = item
            switch change {
            case .revoke:
                updated.approved = false
                controller.improvements.update(updated)
            case .exclude:
                controller.improvements.exclude(item.id)
            case .edit:
                updated.paths = "README.md"
                controller.improvements.update(updated)
            }
            guard current() else { return false }
            pasted = true
            return true
        }
        let current: @MainActor () -> Bool = { controller.isCurrentImprovement(item, endpoint: .implement) }
        let launch = SkillLaunch(checkout: libraryCheckout, issue: nil, taskTitle: "Current task",
            handoff: GuardedPromptHandoff(chat: chat, isCurrent: current), reader: reader)
        let skill = launch.prompt(for: entry, in: snapshot)
        let text = item.prompt(for: .implement, using: skill, additionalContext: "")
        #expect(text.hasPrefix("$orchestrate "))
        let reservations = ProjectImprovementReservations()
        #expect(await !reservations.insert(item) {
            await launch.insert(text, prompt: skill, revalidate: {
                await controller.checkImprovement(item, endpoint: .implement, current: current)
            }, isLatest: current)
        })
        #expect(reachedForeground && !pasted)
        #expect(reservations.reservation(for: checkout) == nil)
    }

    @Test(arguments: [ProjectAudit.Area.packageBoundaries, .instructions, .recurringWorkarounds])
    func specialistPlanAndFallbackPrompts(_ area: ProjectAudit.Area) throws {
        let fixture = try AuditFixture()
        let request = try fixture.request()
        let evidence = try #require(ProjectAudit.decode(fixture.original).findings.first?.evidence)
        let finding = ProjectAudit.Finding(id: "\(area.rawValue).sample", area: area, priority: .medium,
            evidence: evidence, impact: "Evidence backed impact", remedy: "A proposed action",
            effort: .small, acceptanceCheck: "A concrete check")
        let item = ProjectImprovement(finding: finding, request: request)
        let expected = area == .packageBoundaries ? "architecture-review"
            : area == .instructions ? "simplify-instructions" : "orchestrate"
        try writeSkill(expected, to: fixture.gitFixture.repository)
        let checkout = LibraryCheckout(fixture.checkout)
        let reader = LibraryCatalog(home: fixture.gitFixture.root.path, environment: [:])
        let entry = try #require(reader.scan(checkout: checkout).entries.first { $0.title == expected })
        let skill = SkillPrompt(entry: entry, checkout: checkout, issue: nil, provider: .codex, conflicts: [])
        let plan = item.prompt(for: .plan, using: skill, additionalContext: "Consider nested rules")
        #expect(plan.hasPrefix("$" + expected + " "))
        #expect(plan.contains(finding.id) && plan.contains(finding.acceptanceCheck))
        #expect(plan.contains("read-only") && plan.contains("Stop after delivering the plan"))
        let fallback = item.prompt(for: .investigate, using: nil, additionalContext: "")
        #expect(fallback.hasPrefix("Use the \(expected) skill."))
        #expect(fallback.contains("workspace choice is Current") && fallback.contains("Keep this request read-only"))
        #expect(fallback.contains("Stop after reporting evidence"))
        #expect(item.skill(for: .implement) == "orchestrate")
    }
}
