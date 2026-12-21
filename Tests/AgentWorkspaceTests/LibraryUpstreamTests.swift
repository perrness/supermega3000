import Foundation
import Testing

@testable import AgentWorkspace

struct LibraryUpstreamTests {
    private typealias Upstream = LibraryUpstream

    private func fixture(_ name: String) throws -> Data {
        let url = try #require(
            Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "LibraryUpstream"))
        return try Data(contentsOf: url)
    }

    private func before() throws -> (Upstream.ImportedReport, Upstream.CheckoutPins) {
        let report = try Upstream.ImportedReport(data: fixture("before-report"))
        let head = try #require(report.report.localSha)
        return (
            report, try Upstream.CheckoutPins(head: head, branch: "proposal", manifestData: fixture("before-manifest"))
        )
    }

    @Test func producerDiscoveryAndPartialReportRemainInspectable() throws {
        let report = try Upstream.ImportedReport(data: fixture("report-v1.example"))
        let discovery = try #require(report.report.sources.first?.newSkills.first)
        #expect(discovery.path == "skills/decision-record")
        #expect(report.report.sources.last?.errors == ["local bare Git repository was not supplied"])
        #expect(report.report.partial)
        #expect(report.status(pins: nil) == .unavailable)
        #expect(report.report.mappings.first?.variant == true)
    }

    @Test func proposalComparisonAndDecisionsPreserveOtherProducerFields() throws {
        let (report, pins) = try before()
        let previewData = try fixture("preview")
        let preview = try Upstream.ImportedPreview(data: previewData, report: report.report)
        #expect(report.status(pins: pins) == .current)
        #expect(preview.matches(pins))
        let grill = try #require(preview.preview.mappings.first)
        let conflict = try #require(grill.directories.first?.files.first)
        #expect(conflict.conflict)
        #expect(conflict.upstreamDiff.contains("+Ask many questions and run git commit."))
        #expect(conflict.localDiff.contains("+Ask one question and wait for the answer."))
        #expect(grill.directories.last?.files.last?.path == "scripts/helper.sh")
        #expect(grill.directories.last?.files.last?.warnings.contains("file writes") == true)
        #expect(grill.decisions == [.adapt, .skip, .deferReview])
        #expect(preview.preview.mappings.last?.decisions == [.take, .adapt, .skip, .deferReview])

        let data = try preview.handoff(
            selecting: "copy", decision: .take, rationale: "Clarify the instruction.", edits: [:],
            report: report, pins: pins)
        var expected = try #require(JSONSerialization.jsonObject(with: previewData) as? [String: Any])
        var mappings = try #require(expected["mappings"] as? [[String: Any]])
        mappings[1]["decision"] = "take"
        mappings[1]["rationale"] = "Clarify the instruction."
        expected["mappings"] = mappings
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(NSDictionary(dictionary: object).isEqual(to: expected))
        let imported = try Upstream.ImportedPreview(data: data, report: report.report)
        #expect(!imported.isFresh)
        #expect(throws: WorkflowError.self) {
            try imported.handoff(
                selecting: "grill", decision: .skip, rationale: "Unreviewed other decision",
                edits: [:], report: report, pins: pins)
        }
        let adapted = try preview.handoff(
            selecting: "grill", decision: .adapt, rationale: "Keep the local interview behavior.",
            edits: ["references/review.md": .write], report: report, pins: pins)
        let decisions = try Upstream.ImportedPreview(data: adapted, report: report.report).preview.mappings
        #expect(decisions.first?.edits == ["references/review.md": .write])
        #expect(decisions.last?.decision == .deferReview)
        let skipped = try preview.handoff(
            selecting: "grill", decision: .skip, rationale: "Keep the local variant.",
            edits: [:], report: report, pins: pins)
        #expect(
            try Upstream.ImportedPreview(data: skipped, report: report.report).preview.mappings.first?.decision == .skip
        )
        #expect(throws: WorkflowError.self) {
            try preview.handoff(
                selecting: "grill", decision: .adapt, rationale: "Bad path", edits: ["../SKILL.md": .write],
                report: report, pins: pins)
        }
        #expect(throws: WorkflowError.self) {
            try preview.handoff(
                selecting: "grill", decision: .take, rationale: "Unsafe take", edits: [:],
                report: report, pins: pins)
        }
        #expect(throws: WorkflowError.self) {
            try preview.handoff(
                selecting: "copy", decision: .skip, rationale: " ", edits: [:], report: report, pins: pins)
        }
        if let output = ProcessInfo.processInfo.environment["LIBRARY_UPSTREAM_FIXTURE_EXPORT"] {
            try data.write(to: URL(fileURLWithPath: output), options: .withoutOverwriting)
        }
    }

    @Test func obsoleteReportAndPreviewAreReadOnlyAfterProducerUpdate() throws {
        let (before, oldPins) = try before()
        let after = try Upstream.ImportedReport(data: fixture("after-report"))
        let pins = try Upstream.CheckoutPins(
            head: #require(after.report.localSha), branch: "proposal",
            manifestData: fixture("after-manifest"))
        let preview = try Upstream.ImportedPreview(data: fixture("preview"), report: before.report)
        #expect(before.status(pins: pins) == .stale)
        #expect(!preview.matches(pins))
        #expect(
            !preview.matches(
                Upstream.CheckoutPins(head: oldPins.head, branch: "other", manifestData: oldPins.manifestData)))
        #expect(
            !preview.matches(
                Upstream.CheckoutPins(
                    head: oldPins.head, branch: oldPins.branch,
                    manifestData: oldPins.manifestData + Data([10]))))
        #expect(after.status(pins: pins) == .current)
        #expect(after.report.mappings.filter(\.reviewed).map(\.id) == ["copy"])
        #expect(after.report.mappings.first?.status == "changed")
        #expect(throws: WorkflowError.self) {
            try Upstream.ImportedPreview(data: fixture("preview"), report: after.report)
        }
        #expect(throws: WorkflowError.self) {
            try preview.handoff(
                selecting: "copy", decision: .take, rationale: "Stale", edits: [:], report: before, pins: pins)
        }
    }

    @Test func allDeferredPreviewCannotExportAHandoff() throws {
        let (report, pins) = try before()
        let preview = try Upstream.ImportedPreview(data: fixture("preview"), report: report.report)
        #expect(preview.isFresh)
        #expect(throws: WorkflowError("Defer leaves the mapping pending. Choose Take, Adapt or Skip to export.")) {
            try preview.handoff(
                selecting: "copy", decision: .deferReview, rationale: "", edits: [:],
                report: report, pins: pins)
        }
    }

    @Test func rejectsIncompleteOrMismatchedComparisonFiles() throws {
        let (report, _) = try before()
        let preview = try fixture("preview")
        let object = try #require(JSONSerialization.jsonObject(with: preview) as? [String: Any])
        let mappings = try #require(object["mappings"] as? [[String: Any]])
        let directories = try #require(mappings.first?["directories"] as? [[String: Any]])
        let supporting = try #require(directories.last?["files"] as? [[String: Any]])
        let local = try #require(directories.first?["files"] as? [[String: Any]])
        #expect(supporting.last?["path"] as? String == "scripts/helper.sh")

        func changedPreview(directory index: Int, files: [[String: Any]]) throws -> Data {
            var object = object
            var mappings = mappings
            var directories = directories
            directories[index]["files"] = files
            mappings[0]["directories"] = directories
            object["mappings"] = mappings
            return try JSONSerialization.data(withJSONObject: object)
        }

        let missingScript = try changedPreview(directory: 1, files: Array(supporting.dropLast()))
        #expect(throws: WorkflowError.self) {
            try Upstream.ImportedPreview(data: missingScript, report: report.report)
        }
        var wrongLocal = local
        wrongLocal[0]["local"] = ["100755", "336d5d7138f6f0370a2d89be8e33ca5cd70e8570"]
        let wrongMode = try changedPreview(directory: 0, files: wrongLocal)
        #expect(throws: WorkflowError.self) {
            try Upstream.ImportedPreview(data: wrongMode, report: report.report)
        }
        let json = String(decoding: preview, as: UTF8.self)
        let wrongObject = Data(
            json.replacingOccurrences(
                of: "29b6115bceaf937ac67d16bf7a8ce0c17bd42909",
                with: String(repeating: "0", count: 40)
            ).utf8)
        #expect(throws: WorkflowError.self) {
            try Upstream.ImportedPreview(data: wrongObject, report: report.report)
        }
    }

    @Test func guidesPersonalReviewedSkippedAndUnavailableMappingsWithoutPreviewImport() throws {
        let after = try Upstream.ImportedReport(data: fixture("after-report")).report
        let mappings = Dictionary(uniqueKeysWithValues: after.mappings.map { ($0.id, $0.comparison) })
        #expect(mappings["grill"] == .previewable)
        #expect(mappings["copy"] == .reviewed)
        #expect(mappings["personal"] == .personal)

        let before = try fixture("before-report")
        var object = try #require(JSONSerialization.jsonObject(with: before) as? [String: Any])
        var beforeMappings = try #require(object["mappings"] as? [[String: Any]])
        beforeMappings[0]["skippedSha"] = beforeMappings[0]["newSha"]
        beforeMappings[0]["directories"] = []
        beforeMappings[0]["status"] = "skipped"
        object["mappings"] = beforeMappings
        let skipped = try Upstream.ImportedReport(data: JSONSerialization.data(withJSONObject: object)).report
        #expect(skipped.mappings.first?.comparison == .skipped)

        var sources = try #require(object["sources"] as? [[String: Any]])
        sources[0]["newSha"] = NSNull()
        sources[0]["diffUrl"] = NSNull()
        object["sources"] = sources
        for index in [0, 1] {
            beforeMappings[index]["newSha"] = NSNull()
            beforeMappings[index]["diffUrl"] = NSNull()
            beforeMappings[index]["skippedSha"] = NSNull()
            beforeMappings[index]["directories"] = []
            beforeMappings[index]["status"] = "error"
        }
        object["mappings"] = beforeMappings
        let unavailable = try Upstream.ImportedReport(data: JSONSerialization.data(withJSONObject: object)).report
        #expect(unavailable.mappings.first?.comparison == .unavailable)
    }

    @Test func rejectsForgedPathsLinksIdentitiesVersionsAndDuplicateDecisionFields() throws {
        let (report, pins) = try before()
        let json = String(decoding: try fixture("before-report"), as: UTF8.self)
        for (original, replacement) in [
            ("\"version\": 1", "\"version\": 2"),
            ("\"path\": \"scripts/helper.sh\"", "\"path\": \"../helper.sh\""),
            ("\"localDestination\": \"grill\"", "\"localDestination\": \"/tmp/grill\""),
            ("\"path\": \"SKILL.md\"", "\"path\": \".GIT/config\""),
            ("https://github.com/test/fixture/compare/", "https://github.com/other/fixture/compare/"),
        ] {
            #expect(throws: WorkflowError.self) {
                try Upstream.ImportedReport(data: Data(json.replacingOccurrences(of: original, with: replacement).utf8))
            }
        }
        let wrongIdentity = try Upstream.ImportedReport(
            data: Data(
                json.replacingOccurrences(
                    of: "https://github.com/test/fixture", with: "https://github.com/other/fixture"
                ).utf8))
        #expect(wrongIdentity.status(pins: pins) == .mismatched)
        let preview = String(decoding: try fixture("preview"), as: UTF8.self)
        #expect(throws: WorkflowError.self) {
            try Upstream.ImportedPreview(data: #require(preview.data(using: .utf16)), report: report.report)
        }
        #expect(throws: WorkflowError.self) {
            try Upstream.ImportedPreview(data: Data(preview.utf8) + Data([0]), report: report.report)
        }
        for (original, replacement) in [
            ("\"decision\": \"defer\"", #""decision": "defer", "\u0064ecision": "skip""#),
            ("\"destination\": \"grill\"", "\"destination\": \"../grill\""),
            ("https://github.com/test/fixture", "https://github.com/other/fixture"),
        ] {
            #expect(throws: WorkflowError.self) {
                try Upstream.ImportedPreview(
                    data: Data(preview.replacingOccurrences(of: original, with: replacement).utf8),
                    report: report.report)
            }
        }
        #expect(throws: WorkflowError.self) {
            try Upstream.ImportedReport(data: Data(repeating: 0, count: Upstream.reportLimit + 1))
        }
    }

    @Test func unavailableSkillsSourceAllowsOnlyInspectionAndAnEditablePrompt() throws {
        let (report, _) = try before()
        let preview = try Upstream.ImportedPreview(data: fixture("preview"), report: report.report)
        #expect(report.status(pins: nil) == .unavailable)
        #expect(!preview.matches(nil))
        let mapping = try #require(report.report.mappings.first)
        let prompt = try #require(Upstream.adaptationPrompt(mapping: mapping, report: report.report))
        #expect(prompt.contains("Mapping ID: grill"))
        #expect(prompt.contains("OVERLAY/grill/"))
        #expect(!prompt.contains("Ask many questions"))
        #expect(!prompt.contains("/Users/"))
        #expect(throws: WorkflowError.self) {
            try preview.handoff(
                selecting: "copy", decision: .take, rationale: "Unavailable", edits: [:],
                report: report, pins: nil)
        }
    }

    @Test func readsCommittedManifestAndExportsOnlyToNewFilesOutsideCheckouts() throws {
        let temporary = URL(fileURLWithPath: "/private/tmp/aw-upstream-\(UUID())", isDirectory: true)
        let skills = temporary.appending(path: "skills")
        let upstream = skills.appending(path: "upstream")
        try FileManager.default.createDirectory(at: upstream, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let manifest = upstream.appending(path: "manifest.json")
        let initial = try fixture("before-manifest")
        try initial.write(to: manifest)

        func git(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.currentDirectoryURL = skills
            process.environment = [
                "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
            ]
            process.arguments = ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.com"] + arguments
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        try git(["init", "--initial-branch=proposal", "--quiet"])
        try git(["add", "upstream/manifest.json"])
        try git(["commit", "--quiet", "-m", "Initial fixture"])
        let checkout = try LibraryCatalog.trustedSource(at: skills)
        let pins = try Upstream.CheckoutPins(checkout)
        #expect(pins.branch == "proposal")
        #expect(pins.manifestData == initial)
        try fixture("after-manifest").write(to: manifest)
        #expect(throws: WorkflowError.self) { try Upstream.CheckoutPins(checkout) }

        let data = Data("{}".utf8)
        let handoff = temporary.appending(path: "handoff.json")
        try Upstream.export(data, to: handoff, outside: [skills.path])
        #expect(try Data(contentsOf: handoff) == data)
        #expect(throws: WorkflowError.self) { try Upstream.export(data, to: handoff, outside: [skills.path]) }
        #expect(throws: WorkflowError.self) {
            try Upstream.export(data, to: upstream.appending(path: "handoff.json"), outside: [])
        }
        #expect(!FileManager.default.fileExists(atPath: upstream.appending(path: "handoff.json").path))
    }

    @Test func importsWeeklyArchiveAndRejectsUnexpectedEntriesAndLinks() throws {
        let temporary = URL(fileURLWithPath: "/private/tmp/aw-upstream-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let file = temporary.appending(path: "report.json")
        let summary = temporary.appending(path: "summary.md")
        try fixture("report-v1.example").write(to: file)
        try Data("A weekly summary".utf8).write(to: summary)

        func zip(_ name: String, _ arguments: [String]) throws -> URL {
            let archive = temporary.appending(path: name + ".zip")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            process.currentDirectoryURL = temporary
            process.arguments = ["-q", archive.lastPathComponent] + arguments
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
            return archive
        }

        let archive = try zip("weekly", ["report.json", "summary.md"])
        let report = try Upstream.ImportedReport(url: archive)
        #expect(report.report.sources.first?.newSkills.count == 1)
        #expect(report.modified != nil)
        let unexpected = try zip("unexpected", ["report.json", "summary.md", "weekly.zip"])
        #expect(throws: WorkflowError.self) { try Upstream.ImportedReport(url: unexpected) }

        let link = temporary.appending(path: "linked.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(throws: WorkflowError.self) { try Upstream.ImportedReport(url: link) }
        try FileManager.default.removeItem(at: summary)
        try FileManager.default.createSymbolicLink(at: summary, withDestinationURL: file)
        let archiveLink = try zip("link", ["-y", "report.json", "summary.md"])
        #expect(throws: WorkflowError.self) { try Upstream.ImportedReport(url: archiveLink) }
    }
}
