import Foundation
import Testing

@testable import AgentWorkspace

// The contract's own fixtures, copied unmodified. See Fixtures/PhaseContract/README.md.
struct PhaseContractFixture {
    struct Manifest: Decodable {
        struct Schema: Decodable {
            let path: String
            let sha256: String
        }

        struct Case: Decodable {
            let id: String
            let result: String?
            let valid: Bool
            let reason: String?
        }

        let contractVersion: Int
        let schemas: [Schema]
        let cases: [Case]
    }

    static let root = Bundle.module.resourceURL!.appendingPathComponent("PhaseContract")
    static let fixtures = root.appendingPathComponent("orchestrate/fixtures/external-v1")
    static let manifest = Result {
        try JSONDecoder().decode(
            Manifest.self, from: Data(contentsOf: fixtures.appendingPathComponent("manifest.json")))
    }

    static func payload(_ path: String) throws -> AgentRunResult.Payload {
        .init(try Data(contentsOf: fixtures.appendingPathComponent(path)))
    }

    static func files(in folder: URL) throws -> Set<String> {
        let paths = try FileManager.default.subpathsOfDirectory(atPath: folder.path)
        return Set(
            paths.filter {
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(
                    atPath: folder.appendingPathComponent($0).path, isDirectory: &isDirectory)
                    && !isDirectory.boolValue && !$0.hasSuffix(".DS_Store")
            })
    }
}

struct PhaseContractTests {
    private typealias Fixture = PhaseContractFixture

    // What this app must reject by shape. Every other reason needs the assignment or the checkout.
    private static let rejected: [String: (reason: String, kind: PhaseResultProblem.Kind, at: String)] = [
        "missing-result": ("missing_result", .missing, "result"),
        "malformed-json": ("malformed_json", .malformed, "result"),
        "unsupported-version": ("unsupported_version", .unsupportedVersion, "result.version"),
        "unknown-field": ("schema_violation", .schemaViolation, "result.definition.estimate"),
        "missing-field": ("schema_violation", .schemaViolation, "result.status"),
        "empty-id": ("schema_violation", .schemaViolation, "result.decisions[0].id"),
        "finding-without-anchor": ("schema_violation", .schemaViolation, "result.review.findings[0].anchors"),
    ]
    private static let assignmentReasons: Set = ["invalid_assignment", "missing_approval"]
    private static let laterReasons: Set = [
        "identity_mismatch", "input_mismatch", "input_changed", "status_inconsistent", "duplicate_id",
        "acceptance_mismatch", "unsafe_path", "changed_paths_mismatch", "path_out_of_scope", "evidence_missing",
        "evidence_zero_match", "evidence_not_passed", "evidence_stale", "finding_unaccounted",
        "dispute_without_evidence", "verdict_inconsistent", "reviewer_role_insufficient",
    ]
    // Invalid under the contract, but only the later comparison with the assignment and checkout can tell.
    private static let conformingButInvalid: Set = [
        "completed-without-payload", "wrong-attempt", "wrong-input", "duplicate-acceptance-id",
        "acceptance-reworded", "unsafe-path", "plan-without-result-ids", "changed-paths-mismatch",
        "path-out-of-scope", "evidence-stale", "evidence-zero-match", "evidence-missing", "evidence-not-passed",
        "evidence-missing-without-assigned-result-id", "manual-evidence-without-artifact",
        "dispute-without-anchor", "reviewer-role-insufficient", "verdict-inconsistent",
        "input-changed-during-review", "finding-unaccounted", "new-finding-not-open",
    ]

