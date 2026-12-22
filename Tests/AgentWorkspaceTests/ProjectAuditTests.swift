import AppKit
import Foundation
import SwiftUI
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
            try FileManager.default.copyItem(
                at: file, to: fixture.repository.appendingPathComponent(file.lastPathComponent))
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
    @Test func savedReportDestinationIsStableAndOutsideCheckout() throws {
        let fixture = try AuditFixture()
        let request = try fixture.request(id: "../../untrusted")
        let url = try #require(request.reportURL)
        let directory = try physicalPath(FileManager.default.temporaryDirectory.path)
        #expect(url.deletingLastPathComponent().path == directory)
        #expect(url.pathExtension == "json")
        #expect(!containsPath(fixture.checkout.path, url.path))
        #expect(!url.lastPathComponent.contains("untrusted"))
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(try fixture.request(id: request.id).reportURL != url)
        #expect(request.instruction.contains(ReviewPrompt.quote(url.path)))
        #expect(request.instruction.contains("mode 0600"))
        #expect(request.instruction.contains("exclusively"))
        #expect(request.instruction.contains("return only the JSON object in the terminal"))
        #expect(request.reportURL == url)

        let alias = fixture.gitFixture.root.appendingPathComponent("temp-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.gitFixture.repository)
        let unsafe = ProjectAuditRequest(scope: request.scope, checkout: request.checkout, temporaryDirectory: alias)
        #expect(unsafe.reportURL == nil)
        #expect(unsafe.instruction.contains("Do not write any files. Return only the JSON object in the terminal."))
    }

    @Test func savedReportReaderBoundsBytesAndRejectsLinks() throws {
        let fixture = try AuditFixture()
        let directory = URL(fileURLWithPath: try physicalPath(fixture.gitFixture.root.path))
        let url = directory.appendingPathComponent("audit.json")
        #expect(throws: (any Error).self) { try ProjectAuditReportFile.read(url) }

        let bytes = fixture.original + Data(repeating: 32, count: ProjectAudit.limit - fixture.original.count)
        try bytes.write(to: url)
        #expect(try ProjectAuditReportFile.read(url) == bytes)
        let symlink = directory.appendingPathComponent("symlink.json")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: url)
        #expect(throws: (any Error).self) { try ProjectAuditReportFile.read(symlink) }
        let hardlink = directory.appendingPathComponent("hardlink.json")
        try FileManager.default.linkItem(at: url, to: hardlink)
        #expect(throws: (any Error).self) { try ProjectAuditReportFile.read(url) }
        try FileManager.default.removeItem(at: hardlink)

        try (bytes + Data([32])).write(to: url)
        #expect(throws: (any Error).self) { try ProjectAuditReportFile.read(url) }
        let other = directory.appendingPathComponent("audit.txt")
        try fixture.original.write(to: other)
        #expect(throws: (any Error).self) { try ProjectAuditReportFile.read(other) }
    }

    @MainActor @Test func savedReportImportsFullAndFocusedRequests() async throws {
        let fixture = try AuditFixture()
        let controller = ProjectHealthController(git: fixture.git)
        controller.select(fixture.checkout)
        let preparedFull = await controller.prepareActive(".", current: { true })
        let full = try #require(preparedFull)
        let fullTarget = ProjectAuditImportTarget(request: full, focused: false)
        let directory = URL(fileURLWithPath: try physicalPath(fixture.gitFixture.root.path))
        let url = directory.appendingPathComponent("report.json")
        let report = try fixture.response(full)
        try report.write(to: url)
        let fullBytes = try ProjectAuditReportFile.read(url)
        #expect(await controller.importReport(fullBytes, current: { fullTarget.matches(controller) }))
        let finding = try #require(controller.result?.report.findings.first)
        let before = controller.comparison?.findings.map(\.status)
        let missing = directory.appendingPathComponent("missing.json")
        #expect(
            throws: WorkspaceError(
                "No saved report yet. Wait for the agent to finish, then try again, or choose a file.")
        ) {
            try ProjectAuditReportFile.read(missing, saved: true)
        }
        #expect(controller.comparison?.findings.map(\.status) == before)

        let preparedFocused = await controller.prepare(".", current: { true })
        let focused = try #require(preparedFocused)
        #expect(controller.activate(focused, focusedOn: finding.id))
        let target = ProjectAuditImportTarget(request: focused, focused: true)
        #expect(!ProjectAuditImportTarget(request: focused, focused: false).matches(controller))
        #expect(await !controller.importReport(fullBytes, focused: true, current: { target.matches(controller) }))
        #expect(controller.followUpResult == nil)
        try fixture.response(focused).write(to: url)
        let focusedBytes = try ProjectAuditReportFile.read(url)
        #expect(await controller.importReport(focusedBytes, focused: true, current: { target.matches(controller) }))
        #expect(controller.followUpResult?.report.requestId == focused.id)
        #expect(controller.result?.report.requestId == full.id)

        let preparedReplacement = await controller.prepareActive(".", current: { true })
        let replacement = try #require(preparedReplacement)
        #expect(!target.matches(controller) && !fullTarget.matches(controller))
        #expect(controller.request?.id == replacement.id)
    }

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
        for evidence: [[String: Any]] in [
            [], [["path": "a", "line": 0]], [["path": "a", "line": true]],
            [["path": "a", "line": 1.5]], [["path": "a", "line": 1, "extra": 2]], [["path": "../a", "line": 1]],
        ] {
            let invalid = try AuditFixture.edited(sample) {
                $0["findings"] = [finding.merging(["evidence": evidence]) { _, n in n }]
            }
            #expect(throws: WorkspaceError.self) { try ProjectAudit.decode(invalid) }
        }
        let before = finding.merging(["id": "runtime-verification.a"]) { _, n in n }
        let invalidReport: [[String: Any]] = [
            ["areas": Array(areas.reversed())], ["areas": Array(areas.dropLast())],
            ["findings": [finding, finding]], ["findings": [finding, before]],
            ["findings": [finding.merging(["id": "tests.bad_id"]) { _, n in n }]],
            [
                "findings": (0...20).map { number in
                    finding.merging(["id": "runtime-verification.\(number)"]) { _, n in n }
                }
            ],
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
        for mismatch: [String: Any] in [
            ["requestId": UUID().uuidString], ["scope": "src"], ["revision": String(repeating: "1", count: 40)],
        ] {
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
        for evidence: [String: Any] in [
            ["path": "escape/text", "line": 1], ["path": "README.md", "line": 9999],
            ["path": "nonexistent", "line": 1], ["path": outside.path + "/text", "line": 1],
        ] {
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
struct ProjectAuditPromptTests {
    private struct SlowSkillScan: LibraryReading {
        let started = DispatchSemaphore(value: 0)
        let unblock = DispatchSemaphore(value: 0)

        func scan(checkout: LibraryCheckout?) -> LibrarySnapshot {
            started.signal()
            _ = unblock.wait(timeout: .now() + 5)
            return LibrarySnapshot()
        }

        func read(_ entry: LibraryEntry) throws -> String { throw WorkspaceError.changed }
        func readMarkdown(_ url: URL) throws -> String { throw WorkspaceError.changed }
    }

    private func launch(in fixture: AuditFixture, chat: ReviewChat? = nil) -> SkillLaunch {
        SkillLaunch(
            checkout: LibraryCheckout(fixture.checkout), issue: nil, taskTitle: "Current task",
            handoff: GuardedPromptHandoff(chat: chat, isCurrent: { true }),
            reader: LibraryCatalog(home: fixture.gitFixture.root.path, environment: [:]))
    }

    @Test func fullRecheckIncludesAllRetainedIDsWithinPromptLimit() throws {
        let fixture = try AuditFixture()
        let request = try fixture.request()
        let ids = (1...ProjectHealthHistory.findingLimit).map { "tests.\($0)-" + String(repeating: "a", count: 151) }
        let now = Date()
        var history = ProjectHealthHistory.Record()
        var scope = history.scope(request, version: 1, now: now)
        let prior = ProjectHealthHistory.Evidence(
            date: now, revision: request.checkout.revision, fingerprint: "earlier",
            citations: [])
        scope.findings = ids.map { .init(id: $0, area: .tests, status: .stillOpen, latest: prior) }
        history.retain(scope)
        let candidates = history.scope(request, version: 1, now: now).resolutionCandidates
        #expect(candidates == ids)
        scope.findings[0].status = .resolved
        scope.findings[0].resolution = prior
        history.retain(scope)
        #expect(history.scope(request, version: 1, now: now).resolutionCandidates == Array(ids.dropFirst()))
        let full = ProjectAuditPrompt(
            request: request, finding: nil, launch: launch(in: fixture), resolutionCandidates: candidates)
        let text = full.compose("")
        #expect(ReviewPrompt.accepts(text))
        #expect(ids.allSatisfy { text.contains($0) })
        let finding = try #require(ProjectAudit.decode(fixture.original).findings.first)
        let focused = ProjectAuditPrompt(
            request: request, finding: nil, launch: launch(in: fixture),
            focusedFinding: finding, resolutionCandidates: candidates)
        let focusedText = focused.compose("")
        #expect(focusedText.contains("Earlier finding IDs: " + ReviewPrompt.quote(finding.id)))
        #expect(ids.allSatisfy { !focusedText.contains($0) })
    }

    @Test func investigationUsesSelectedProviderAndKeepsActiveReport() async throws {
        let fixture = try AuditFixture()
        try writeSkill("investigate", to: fixture.gitFixture.repository, location: ".codex/skills")
        let health = ProjectHealthController(git: fixture.git)
        health.select(fixture.checkout)
        let request = try #require(await health.prepareActive(".") { true })
        #expect(await health.importReport(try fixture.response(request)) { true })
        let finding = try #require(health.result?.report.findings.first)
        let chat = ReviewChat(sessionID: UUID(), provider: .codex, isAvailable: { true }) { _, current in current() }
        let draft = ProjectAuditPrompt(request: request, finding: finding, launch: launch(in: fixture, chat: chat))
        let preview = try #require(await draft.prepared(in: health) { true })
        let text = preview.compose("Inspect the CLI entry point")
        let evidence = try #require(finding.evidence.first)
        #expect(text.hasPrefix("$investigate "))
        #expect(text.contains("Keep the investigation read-only"))
        #expect(text.contains(ReviewPrompt.quote(evidence.label)))
        #expect(text.contains(ReviewPrompt.quote("Inspect the CLI entry point")))
        #expect(await preview.insert(text, in: health) { true })
        #expect(health.result?.report.requestId == request.id && health.followUp == nil)
    }

    @Test func historicalCorrectionCopiesReadOnlyEvidenceWithoutActivatingAnAudit() async throws {
        let fixture = try AuditFixture()
        let health = ProjectHealthController(git: fixture.git)
        health.select(fixture.checkout)
        let original = try #require(await health.prepareActive(".") { true })
        #expect(await health.importReport(try fixture.response(original)) { true })
        let finding = try #require(health.history.scope(original, version: 1, now: .distantPast).findings.first)
        let request = try #require(await health.prepare(".") { true })
        let handoff = ProjectHealthHandoff(skill: .correct, finding: finding)
        let draft = ProjectAuditPrompt(request: request, finding: nil, launch: launch(in: fixture), handoff: handoff)
        let preview = try #require(await draft.prepared(in: health) { true })
        let text = preview.compose("")
        #expect(text.hasPrefix("Use the correct skill."))
        let revision = try #require(request.checkout.revision)
        #expect(text.contains("at revision " + ReviewPrompt.quote(revision)))
        #expect(text.contains("and scope " + ReviewPrompt.quote(request.scope)))
        #expect(text.contains("Work in read-only analysis mode"))
        #expect(text.contains(ReviewPrompt.quote(finding.id)))
        let citation = try #require(finding.latest.citations.first)
        #expect(text.contains(ReviewPrompt.quote(citation.label)))
        var copied: String?
        #expect(
            await preview.copy(text, in: health, current: { true }) {
                copied = $0
                return true
            })
        #expect(copied == text)
        #expect(health.result?.report.requestId == original.id && health.followUp == nil)
        #expect(health.history.scope(request, version: 1, now: .distantPast).findings.first?.latest == finding.latest)
    }

    @Test func preparationRejectsAContextChangeDuringSkillScan() async throws {
        let fixture = try AuditFixture()
        let health = ProjectHealthController(git: fixture.git)
        health.select(fixture.checkout)
        let request = try #require(await health.prepare(".") { true })
        let reader = SlowSkillScan()
        defer { reader.unblock.signal() }
        var selected = true
        var configured = launch(in: fixture)
        configured.reader = reader
        let draft = ProjectAuditPrompt(request: request, finding: nil, launch: configured)
        let pending = Task { await draft.prepared(in: health) { selected } }
        try await waitUntil { reader.started.wait(timeout: .now()) == .success }
        selected = false
        reader.unblock.signal()
        #expect(await pending.value == nil)
    }

    @Test(arguments: [false, true])
    func focusedAuditActivatesOnlyAfterSuccessfulHandoff(usingCopy: Bool) async throws {
        let fixture = try AuditFixture()
        let health = ProjectHealthController(git: fixture.git)
        health.select(fixture.checkout)
        let original = try #require(await health.prepareActive(".") { true })
        #expect(await health.importReport(try fixture.response(original)) { true })
        let finding = try #require(health.result?.report.findings.first)
        let request = try #require(await health.prepare(".") { true })
        var succeeds = false
        var attempted = 0
        let transfer = { (_: String) in
            #expect(health.followUp == nil && health.result?.report.requestId == original.id)
            attempted += 1
            return succeeds
        }
        let chat = ReviewChat(sessionID: UUID(), isAvailable: { true }) { text, current in
            guard current() else { return false }
            return transfer(text)
        }
        let preview = ProjectAuditPrompt(
            request: request, finding: nil, launch: launch(in: fixture, chat: chat),
            focusedFinding: finding)
        let text = preview.compose("")
        #expect(text.contains("Re-audit only finding " + ReviewPrompt.quote(finding.id)))
        #expect(text.contains(ReviewPrompt.quote(finding.acceptanceCheck)))
        if usingCopy {
            #expect(await !preview.copy(text, in: health, current: { true }, writeToClipboard: transfer))
        } else {
            #expect(await !preview.insert(text, in: health) { true })
        }
        #expect(attempted == 1 && health.followUp == nil)
        succeeds = true
        if usingCopy {
            #expect(await preview.copy(text, in: health, current: { true }, writeToClipboard: transfer))
        } else {
            #expect(await preview.insert(text, in: health) { true })
        }
        #expect(attempted == 2)
        #expect(health.followUp?.request.id == request.id && health.followUp?.finding == finding.id)
        #expect(health.result?.report.requestId == original.id)
    }

    @Test(arguments: [false, true])
    func focusedInsertRejectsCancellationOrAStaleSelectionAtPaste(cancelled: Bool) async throws {
        let fixture = try AuditFixture()
        let health = ProjectHealthController(git: fixture.git)
        health.select(fixture.checkout)
        let original = try #require(await health.prepareActive(".") { true })
        #expect(await health.importReport(try fixture.response(original)) { true })
        let finding = try #require(health.result?.report.findings.first)
        let request = try #require(await health.prepare(".") { true })
        var selected = true
        var reachedTerminal = false
        let chat = ReviewChat(sessionID: UUID(), isAvailable: { true }) { _, current in
            try #require(current())
            reachedTerminal = true
            await Task.yield()
            if cancelled {
                withUnsafeCurrentTask { $0?.cancel() }
            } else {
                selected = false
            }
            return current()
        }
        let preview = ProjectAuditPrompt(
            request: request, finding: nil, launch: launch(in: fixture, chat: chat),
            focusedFinding: finding)
        let pending = Task { await preview.insert(preview.compose(""), in: health) { selected } }
        #expect(await !pending.value)
        #expect(reachedTerminal && health.followUp == nil && health.result?.report.requestId == original.id)
    }

    @Test func fixWithIncompatibleSkillCanNeitherCopyNorInsert() async throws {
        let fixture = try AuditFixture()
        try writeSkill("orchestrate", to: fixture.gitFixture.repository, location: ".codex/skills")
        let health = ProjectHealthController(git: fixture.git)
        health.select(fixture.checkout)
        let request = try #require(await health.prepareActive(".") { true })
        #expect(await health.importReport(try fixture.response(request)) { true })
        let finding = try #require(health.result?.report.findings.first)
        let item = try #require(health.improvement(for: finding))
        let chat = ReviewChat(sessionID: UUID(), provider: .copilot, isAvailable: { true }) { _, _ in
            Issue.record("An implementation with an incompatible skill reached the terminal")
            return true
        }
        let draft = ProjectAuditPrompt(
            request: request, finding: nil, launch: launch(in: fixture, chat: chat),
            improvement: item)
        let preview = try #require(await draft.prepared(in: health) { true })
        #expect(!preview.allowsCopy && preview.chat == nil)
        #expect(preview.contentError?.contains("unambiguous correct or orchestrate skill") == true)
        let text = preview.compose("")
        #expect(
            await !preview.copy(text, in: health, current: { true }) { _ in
                Issue.record("An implementation prompt was copied")
                return true
            })
        let reservations = ProjectImprovementReservations()
        #expect(await !preview.insert(text, in: health, reservations: reservations) { true })
        #expect(reservations.reservation(for: fixture.checkout) == nil)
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
        #expect(controller.request?.checkout.checkout == anotherTask)
        #expect(controller.request?.reportURL == request.reportURL)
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
        try FileManager.default.createSymbolicLink(
            atPath: repo.appendingPathComponent("alias").path,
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
        let launch = SkillLaunch(
            checkout: LibraryCheckout(fixture.checkout), issue: nil, taskTitle: "Current task",
            handoff: GuardedPromptHandoff(chat: nil, isCurrent: { true }))
        let preview = ProjectAuditPrompt(request: proposed, finding: nil, launch: launch)
        let checking = Task {
            await preview.copy(preview.compose(""), in: controller, current: { isOpen }) { _ in
                Issue.record("A stale audit prompt was copied")
                return true
            }
        }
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
        let unavailableLaunch = SkillLaunch(
            checkout: LibraryCheckout(fixture.checkout), issue: nil, taskTitle: "Current task",
            handoff: GuardedPromptHandoff(chat: unavailable, isCurrent: { true }))
        let unavailablePreview = ProjectAuditPrompt(request: proposed, finding: nil, launch: unavailableLaunch)
        let inserted = await unavailablePreview.insert(unavailablePreview.compose(""), in: controller) { true }
        #expect(!inserted && controller.request?.id == request.id && controller.result != nil)

        #expect(await preview.copy(preview.compose(""), in: controller, current: { true }) { _ in true })
        #expect(controller.request?.id == proposed.id && controller.result == nil)
    }

    @Test(arguments: [false, true])
    func restoresCheckoutHealth(usingDifferentCheckout: Bool) async throws {
        let fixture = try AuditFixture()
        let firstScope = ProjectHealthSessions.Scope.session(UUID())
        let secondScope = ProjectHealthSessions.Scope.session(UUID())
        let otherCheckout = usingDifferentCheckout ? try fixture.clone("Second session") : fixture.checkout
        let sessions = ProjectHealthSessions(git: fixture.git)
        sessions.select(firstScope, checkout: fixture.checkout)
        let first = try #require(sessions.active)
        first.isOpen = true
        let request = try #require(await first.controller.prepareActive(".", current: { true }))
        #expect(await first.controller.importReport(try fixture.response(request), current: { true }))
        let finding = try #require(first.controller.result?.report.findings.first)
        first.controller.improvements.include(finding.id)
        first.controller.improvements.setNotes("Keep the local workflow", for: finding.id)
        first.presentation.reportAnchor = .finding(finding.id)
        first.presentation.expansion(.improvement, current: { true }).wrappedValue = true
        let before = sessions.activation
        sessions.select(nil, checkout: otherCheckout)
        #expect(sessions.active == nil)
        sessions.select(secondScope, checkout: otherCheckout)
        let second = try #require(sessions.active)
        #expect(sessions.activation != before)
        #expect((first === second) == !usingDifferentCheckout)
        #expect(second.isOpen == !usingDifferentCheckout)
        #expect(second.controller.improvements.ids == (usingDifferentCheckout ? [] : [finding.id]))
        #expect(second.controller.result?.report.findings.first == (usingDifferentCheckout ? nil : finding))
        #expect(second.presentation.reportAnchor == (usingDifferentCheckout ? nil : .finding(finding.id)))

        sessions.select(.launch, checkout: fixture.checkout)
        #expect(sessions.active === first)
        sessions.select(firstScope, checkout: fixture.checkout)
        #expect(sessions.active === first)
        #expect(first.controller.request?.id == request.id)
        #expect(first.controller.comparison != nil)
        #expect(first.presentation.isExpanded(.improvement))
        #expect(first.controller.improvements.notes(for: finding.id) == "Keep the local workflow")
    }

    @Test func hostedInspectorFitsNarrowPanelAndRestoresCheckoutPresentation() async throws {
        _ = NSApplication.shared
        let fixture = try AuditFixture()
        let sessions = ProjectHealthSessions(git: fixture.git)
        let first = ProjectHealthSessions.Scope.session(UUID())
        sessions.select(first, checkout: fixture.checkout)
        let entry = try #require(sessions.active)
        let controller = entry.controller
        let request = try #require(await controller.prepareActive(".") { true })
        #expect(await controller.importReport(try fixture.response(request)) { true })
        let finding = try #require(controller.result?.report.findings.first)

        func panel() -> some View {
            let activation = sessions.activation
            let current = { sessions.activation == activation }
            return ProjectHealthInspector(
                controller: controller, presentation: entry.presentation, checkout: fixture.checkout,
                isCurrent: current, prompt: { _, _ in }, fix: { _ in }, reaudit: { _, _ in },
                history: ProjectHealthHistoryView(
                    controller: controller, presentation: entry.presentation, checkout: fixture.checkout,
                    current: current, observedRun: nil, runCurrent: { _ in false },
                    recheck: { _, _ in }, handoff: { _, _ in }, feature: { _ in }),
                openProfile: {}, review: {}, pendingGitChange: false, close: {}
            ).id(activation)
        }
        let host = NSHostingView(rootView: panel())
        host.sizingOptions = .minSize
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 350, height: 450),
            styleMask: [.resizable, .titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        window.layoutIfNeeded()
        #expect(host.bounds.width == 350)
        #expect(host.fittingSize.width <= 350)
        #expect(!entry.presentation.isExpanded(.history))

        let active = sessions.activation
        let details = entry.presentation.expansion(
            .details(request.id, finding.id), current: { sessions.activation == active })
        details.wrappedValue = true
        sessions.select(.session(UUID()), checkout: fixture.checkout)
        host.rootView = panel()
        window.layoutIfNeeded()
        details.wrappedValue = false
        #expect(entry.presentation.isExpanded(.details(request.id, finding.id)))
        #expect(host.fittingSize.width <= 350)
    }

    @Test func invalidatesInFlightHealthImportWhenReturningToSession() async throws {
        let fixture = try AuditFixture()
        let scope = ProjectHealthSessions.Scope.session(UUID())
        let sessions = ProjectHealthSessions(git: fixture.git)
        sessions.select(scope, checkout: fixture.checkout)
        let entry = try #require(sessions.active)
        let request = try #require(await entry.controller.prepareActive(".", current: { true }))
        let bytes = try fixture.response(request)
        let activation = sessions.activation
        let importing = Task {
            await entry.controller.importReport(bytes, current: { sessions.activation == activation })
        }
        for _ in 0..<1_000 {
            if entry.controller.busy { break }
            await Task.yield()
        }
        #expect(entry.controller.busy)
        sessions.select(.session(UUID()), checkout: fixture.checkout)
        sessions.select(scope, checkout: fixture.checkout)

        #expect(sessions.active === entry)
        #expect(!entry.controller.busy)
        #expect(await importing.value == false)
        #expect(entry.controller.result == nil)
        #expect(entry.controller.comparison == nil)
        #expect(await entry.controller.importReport(bytes, current: { true }))
    }

    @Test func clearsCachedComparisonAcrossWorktreesOnlyInTheSameRepository() async throws {
        let fixture = try AuditFixture()
        let worktree = try await fixture.gitFixture.create(.change)
        let worktreeCheckout = try #require(
            ReviewContext(
                task: worktree.task,
                repository: worktree.repository, managed: worktree
            ).checkout)
        let clone = try fixture.clone("Unrelated repository")
        let sessions = ProjectHealthSessions(git: fixture.git)

        sessions.select(.launch, checkout: fixture.checkout)
        let main = try #require(sessions.active).controller
        let mainRequest = try #require(await main.prepareActive(".", current: { true }))
        #expect(await main.importReport(try fixture.response(mainRequest), current: { true }))
        #expect(main.comparison != nil)

        sessions.select(.session(UUID()), checkout: clone)
        let unrelated = try #require(sessions.active).controller
        let unrelatedRequest = try #require(await unrelated.prepareActive(".", current: { true }))
        #expect(await unrelated.importReport(try fixture.response(unrelatedRequest), current: { true }))
        #expect(unrelated.comparison != nil)

        sessions.select(.session(UUID()), checkout: worktreeCheckout)
        let clearing = try #require(sessions.active).controller
        clearing.clearHistory(current: { false })
        #expect(main.comparison != nil)
        clearing.clearHistory(current: { true })

        sessions.select(.launch, checkout: fixture.checkout)
        #expect(sessions.active?.controller === main)
        #expect(main.request?.id == mainRequest.id)
        #expect(main.result != nil)
        #expect(main.comparison == nil)
        #expect(main.history.importedRequests.isEmpty)
        #expect(unrelated.comparison != nil)
        #expect(!unrelated.history.importedRequests.isEmpty)
    }

    @Test func launchAndExitRetainCheckoutHealthAndRebindRequests() async throws {
        let fixture = try AuditFixture()
        let id = UUID()
        let sessions = ProjectHealthSessions(git: fixture.git)
        sessions.select(.launch, checkout: fixture.checkout)
        let launch = try #require(sessions.active)
        launch.isOpen = true
        let request = try #require(await launch.controller.prepareActive(".") { true })
        #expect(await launch.controller.importReport(try fixture.response(request)) { true })
        let finding = try #require(launch.controller.result?.report.findings.first)
        let focused = try #require(await launch.controller.prepare(".") { true })
        #expect(launch.controller.activate(focused, focusedOn: finding.id))
        launch.controller.improvements.setNotes("Keep this note without selecting the finding", for: finding.id)
        let changedTask = ReviewCheckout(task: .explore, repository: fixture.checkout.repository, managed: nil)
        let activation = sessions.activation
        sessions.select(.session(id), checkout: changedTask)
        #expect(sessions.active === launch)
        #expect(launch.controller.request?.id == request.id)
        #expect(launch.controller.request?.reportURL == request.reportURL)
        #expect(launch.controller.followUp?.request.id == focused.id)
        #expect(launch.controller.followUp?.request.reportURL == focused.reportURL)
        #expect(launch.controller.followUp?.request.checkout.checkout == changedTask)
        let fix = try #require(launch.controller.improvement(for: finding))
        #expect(fix.task == .explore && !fix.notes.isEmpty)
        #expect(!launch.controller.activate(request))
        #expect(
            !(await launch.controller.importReport(try fixture.response(request)) { sessions.activation == activation })
        )
        sessions.retainSessions([])
        #expect(sessions.active == nil)
        sessions.select(.launch, checkout: fixture.checkout)
        #expect(sessions.active === launch)
        #expect(launch.controller.request?.checkout.checkout == fixture.checkout)
        #expect(launch.isOpen)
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

    @Test func restoredSnapshotRestoresDismissalsOnTheFirstRefresh() async throws {
        let fixture = try AuditFixture()
        let controller = ProjectHealthController(git: fixture.git)
        controller.select(fixture.checkout)
        let request = try #require(await controller.prepareActive(".") { true })
        #expect(await controller.importReport(try fixture.response(request)) { true })
        let finding = try #require(controller.result?.report.findings.first)
        await controller.decide("Already tracked", finding: finding) { true }
        let path = fixture.gitFixture.repository.appendingPathComponent("README.md")
        let original = try Data(contentsOf: path)
        try (original + Data("\nTemporary change\n".utf8)).write(to: path)
        #expect(await controller.refresh { true } == .stale)
        try original.write(to: path)
        #expect(await controller.refresh { true } == .verified)
        #expect(controller.dismissed[finding.id] == "Already tracked")
        #expect(controller.improvement(for: finding) == nil)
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
        let sessions = ProjectHealthSessions(git: fixture.git)
        let originalSession = UUID()
        sessions.select(.session(originalSession), checkout: checkout)
        let controller = try #require(sessions.active?.controller)
        let request = try #require(await controller.prepareActive(".", current: { true }))
        let bytes = try fixture.response(request) { json in
            guard let findings = json["findings"] as? [[String: Any]], let smoke = findings.first else { return }
            json["findings"] =
                findings + [
                    smoke.merging(["id": "runtime-verification.unselected"]) { _, new in new },
                    smoke.merging(["id": "runtime-verification.z-dismissed"]) { _, new in new },
                ]
        }
        #expect(await controller.importReport(bytes, current: { true }))
        let findings = try #require(controller.result?.report.findings)
        let smoke = try #require(findings.first { $0.id == smokeID })
        let unselected = try #require(findings.first { $0.id.hasSuffix(".unselected") })
        let dismissed = try #require(findings.first { $0.id.hasSuffix(".z-dismissed") })
        controller.improvements.include(smoke.id)
        controller.improvements.include(unselected.id)
        controller.improvements.move(unselected.id, by: -1)
        #expect(controller.improvements.ids == [unselected.id, smokeID])
        controller.improvements.exclude(unselected.id)
        await controller.decide("Tracked separately", finding: dismissed, current: { true })
        controller.improvements.exclude(smoke.id)
        controller.improvements.setNotes("Use the existing workflow", for: smoke.id)
        let checkedItem = try #require(controller.improvement(for: smoke))
        try writeSkill("orchestrate", to: repo.root)
        let reservations = ProjectImprovementReservations()
        var insertedPrompt: String?
        let chat = ReviewChat(sessionID: UUID(), provider: .codex, isAvailable: { true }) { text, current in
            guard current() else { return false }
            #expect(
                await !reservations.insert(checkedItem) {
                    Issue.record("A competing fix entered the reserved checkout")
                    return true
                })
            insertedPrompt = text
            return true
        }
        let launch = SkillLaunch(
            checkout: LibraryCheckout(checkout), issue: nil, taskTitle: "Current task",
            handoff: GuardedPromptHandoff(chat: chat, isCurrent: { true }),
            reader: LibraryCatalog(home: repo.root.path, environment: [:]))
        let draft = ProjectAuditPrompt(
            request: request, finding: nil, launch: launch, improvement: checkedItem)
        let preview = try #require(await draft.prepared(in: controller) { true })
        let text = preview.compose("")
        #expect(!preview.allowsCopy)
        #expect(
            await !preview.copy(text, in: controller, current: { true }) { _ in
                Issue.record("An implementation prompt was copied")
                return true
            })
        #expect(await preview.insert(text, in: controller, reservations: reservations) { true })
        let prompt = try #require(insertedPrompt)
        #expect(prompt == text && prompt.hasPrefix("$orchestrate "))
        #expect(prompt.contains(tree.task.id) && prompt.contains(tree.path) && prompt.contains(smokeID))
        #expect(prompt.contains(smoke.acceptanceCheck) && prompt.contains("Use the existing workflow"))
        #expect(prompt.contains("Stop and wait for explicit approval"))
        #expect(!prompt.contains(unselected.id) && !prompt.contains(dismissed.id))
        let reservation = try #require(reservations.reservation(for: checkout))
        #expect(reservation.inserted && reservation.finding == smokeID)
        #expect(await !preview.insert(text, in: controller, reservations: reservations) { true })

        let secondSession = UUID()
        sessions.select(.session(secondSession), checkout: checkout)
        sessions.retainSessions([secondSession])
        #expect(sessions.active?.controller === controller)
        #expect(reservations.reservation(for: checkout) == reservation)
        let competingItem = try #require(controller.improvement(for: unselected))
        #expect(
            await !reservations.insert(competingItem) {
                Issue.record("The second session acquired the reserved checkout")
                return true
            })

        // Local stand-in for implementation after explicit approval in the chat.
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
        #expect(await !controller.checkImprovement(checkedItem, current: { true }))
        #expect(controller.result?.freshness == .stale)
        #expect(reservations.reservation(for: checkout) == reservation)
        reservations.release(reservation, in: checkout)
        #expect(reservations.reservation(for: checkout) == nil)

        let followUp = try #require(await controller.prepare(".", current: { true }))
        #expect(controller.activate(followUp, focusedOn: smokeID))
        #expect(
            await !controller.importReport(
                try fixture.response(followUp) { json in
                    guard var findings = json["findings"] as? [[String: Any]] else { return }
                    findings[0]["id"] = unselected.id
                    json["findings"] = findings
                }, focused: true, current: { true }))
        #expect(
            await controller.importReport(
                try fixture.response(followUp) { json in
                    json["findings"] = []
                    guard var areas = json["areas"] as? [[String: Any]],
                        let index = areas.firstIndex(where: { $0["area"] as? String == "runtime-verification" })
                    else { return }
                    areas[index]["status"] = "established"
                    areas[index]["summary"] = "The job now asserts the documented CLI output. \(smokeID) is resolved."
                    areas[index]["evidence"] = [["path": workflow, "line": 10]]
                    json["areas"] = areas
                }, focused: true, current: { true }))
        #expect(controller.followUpResult?.freshness == .verified)
        #expect(controller.followUpResult?.report.findings.isEmpty == true)
        #expect(controller.result?.report.findings.map(\.id) == findings.map(\.id))
        #expect(controller.improvements.ids.isEmpty)
        #expect(controller.improvements.notes(for: smokeID) == "Use the existing workflow")
        await controller.refresh(current: { true })
        #expect(controller.dismissed[dismissed.id] == "Tracked separately")
    }

    enum LateChange: CaseIterable {
        case session, dismissal, notes
    }

    @Test(arguments: LateChange.allCases)
    func lateChangeRejectsPasteAndReleasesReservation(_ change: LateChange) async throws {
        let fixture = try AuditFixture()
        try writeSkill("correct", to: fixture.gitFixture.root)
        let sessions = ProjectHealthSessions(git: fixture.git)
        let checkout = fixture.checkout
        sessions.select(.session(UUID()), checkout: checkout)
        let controller = try #require(sessions.active?.controller)
        let activation = sessions.activation
        let active: @MainActor () -> Bool = { sessions.activation == activation }
        let request = try #require(await controller.prepareActive(".", current: active))
        #expect(await controller.importReport(try fixture.response(request), current: active))
        let finding = try #require(controller.result?.report.findings.first)
        let item = try #require(controller.improvement(for: finding))
        var reachedTerminal = false
        let chat = ReviewChat(sessionID: UUID(), provider: .codex, isAvailable: { true }) { _, current in
            try #require(current())
            reachedTerminal = true
            switch change {
            case .session:
                sessions.select(.session(UUID()), checkout: checkout)
            case .dismissal:
                await controller.decide("Tracked separately", finding: finding, current: active)
            case .notes:
                controller.improvements.setNotes("Changed", for: finding.id)
                controller.improvements.setNotes("", for: finding.id)
            }
            return current()
        }
        let launch = SkillLaunch(
            checkout: LibraryCheckout(checkout), issue: nil, taskTitle: "Current task",
            handoff: GuardedPromptHandoff(chat: chat, isCurrent: active),
            reader: LibraryCatalog(home: fixture.gitFixture.root.path, environment: [:]))
        let draft = ProjectAuditPrompt(request: request, finding: nil, launch: launch, improvement: item)
        let preview = try #require(await draft.prepared(in: controller, current: active))
        let text = preview.compose("")
        #expect(text.hasPrefix("$correct "))
        let reservations = ProjectImprovementReservations()
        #expect(await !preview.insert(text, in: controller, reservations: reservations, current: active))
        #expect(reachedTerminal)
        #expect(reservations.reservation(for: checkout) == nil)
    }

    @Test(arguments: [Program.codex, .copilot])
    func selectsProviderCompatibleSpecialistOrFallback(_ provider: Program) async throws {
        let fixture = try AuditFixture()
        let repo = fixture.gitFixture.repository
        let location = provider == .codex ? ".codex/skills" : ".github/skills"
        try writeSkill("correct", to: repo, location: location)
        try writeSkill("orchestrate", to: repo, location: location)
        let controller = ProjectHealthController(git: fixture.git)
        controller.select(fixture.checkout)
        let request = try #require(await controller.prepareActive(".") { true })
        #expect(await controller.importReport(try fixture.response(request)) { true })
        let finding = try #require(controller.result?.report.findings.first)
        let item = try #require(controller.improvement(for: finding))
        let chat = ReviewChat(sessionID: UUID(), provider: provider, isAvailable: { true }) { _, current in current() }
        let launch = SkillLaunch(
            checkout: LibraryCheckout(fixture.checkout), issue: nil, taskTitle: "Current task",
            handoff: GuardedPromptHandoff(chat: chat, isCurrent: { true }),
            reader: LibraryCatalog(home: fixture.gitFixture.root.path, environment: [:]))
        let draft = ProjectAuditPrompt(request: request, finding: nil, launch: launch, improvement: item)
        let specialist = try #require(await draft.prepared(in: controller) { true })
        #expect(specialist.launch.selection?.entry.declaredSkillName == "correct")
        #expect(specialist.compose("").contains("Stop and wait for explicit approval in this chat"))
        let duplicate = try writeSkill("correct", to: repo)
        let ambiguous = try #require(await draft.prepared(in: controller) { true })
        #expect(ambiguous.launch.selection?.entry.declaredSkillName == "orchestrate")
        try FileManager.default.removeItem(at: duplicate.deletingLastPathComponent())
        try FileManager.default.removeItem(at: repo.appendingPathComponent(location + "/correct"))
        let fallback = try #require(await draft.prepared(in: controller) { true })
        #expect(fallback.launch.selection?.entry.declaredSkillName == "orchestrate")
        #expect(fallback.compose("").contains("Only after explicit approval"))
    }

}

