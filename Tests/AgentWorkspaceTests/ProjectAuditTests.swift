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