    @Test(arguments: try PhaseContractFixture.manifest.get().cases.map(\.id))
    func checksOnlyTheShapeOfEachGoldenResult(id: String) throws {
        let golden = try #require(try Fixture.manifest.get().cases.first { $0.id == id })
        guard let path = golden.result else {
            // The runner must reject these assignments before it launches anything.
            #expect(Self.assignmentReasons.contains(try #require(golden.reason)))
            return
        }
        let contract = try PhaseContract.load()
        let payload = try Fixture.payload(path)
        if let expected = Self.rejected[id] {
            #expect(golden.reason == expected.reason)
            let problem = #expect(throws: PhaseResultProblem.self) { try contract.check(payload) }
            #expect(problem?.kind == expected.kind)
            #expect(problem?.at == expected.at)
        } else {
            #expect(golden.valid ? golden.reason == nil : Self.laterReasons.contains(golden.reason ?? ""))
            #expect(try contract.check(payload).payload == payload)
        }
    }

    @Test func accountsForEveryGoldenCase() throws {
        let cases = try Fixture.manifest.get().cases
        #expect(cases.count == 44)
        #expect(Set(cases.map(\.id)).count == 44)
        #expect(cases.count { $0.result == nil } == 5)
        #expect(Set(cases.filter { Self.rejected[$0.id] != nil }.map(\.id)).count == 7)
        #expect(cases.count { $0.valid } == 11)
        #expect(Self.conformingButInvalid.count == 21)
        let known = Self.assignmentReasons.union(Self.laterReasons).union(Self.rejected.values.map(\.reason))
        #expect(Set(cases.compactMap(\.reason)).isSubset(of: known))
    }