@MainActor
struct ProjectHealthHistoryTests {
    @Test(arguments: [false, true])
    func focusedOmissionRetainsItsIncompleteInspectionDetails(truncated: Bool) async throws {
        let fixture = try AuditFixture()
        let controller = ProjectHealthController(git: fixture.git)
        controller.select(fixture.checkout)
        let full = try #require(await controller.prepareActive(".") { true })
        #expect(await controller.importReport(try fixture.response(full)) { true })
        let finding = try #require(controller.result?.report.findings.first)
        let focused = try #require(await controller.prepare(".") { true })
        #expect(controller.activate(focused, focusedOn: finding.id))
        let report = try fixture.response(focused) { json in
            json["findings"] = []
            json["truncated"] = truncated
            if !truncated {
                json["gaps"] = [["area": finding.area.rawValue, "reason": "The runtime was unavailable."]]
            }
        }
        #expect(await controller.importReport(report, focused: true) { true })
        let focusedResult = try #require(controller.followUpResult)
        #expect(focusedResult.freshness == .verified)
        #expect(focusedResult.report.focusedSummary == "No matching finding returned. Inspection was incomplete.")
        #expect(focusedResult.report.truncated == truncated)
        #expect(focusedResult.report.gaps.map(\.reason) == (truncated ? [] : ["The runtime was unavailable."]))
        #expect(controller.result?.report.incomplete == false)
        #expect(controller.result?.report.findings.first == finding)
    }

    @Test func comparesVerifiedReportsAcrossRestartAndOnlyClosesTheFocusedFinding() async throws {
        let fixture = try AuditFixture()
        var time = Date(timeIntervalSince1970: 10_000)
        let controller = ProjectHealthController(git: fixture.git, clock: { time })
        controller.select(fixture.checkout)
        let initial = try fixture.request(id: "initial")
        let report = try ProjectAudit.decode(fixture.original)
        let finding = try #require(report.findings.first)
        let otherID = "runtime-verification.second-check"
        let initialBytes = try fixture.response(initial) { json in
            let original = (json["findings"] as? [[String: Any]]) ?? []
            json["findings"] =
                original
                + original.map { item in
                    item.merging(["id": otherID, "impact": "The CLI error path lacks a run check."]) { _, new in new }
                }
        }
        #expect(controller.activate(initial))
        #expect(await controller.importReport(initialBytes) { true })
        #expect(controller.comparison?.findings.map(\.status) == [.new, .new])
        await controller.decide("Accepted temporarily", finding: finding, current: { true })
        #expect(controller.dismissed[finding.id] == "Accepted temporarily")

        time += 60
        #expect(!(await controller.importReport(Data("broken response".utf8)) { true }))
        #expect(controller.comparison?.findings.map(\.status) == [.unknown, .unknown])
        #expect(await controller.importReport(initialBytes) { true })
        #expect(controller.comparison?.findings.map(\.status) == [.new, .new])
        #expect(controller.comparison?.findings.first?.latest.date == Date(timeIntervalSince1970: 10_000))

        let conflicting = try AuditFixture.edited(initialBytes) { $0["findings"] = [] }
        #expect(await controller.importReport(conflicting) { true })
        #expect(controller.result?.report.findings.isEmpty == true)
        #expect(controller.comparison?.findings.map(\.status) == [.unknown, .unknown])
        #expect(controller.previousScope?.findings.map(\.status) == [.new, .new])
        #expect(await controller.importReport(initialBytes) { true })
        #expect(controller.comparison?.findings.map(\.status) == [.new, .new])
        let restarted = ProjectHealthController(git: fixture.git, clock: { time })
        restarted.select(fixture.checkout)
        let previous = try #require(restarted.previousScope)
        let focused = try #require(await restarted.prepareRecheck(previous) { true })
        #expect(restarted.activate(focused, focusedOn: finding.id))
        let incomplete = try fixture.response(focused) { json in
            json["findings"] = []
            json["truncated"] = true
            var areas = (json["areas"] as? [[String: Any]]) ?? []
            if let index = areas.firstIndex(where: { ($0["area"] as? String) == finding.area.rawValue }) {
                areas[index]["status"] = "established"
            }
            json["areas"] = areas
        }
        #expect(await restarted.importReport(incomplete, focused: true) { true })
        #expect(restarted.comparison?.findings.map(\.status) == [.unknown])
        let partial = try #require(restarted.comparison)
        let partialCandidate = try #require(partial.findings.first)
        #expect(restarted.resolutionReview(for: partialCandidate, in: partial.scope) == nil)
        #expect(restarted.previousScope?.findings.map(\.status) == [.new, .new])

        let positive = try #require(await restarted.prepareRecheck(previous) { true })
        #expect(restarted.activate(positive, focusedOn: finding.id))
        let resolved = try fixture.response(positive) { json in
            json["findings"] = []
            var areas = (json["areas"] as? [[String: Any]]) ?? []
            if let index = areas.firstIndex(where: { ($0["area"] as? String) == finding.area.rawValue }) {
                areas[index]["status"] = "established"
                areas[index]["summary"] =
                    "The smoke-check command now invokes the CLI and asserts its output. \(finding.id) is resolved."
            }
            json["areas"] = areas
        }
        #expect(await restarted.importReport(resolved, focused: true) { true })
        #expect(restarted.request == nil)
        #expect(await restarted.refresh { true } == .verified)
        #expect(restarted.comparison?.findings.map(\.status) == [.unknown])
        let compared = try #require(restarted.comparison)
        let candidate = try #require(compared.findings.first)
        let coverage = try #require(restarted.resolutionReview(for: candidate, in: compared.scope))
        #expect(await restarted.confirmResolutions([coverage], in: compared.scope) { true })
        #expect(restarted.comparison?.findings.map(\.status) == [.resolved])
        #expect(await restarted.importReport(resolved, focused: true) { true })
        #expect(restarted.comparison?.findings.map(\.status) == [.resolved])
        #expect(restarted.previousScope?.findings.first { $0.id == otherID }?.status == .new)
        #expect(restarted.comparison?.findings.first?.resolution?.citations.isEmpty == false)

        let storage = try #require(try fixture.git.store.directory("ProjectHealth History-v1", create: false))
        let filename = try #require(try storage.names(limit: 2).first)
        let goodHistory = try #require(try storage.read(filename, limit: ProjectHealthHistory.byteLimit))
        #expect(try storage.publish(Data("invalid history".utf8), as: filename, replace: true))
        #expect(await restarted.importReport(try fixture.response(positive), focused: true) { true })
        #expect(restarted.followUpResult?.report.findings.map(\.id) == [finding.id])
        #expect(restarted.comparison?.findings.map(\.status) == [.unknown])
        #expect(restarted.message?.contains("damaged local Project Health history") == true)
        #expect(try storage.publish(goodHistory, as: filename, replace: true))
        #expect(await restarted.importReport(resolved, focused: true) { true })
        #expect(restarted.comparison?.findings.map(\.status) == [.resolved])

        time += 60
        let recurring = try #require(await restarted.prepareRecheck(previous) { true })
        #expect(restarted.activate(recurring))
        #expect(await restarted.importReport(try fixture.response(recurring)) { true })
        #expect(restarted.comparison?.findings.first { $0.id == finding.id }?.status == .recurring)
        #expect(
            restarted.comparison?.findings.first { $0.id == finding.id }?.prior?.date
                == Date(timeIntervalSince1970: 10_000))
        #expect(restarted.comparison?.findings.first { $0.id == finding.id }?.earlierResolution != nil)
        #expect(restarted.dismissed[finding.id] == "Accepted temporarily")