    @Test func schemaConformanceIsNotAcceptance() throws {
        let cases = try Fixture.manifest.get().cases
        let conforming = cases.filter { !$0.valid && $0.result != nil && Self.rejected[$0.id] == nil }
        #expect(Set(conforming.map(\.id)) == Self.conformingButInvalid)
        let contract = try PhaseContract.load()
        for golden in conforming {
            let payload = try Fixture.payload(try #require(golden.result))
            #expect(throws: Never.self, "\(golden.id)") { try contract.check(payload) }
        }
    }

    @Test(
        arguments: [
            ("1.0", nil), ("true", .schemaViolation), ("2", .unsupportedVersion), ("-1", .unsupportedVersion),
            ("2.5", .schemaViolation), (#""1""#, .schemaViolation), ("null", .schemaViolation),
            ("1e999", .malformed), ("1e300", .unsupportedVersion),
        ] as [(String, PhaseResultProblem.Kind?)])
    func checksTheVersionBeforeTheSchema(version: String, expected: PhaseResultProblem.Kind?) throws {
        // The unknown field shows which check came first.
        let valid = String(decoding: try Fixture.payload("plan/completed.result.json").data, as: UTF8.self)
        let extra = expected == .unsupportedVersion ? #","extra":1"# : ""
        let text = valid.replacingOccurrences(of: #""version": 1"#, with: #""version": \#(version)\#(extra)"#)
        #expect(text != valid)
        let contract = try PhaseContract.load()
        do throws(PhaseResultProblem) {
            _ = try contract.check(.init(Data(text.utf8)))
            #expect(expected == nil)
        } catch {
            #expect(error.kind == expected)
            #expect(error.at == (expected == .malformed ? "result" : "result.version"))
        }
    }

    @Test func neverRepairsAResult() throws {
        let contract = try PhaseContract.load()
        let valid = String(decoding: try Fixture.payload("plan/completed.result.json").data, as: UTF8.self)
        let duplicated = valid.replacingOccurrences(of: #""version": 1,"#, with: #""version": 1, "version": 1,"#)
        for text in ["```json\n\(valid)\n```", "Here is the result.\n\(valid)", valid + "\nDone.", duplicated] {
            let problem = #expect(throws: PhaseResultProblem.self) { try contract.check(.init(Data(text.utf8))) }
            #expect(problem?.kind == .malformed)
        }
    }

    // MARK: The bundled files

    @Test func loadsThePinnedContract() throws {
        let contract = try PhaseContract.load()
        #expect(contract.skill.source == "perrness/skills@\(PhaseContract.revision)/orchestrate")
        #expect(contract.skill.sha256 == "ecfe1e38c77d9620df36c400e34f8fde030c15e5e304e98c9a85740b11fbec12")
        #expect(
            WorkflowText.hash(contract.resultSchema)
                == "4cd5a539ad414a31b7cd7880933fe868ba0ff3e7ddb98d4f8a2890036cc4938b")
    }

    @Test func refusesChangedOrMissingFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = try #require(Assets.bundle.resourceURL).appendingPathComponent("PhaseContract/orchestrate")
        try FileManager.default.copyItem(at: source, to: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(throws: Never.self) { try PhaseContract.load(from: folder) }

        for (path, text) in [
            ("SKILL.md", "\n"), ("references/external-phase-v1.md", " "),
            ("schemas/external-result-v1.schema.json", "\n"),
            ("fixtures/external-v1/plan/completed.result.json", " "),
        ] {
            let file = folder.appendingPathComponent(path)
            let original = try Data(contentsOf: file)
            try (original + Data(text.utf8)).write(to: file)
            #expect(throws: WorkflowError.self, "\(path)") { try PhaseContract.load(from: folder) }
            try FileManager.default.removeItem(at: file)
            #expect(throws: (any Error).self, "\(path)") { try PhaseContract.load(from: folder) }
            try original.write(to: file)
        }
    }

    @Test func copiedFilesMatchTheirRecordedDigests() throws {
        let sums = try String(contentsOf: Fixture.root.appendingPathComponent("SHA256SUMS"), encoding: .utf8)
        let recorded = Dictionary(
            uniqueKeysWithValues: sums.split(separator: "\n").map { (String($0.dropFirst(66)), String($0.prefix(64))) })
        #expect(try Fixture.files(in: Fixture.root) == Set(recorded.keys).union(["README.md", "SHA256SUMS"]))
        for (path, digest) in recorded {
            let data = try Data(contentsOf: Fixture.root.appendingPathComponent(path))
            #expect(WorkflowText.hash(data) == digest, "\(path)")
        }
        let readme = try String(contentsOf: Fixture.root.appendingPathComponent("README.md"), encoding: .utf8)
        #expect(readme.contains(PhaseContract.revision))
    }

    @Test func schemasMatchTheManifestAndUseOnlySupportedRules() throws {
        let manifest = try Fixture.manifest.get()
        #expect(manifest.contractVersion == PhaseContract.version)
        #expect(manifest.schemas.count == 3)
        for schema in manifest.schemas {
            let data = try Data(contentsOf: Fixture.fixtures.appendingPathComponent(schema.path))
            #expect(WorkflowText.hash(data) == schema.sha256, "\(schema.path)")
            #expect(throws: Never.self, "\(schema.path)") { try PhaseResultSchema(data) }
        }
    }

    @Test func bundlesExactlyTheContractFiles() throws {
        let bundled = try #require(Assets.bundle.resourceURL).appendingPathComponent("PhaseContract")
        let skill = try PhaseContract.load().skill
        #expect(try Fixture.files(in: bundled) == Set(skill.files.map { "orchestrate/" + $0.path }))
        // SKILL.md and the contract text have no copy among the fixtures. The bundle digest covers them.
        for file in skill.files where !file.path.hasSuffix(".md") {
            let copy = try Data(contentsOf: Fixture.root.appendingPathComponent("orchestrate/" + file.path))
            #expect(copy == file.data, "\(file.path)")
        }
    }

    @Test func everyLinkButTheRunnersOwnGuidesResolves() throws {
        let skill = try PhaseContract.load().skill
        let paths = Set(skill.files.map(\.path))
        var missing: Set<String> = []
        for file in skill.files where file.path.hasSuffix(".md") {
            let text = String(decoding: file.data, as: UTF8.self)
            let folder = URL(fileURLWithPath: "/" + file.path).deletingLastPathComponent()
            for link in text.matches(of: /\]\(([^)\s#]+)(?:#[^)\s]*)?\)/) where !link.1.contains("://") {
                let path = String(folder.appendingPathComponent(String(link.1)).standardizedFileURL.path.dropFirst())
                if !paths.contains(path) { missing.insert(path) }
            }
        }
        #expect(missing == ["references/coordination.md", "references/external-runner-guide.md"])
    }
}