        let changed = try #require(await restarted.prepareRecheck(previous) { true })
        #expect(restarted.activate(changed))
        let secret = "private diagnostic could contain a token"
        let changedBytes = try fixture.response(changed) { json in
            var findings = (json["findings"] as? [[String: Any]]) ?? []
            findings[0]["impact"] = secret
            json["findings"] = findings
        }
        #expect(await restarted.importReport(changedBytes) { true })
        #expect(restarted.comparison?.findings.first { $0.id == finding.id }?.status == .stillOpen)
        #expect(restarted.comparison?.findings.first { $0.id == finding.id }?.changed == true)
        #expect(restarted.dismissed[finding.id] == nil)
        let directory = try #require(try fixture.git.store.directory("ProjectHealth History-v1", create: false))
        let name = try #require(try directory.names(limit: 2).first)
        let saved = try #require(try directory.read(name, limit: ProjectHealthHistory.byteLimit))
        let metadata = String(decoding: saved, as: UTF8.self)
        #expect(!metadata.contains(secret))
        #expect(!metadata.contains(fixture.checkout.path))
        #expect(!metadata.contains("Accepted temporarily"))
        #expect(!metadata.contains(finding.acceptanceCheck))
    }

    @Test func bulkResolutionRevalidatesEverySelectedFindingBeforeWriting() async throws {
        let fixture = try AuditFixture()
        let controller = ProjectHealthController(git: fixture.git)
        controller.select(fixture.checkout)
        let initial = try fixture.request()
        let finding = try #require(ProjectAudit.decode(fixture.original).findings.first)
        let secondID = "runtime-verification.second-check"
        let thirdID = "runtime-verification.workspace-smoke"
        let first = try fixture.response(initial) { json in
            guard let original = (json["findings"] as? [[String: Any]])?.first else { return }
            json["findings"] =
                [original]
                + [secondID, thirdID].map { id in
                    original.merging(["id": id]) { _, new in new }
                }
        }
        #expect(controller.activate(initial))
        #expect(await controller.importReport(first) { true })

        func recheck(_ summary: String, status: String) async throws -> Data {
            let request = try #require(await controller.prepare(".") { true })
            let bytes = try fixture.response(request) { json in
                json["findings"] = []
                var areas = (json["areas"] as? [[String: Any]]) ?? []
                if let index = areas.firstIndex(where: { ($0["area"] as? String) == finding.area.rawValue }) {
                    areas[index]["status"] = status
                    areas[index]["summary"] = summary
                }
                json["areas"] = areas
            }
            #expect(controller.activate(request))
            #expect(await controller.importReport(bytes) { true })
            return bytes
        }

        _ = try await recheck(
            "The CLI still lacks a check for \(finding.id). \(secondID) is not resolved. prefix.\(thirdID) is resolved.",
            status: "established")
        let negative = try #require(controller.comparison)
        #expect(controller.resolutionReviews(in: negative).isEmpty)
        #expect(negative.findings.allSatisfy { $0.status == .unknown })

        let positive = try await recheck(
            "README documents the replacement. \(finding.id) is resolved. \(secondID) is resolved. "
                + "\(thirdID) is resolved through a documented manual procedure.", status: "partial")
        let compared = try #require(controller.comparison)
        let reviews = controller.resolutionReviews(in: compared)
        #expect(reviews.map(\.id) == [finding.id, secondID, thirdID])
        #expect(compared.findings.allSatisfy { $0.status == .unknown })
        #expect(!(await controller.confirmResolutions(reviews, in: compared.scope) { false }))

        let store = ProjectHealthHistory(workspace: fixture.git.store)
        let before = try store.load(fixture.checkout)
        _ = try store.update(fixture.checkout) { $0.scopes[0].findings.removeAll { $0.id == secondID } }
        #expect(!(await controller.confirmResolutions(reviews, in: compared.scope) { true }))
        #expect(try store.load(fixture.checkout).scopes[0].findings.allSatisfy { $0.resolution == nil })
        #expect(controller.comparison?.findings.allSatisfy { $0.status == .unknown } == true)
        _ = try store.update(fixture.checkout) { $0 = before }

        let subset = reviews.filter { $0.id != secondID }
        #expect(await controller.confirmResolutions(subset, in: compared.scope) { true })
        #expect(await controller.importReport(positive) { true })
        let replay = try #require(controller.comparison)
        #expect(replay.findings.filter { $0.status == .resolved }.map(\.id) == [finding.id, thirdID])
        let pending = controller.resolutionReviews(in: replay)
        #expect(pending.map(\.id) == [secondID])
        try Data("working tree changed".utf8).write(
            to: fixture.gitFixture.repository.appendingPathComponent("README.md"))
        #expect(!(await controller.confirmResolutions(pending, in: replay.scope) { true }))
        #expect(controller.resolutionReviews(in: replay).isEmpty)
        let reopened = ProjectHealthController(git: fixture.git)
        reopened.select(fixture.checkout)
        #expect(reopened.previousScope?.findings.filter { $0.status == .resolved }.map(\.id) == [finding.id, thirdID])
    }

    @Test func incompleteMissingEvidenceFailedImportChangedScopeAndCloneDoNotClose() async throws {
        let fixture = try AuditFixture()
        let controller = ProjectHealthController(git: fixture.git)
        controller.select(fixture.checkout)
        let initial = try fixture.request()
        #expect(controller.activate(initial))
        #expect(await controller.importReport(try fixture.response(initial)) { true })

        let pending = try #require(await controller.prepare(".") { true })
        #expect(controller.activate(pending))
        #expect(!(await controller.importReport(Data("offline".utf8)) { true }))
        #expect(controller.comparison?.findings.first?.status == .unknown)
        #expect(controller.previousScope?.findings.first?.status == .new)
        let unverified = try fixture.response(pending) { json in
            json["revision"] = NSNull()
            json["findings"] = []
        }
        #expect(await controller.importReport(unverified) { true })
        #expect(controller.comparison?.findings.first?.status == .unknown)
        let missingCitation = try fixture.response(pending) { json in
            json["findings"] = []
            var areas = (json["areas"] as? [[String: Any]]) ?? []
            if let index = areas.firstIndex(where: { ($0["area"] as? String) == "runtime-verification" }) {
                areas[index]["status"] = "established"
                areas[index]["evidence"] = []
                areas[index]["summary"] = "CLI output now has a smoke check."
            }
            json["areas"] = areas
        }
        #expect(await controller.importReport(missingCitation) { true })
        let missing = try #require(controller.comparison)
        let missingFinding = try #require(missing.findings.first)
        #expect(missingFinding.status == .unknown)
        #expect(controller.resolutionReview(for: missingFinding, in: missing.scope) == nil)

        try FileManager.default.createDirectory(
            at: fixture.gitFixture.repository.appending(path: "nested"),
            withIntermediateDirectories: false)
        let changed = try #require(await controller.prepare("nested") { true })
        #expect(controller.activate(changed))
        #expect(
            await controller.importReport(
                try fixture.response(changed) { json in
                    json["scope"] = "nested"
                    json["findings"] = []
                }
            ) { true })
        #expect(controller.comparison?.findings.isEmpty == true)
        #expect(controller.history.scopes.first { $0.name == "." }?.findings.first?.status == .new)

        let clone = try fixture.clone("other")
        controller.select(clone)
        #expect(controller.previousScope == nil)
        #expect(controller.history.scopes.isEmpty)
        controller.select(fixture.checkout)
        #expect(controller.history.scopes.first { $0.name == "." }?.findings.first?.status == .new)
        controller.clearHistory { true }
        #expect(controller.history.scopes.isEmpty)
    }

    @Test func coalescesMissedRemindersUntilAcknowledgedAndKeepsProfilesSeparate() throws {
        let fixture = try AuditFixture()
        let clone = try fixture.clone("profile")
        var time = Date(timeIntervalSince1970: 1_234)
        let controller = ProjectHealthController(git: fixture.git, clock: { time })
        controller.select(fixture.checkout)
        #expect(controller.history.cadence == nil)
        controller.setCadence(.weekly) { true }
        let scheduled = try #require(controller.history.nextReminder)
        #expect(scheduled == time.addingTimeInterval(7 * 86_400))
        time += 40 * 86_400
        controller.refreshHistory()
        #expect(controller.reminderDue)
        #expect(controller.history.nextReminder == nil)
        controller.select(clone)
        #expect(!controller.reminderDue)
        #expect(controller.history.cadence == nil)
        let restarted = ProjectHealthController(git: fixture.git, clock: { time })
        restarted.select(fixture.checkout)
        restarted.refreshHistory()
        #expect(restarted.reminderDue)
        restarted.snooze { true }
        #expect(!restarted.reminderDue)
        #expect(restarted.history.nextReminder == time.addingTimeInterval(86_400))
        restarted.refreshHistory()
        #expect(!restarted.reminderDue)
        time += 86_400
        restarted.refreshHistory()
        #expect(restarted.reminderDue)
        restarted.setCadence(nil) { true }
        time += 30 * 86_400
        restarted.refreshHistory()
        #expect(!restarted.reminderDue)
        #expect(restarted.history.nextReminder == nil)
        #expect(restarted.history.lastCheck == nil)
    }

    @Test func boundsScopeHistoryAndDropsOldestScopesFirst() throws {
        let fixture = try AuditFixture()
        let request = try fixture.request()
        let store = ProjectHealthHistory(workspace: fixture.git.store)
        let (record, _) = try store.update(fixture.checkout) { record in
            for index in 0..<35 {
                let time = Date(timeIntervalSince1970: Double(index))
                let other = ProjectAuditRequest(scope: "scope-\(index)", checkout: request.checkout)
                var scope = ProjectHealthHistory.Scope(other, now: time)
                let evidence = ProjectHealthHistory.Evidence(
                    date: time, revision: request.checkout.revision,
                    citations: [.init(path: "README.md", line: 1)])
                scope.findings = [.init(id: "tests.missing-check", area: .tests, status: .new, latest: evidence)]
                scope.lastFullAudit = time
                record.retain(scope)
            }
        }
        #expect(record.scopes.count == ProjectHealthHistory.scopeLimit)
        #expect(record.scopes.first?.name == "scope-34")
        #expect(record.scopes.last?.name == "scope-5")
        #expect(try store.load(fixture.checkout).scopes.count == ProjectHealthHistory.scopeLimit)

        let (byteBounded, _) = try store.update(fixture.checkout) { record in
            for index in record.scopes.indices {
                let date = record.scopes[index].updated
                let citations = (0..<4).map {
                    ProjectAudit.Evidence(path: String(repeating: "a", count: 240) + "/file", line: $0 + 1)
                }
                let evidence = ProjectHealthHistory.Evidence(
                    date: date, revision: request.checkout.revision, citations: citations)
                record.scopes[index].findings = (0..<ProjectHealthHistory.findingLimit).map {
                    .init(id: "tests.missing-\($0)", area: .tests, status: .new, latest: evidence)
                }
            }
        }
        #expect(byteBounded.scopes.count < ProjectHealthHistory.scopeLimit)
        #expect(byteBounded.scopes.first?.name == "scope-34")
        let directory = try #require(try fixture.git.store.directory("ProjectHealth History-v1", create: false))
        let filename = try #require(try directory.names(limit: 2).first)
        let bytes = try #require(try directory.read(filename, limit: ProjectHealthHistory.byteLimit))
        #expect(bytes.count <= ProjectHealthHistory.byteLimit)
        #expect(try store.load(fixture.checkout).scopes.count == byteBounded.scopes.count)
    }
}
