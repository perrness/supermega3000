import CryptoKit
import Darwin
import Foundation
import Testing
import os

@testable import AgentWorkspace

// Runs a scripted `codex` that sources its prompt, so each prompt is also the scenario.
private struct CodexFixture {
    let git: GitFixture
    let store: WorkspaceStore
    let checkout: LibraryCheckout
    let log: URL
    let codexHome: URL
    var runner: CodexRunner

    init(version: String = "0.180.0") throws {
        git = try GitFixture()
        try FileManager.default.createDirectory(at: git.support, withIntermediateDirectories: false)
        store = WorkspaceStore(location: git.support.appendingPathComponent("Agent Workspace"))
        let repository = try LocalRepository(path: git.repository.path)
        checkout = LibraryCheckout(
            try #require(ReviewContext(task: WorkspaceTask(repository: repository), repository: repository).checkout))
        let bin = git.root.appendingPathComponent("bin")
        log = git.root.appendingPathComponent("log")
        codexHome = git.root.appendingPathComponent("codex-home")
        for folder in [bin, log, codexHome] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        // macOS checks each new script on its first run, which delays every suite. All fixtures share one file.
        let script = try #require(Bundle.module.url(forResource: "codex", withExtension: nil, subdirectory: "Codex"))
        try FileManager.default.createSymbolicLink(
            at: bin.appendingPathComponent("codex"), withDestinationURL: script)
        try Data(version.utf8).write(to: log.appendingPathComponent("version"))
        runner = CodexRunner(environment: [
            "HOME": git.root.path, "CODEX_HOME": codexHome.path, "PATH": "relative:\(bin.path):/usr/bin:/bin",
            "LANG": "en_US.UTF-8", "LC_CTYPE": "UTF-8", "USER": "someone",
            "HTTPS_PROXY": "http://user:proxy-secret@127.0.0.1:9", "OPENAI_API_KEY": "withheld",
            "CODEX_THREAD_ID": "withheld", "GIT_DIR": "withheld",
        ])
    }

    func request(
        _ prompt: String, stage: String = "review", attempt: UUID = UUID(), provider: Program = .codex,
        model: String = "m1", effort: String = "high", access: AgentRunRequest.Access = .readOnly,
        skill: SkillSnapshot? = nil, supporting: [SkillSnapshot] = [], schema: Data? = nil, timeout: TimeInterval = 30,
        checkout: LibraryCheckout? = nil
    ) throws -> AgentRunRequest {
        let role = try AgentRole(
            toml: "name = 'reviewer'\ndescription = 'd'\ndeveloper_instructions = \"a \\\"b\\\"\\n/c \\u007F\"")
        return AgentRunRequest(
            id: .init(run: UUID(), stage: stage, attempt: attempt), checkout: checkout ?? self.checkout, role: role,
            skill: skill, supporting: supporting, prompt: prompt,
            provider: provider, model: model, effort: effort, access: access, outputSchema: schema, timeout: timeout,
            store: store)
    }

    func run(_ request: AgentRunRequest) async -> (result: AgentRunResult, events: [AgentRunEvent]) {
        let events = OSAllocatedUnfairLock(initialState: [AgentRunEvent]())
        let result = await runner.run(request) { event in events.withLock { $0.append(event) } }
        return (result, events.withLock { $0 })
    }

    func run(_ prompt: String) async throws -> (result: AgentRunResult, events: [AgentRunEvent]) {
        await run(try request(prompt))
    }

    func logged(_ name: String) throws -> Data { try Data(contentsOf: log.appendingPathComponent(name)) }

    func logs(_ name: String) -> Bool { FileManager.default.fileExists(atPath: log.appendingPathComponent(name).path) }

    func arguments() throws -> [String] {
        try logged("argv").split(separator: 0, omittingEmptySubsequences: false).dropLast()
            .map { String(decoding: $0, as: UTF8.self) }
    }

    func childEnvironment() throws -> [String: String] {
        let lines = String(decoding: try logged("env"), as: UTF8.self).split(separator: "\n")
        return Dictionary(
            uniqueKeysWithValues: lines.map { line in
                let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                return (String(parts[0]), String(parts[1]))
            })
    }

    func reservationIsFree() throws -> Bool {
        let reservation = try CheckoutReservation.acquire(checkout.path, identity: checkout.directory)
        reservation?.release()
        return reservation != nil
    }

    // Several preflight processes run first, which can take a while when the suites run in parallel.
    func wait(for name: String) async throws {
        for _ in 0..<3000 where !logs(name) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(logs(name), "The scripted agent didn’t create \(name)")
    }
}

extension AgentRunResult {
    fileprivate var failure: Failure? {
        if case .failed(let failure) = outcome { return failure }
        return nil
    }

    fileprivate var payload: Payload? {
        if case .finished(let payload) = outcome { return payload }
        return nil
    }
}

struct CodexRunnerTests {
    @Test func readOnlyRunReturnsTheExactPayloadAndRecordsItsInputs() async throws {
        let fixture = try CodexFixture()
        let answer = "caf\u{E9} 'q' /x"
        let prompt = "start; finish \"\(answer)\"; exit 0\n$(touch x) `touch y` \"quote' \\ \r\n\ttail\u{E9}\n\n"
        let request = try fixture.request(prompt, schema: nil)
        let (result, events) = await fixture.run(request)

        let payload = try #require(result.payload, "\(result.outcome)")
        #expect(payload.data == Data(answer.utf8))
        #expect(payload.sha256 == SHA256.hash(data: Data(answer.utf8)).map { String(format: "%02x", $0) }.joined())
        #expect(result.id == request.id)
        #expect(result.processStarted)
        #expect(result.exitCode == 0)
        let session = try #require(result.session)
        #expect(session.hasPrefix("01a2adde-1544-72e1-8235-"))
        #expect(result.cleanup == .complete)
        #expect(result.gaps.isEmpty)
        #expect(result.lastMessage == answer)

        #expect(events.map(\.sequence) == Array(1...events.count))
        #expect(events.allSatisfy { $0.id == request.id })
        let kinds = events.map(\.kind)
        guard case .prepared(let configuration) = kinds.first, case .launched(let pid, let startedAt) = kinds[1] else {
            Issue.record("Unexpected first events \(kinds)")
            return
        }
        #expect(configuration.version == "0.180.0")
        #expect(configuration.directory == fixture.checkout.path)
        #expect("\(pid)\n" == String(decoding: try fixture.logged("pid"), as: UTF8.self))
        #expect(abs(startedAt.timeIntervalSinceNow) < 60)
        // The session record can be confirmed at any point after the turn starts.
        #expect(events.filter { $0.kind == .settingsConfirmed }.map(\.source) == [.providerRecord])
        #expect(
            kinds.dropFirst(2).filter { $0 != .settingsConfirmed } == [
                .session(id: session), .turnStarted,
                .activity(activity: .init(item: "i", kind: .message, phase: .completed, text: answer)),
                .turnEnded(problem: nil),
            ])

        // Written before launch.
        let files = String(decoding: try fixture.logged("files"), as: UTF8.self).split(separator: "\n")
        #expect(files == ["payload", "prompt.md", "request.json"])
        #expect(try fixture.logged("stdin") == Data(prompt.utf8))
        #expect(!FileManager.default.fileExists(atPath: fixture.checkout.path + "/x"))

        let folder = try request.output.path
        #expect(
            Set(result.artifacts)
                == Set(
                    ["request.json", "prompt.md", "events.jsonl", "stderr.log", "payload", "result.json"]
                        .map { folder + "/" + $0 }))
        for path in result.artifacts {
            let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
            #expect(mode == 0o600, "\(path)")
        }
        let log = try Data(contentsOf: URL(fileURLWithPath: folder + "/events.jsonl"))
        #expect(log.split(separator: 10).count == events.count)
        #expect(try fixture.reservationIsFree())
    }

    @Test(arguments: [AgentRunRequest.Access.readOnly, .workspaceWrite])
    func launchesWithExplicitSettingsAndAnAllowlistedEnvironment(access: AgentRunRequest.Access) async throws {
        let fixture = try CodexFixture()
        let request = try fixture.request("start; finish '{}'", access: access, schema: Data("{}".utf8))
        let (result, _) = await fixture.run(request)
        #expect(result.payload?.data == Data("{}".utf8), "\(result.outcome)")

        let environment = try fixture.childEnvironment()
        let temporary = try #require(environment["TMPDIR"])
        #expect(temporary.hasPrefix("/private/var/folders/"))
        #expect(!FileManager.default.fileExists(atPath: temporary))
        #expect(environment["PATH"] == "\(fixture.git.root.path)/bin:/usr/bin:/bin")
        #expect(environment["PWD"] == fixture.checkout.path)
        #expect(environment["CODEX_HOME"] == fixture.codexHome.path)
        // The shell adds SHLVL and _ itself.
        #expect(
            Set(environment.keys).subtracting(["SHLVL", "_", "OLDPWD"]) == [
                "HOME", "USER", "LANG", "LC_CTYPE", "PATH", "PWD", "CODEX_HOME", "TMPDIR", "HTTPS_PROXY",
            ])

        let folder = try request.output.path
        var expected = [
            "exec", "--json", "--strict-config", "--ignore-user-config", "--ignore-rules", "--disable", "apps",
            "--disable", "plugins", "--disable", "hooks", "--disable", "goals", "--no-subagents", "--no-read-memories",
            "--web-search", "disabled", "--sandbox", access.rawValue, "--model", "m1", "--effort", "high",
            "-c", "approval_policy=\"never\"", "-c", "shell_environment_policy.ignore_default_excludes=false",
            "-c", "skills.include_instructions=false",
            "-c", #"developer_instructions="a \"b\"\n/c \u007F""#,
        ]
        if access == .workspaceWrite {
            expected += [
                "-c", "sandbox_workspace_write.network_access=false",
                "-c", "sandbox_workspace_write.writable_roots=[\"\(temporary)\",\"\(folder)/evidence\"]",
                "-c", "sandbox_workspace_write.exclude_slash_tmp=true",
                "-c", "sandbox_workspace_write.exclude_tmpdir_env_var=true",
            ]
        }
        expected += ["--output-schema", folder + "/schema.json", "-o", folder + "/payload", "-"]
        #expect(try fixture.arguments() == expected)
    }

    @Test func rejectsRequestsThatCannotRunBeforeLaunch() async throws {
        let fixture = try CodexFixture()
        func check(
            _ request: AgentRunRequest, _ kind: AgentRunResult.Failure.Kind, runner: CodexRunner? = nil,
            _ location: SourceLocation = #_sourceLocation
        ) async throws {
            let result = await (runner ?? fixture.runner).run(request) { _ in }
            #expect(result.failure?.kind == kind, "\(result.outcome)", sourceLocation: location)
            #expect(!result.processStarted, sourceLocation: location)
            #expect(result.cleanup == .notStarted, sourceLocation: location)
            #expect(try fixture.reservationIsFree(), sourceLocation: location)
        }
        let prompt = "touch \"$LOG/ran\""
        for stage in ["", "../x", "a b", String(repeating: "a", count: 65)] {
            try await check(fixture.request(prompt, stage: stage), .invalidRequest)
        }
        for timeout in [0, -1, .nan, .infinity, CodexRunner.timeoutLimit + 1] {
            try await check(fixture.request(prompt, timeout: timeout), .invalidRequest)
        }
        try await check(fixture.request(""), .invalidRequest)
        try await check(fixture.request(prompt, provider: .copilot), .unsupported)
        try await check(fixture.request(prompt, model: "unknown"), .unsupported)
        try await check(fixture.request(prompt, effort: "banana"), .unsupported)
        // The catalog lists these efforts, but they can delegate or keep working.
        try await check(fixture.request(prompt, effort: "ultra"), .unsupported)
        try await check(fixture.request(prompt, effort: "persistent"), .unsupported)

        var missing = fixture.runner
        missing.environment["PATH"] = "/usr/bin:/bin"
        try await check(fixture.request(prompt), .missingExecutable, runner: missing)
        let reused = UUID()
        let first = await fixture.run(try fixture.request("start; finish ok", attempt: reused))
        #expect(first.result.payload != nil)
        try await check(fixture.request(prompt, attempt: reused), .invalidRequest)
        #expect(!fixture.logs("ran"))

        for version in ["0.179.9", "0.180.0-alpha.1", "nonsense"] {
            let old = try CodexFixture(version: version)
            let result = try await old.run(prompt).result
            #expect(result.failure?.kind == .unsupported)
            #expect(!result.processStarted)
        }
        let newer = try CodexFixture(version: "0.181.0-alpha.2")
        #expect(try await newer.run("start; finish ok").result.payload != nil)

        try FileManager.default.moveItem(
            at: fixture.git.repository, to: fixture.git.root.appendingPathComponent("moved"))
        let moved = await fixture.run(try fixture.request(prompt))
        #expect(moved.result.failure?.kind == .invalidRequest)
    }

    @Test func suppliesTheCapturedSkillAndDisablesInstalledOnes() async throws {
        let fixture = try CodexFixture()
        let folder = fixture.git.root.appendingPathComponent(".agents/skills/sample")
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("references"), withIntermediateDirectories: true)
        let main = folder.appendingPathComponent("SKILL.md")
        // The scripted agent sources its whole prompt, so the skill supplies the scenario.
        let instructions = "---\nname: sample\n---\nstart; finish ok; exit\nThen use $other:skill and $sample.\n"
        try Data(instructions.utf8).write(to: main)
        try Data("reference".utf8).write(to: folder.appendingPathComponent("references/a.md"))
        let library = LibraryCatalog(home: fixture.git.root.path, environment: [:])
        let entry = try #require(library.scan(checkout: nil).entries.first { $0.isSkill })
        let skill = try LibraryCatalog.snapshot(entry)
        try Data("edited".utf8).write(to: main)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("references"))

        let request = try fixture.request("Costs $5, uses $HOME and $$. Not \\$ alone.", skill: skill)
        let (result, _) = await fixture.run(request)
        #expect(result.payload != nil, "\(result.outcome)")
        let prompt = String(decoding: try fixture.logged("stdin"), as: UTF8.self)
        let output = try request.output.path
        #expect(prompt.contains("BEGIN SKILL \(skill.sha256) -----\n\(instructions)\n-----"))
        #expect(prompt.contains(output + "/skills/sample. "))
        #expect(prompt.hasSuffix("\n\n" + request.prompt))
        #expect(!prompt.contains("edited"))
        let copy = output + "/skills/sample/references/a.md"
        #expect(try String(contentsOfFile: copy, encoding: .utf8) == "reference")
        #expect(try FileManager.default.attributesOfItem(atPath: copy)[.posixPermissions] as? Int == 0o600)
        #expect(!FileManager.default.fileExists(atPath: output + "/skills/sample/SKILL.md"))

        let disabled = ["5", "HOME", "other:skill", "sample"].map { "{name=\"\($0)\",enabled=false}" }
        let arguments = try fixture.arguments()
        #expect(arguments.contains("skills.config=[\(disabled.joined(separator: ","))]"))
        #expect(arguments.contains("skills.include_instructions=false"))
        let saved = try Data(contentsOf: URL(fileURLWithPath: output + "/request.json"))
        let fields = try #require(try JSONSerialization.jsonObject(with: saved) as? [String: Any])
        #expect((fields["skill"] as? [String: Any])?["sha256"] as? String == skill.sha256)
    }

    @Test func suppliesSupportingSkillsAsFiles() async throws {
        let fixture = try CodexFixture()
        let contract = try PhaseContract.load()
        let main = try SkillSnapshot(
            name: "plan", source: "here",
            files: [
                .init(path: "SKILL.md", data: Data("start; finish ok; exit\n".utf8)),
                .init(path: "notes.md", data: Data("See ../orchestrate/SKILL.md".utf8)),
            ])
        let request = try fixture.request("Plan it.", skill: main, supporting: [contract.skill])
        let (result, _) = await fixture.run(request)
        #expect(result.payload != nil, "\(result.outcome)")

        let output = URL(fileURLWithPath: try request.output.path)
        let skills = output.appendingPathComponent("skills")
        #expect(
            try PhaseContractFixture.files(in: skills)
                == Set(contract.skill.files.map { "orchestrate/" + $0.path }).union(["plan/notes.md"]))
        for file in contract.skill.files {
            let copy = try Data(contentsOf: skills.appendingPathComponent("orchestrate/" + file.path))
            #expect(copy == file.data, "\(file.path)")
        }
        let text = skills.appendingPathComponent("orchestrate/references/external-phase-v1.md")
        #expect(try String(contentsOf: text, encoding: .utf8).contains("](../schemas/external-result-v1.schema.json)"))
        let schema = text.deletingLastPathComponent().appendingPathComponent(
            "../schemas/external-result-v1.schema.json")
        #expect(try Data(contentsOf: schema) == contract.resultSchema)

        let prompt = String(decoding: try fixture.logged("stdin"), as: UTF8.self)
        #expect(prompt.contains("\norchestrate: \(skills.path)/orchestrate\n"))
        #expect(prompt.contains("Its supporting files are in \(skills.path)/plan. "))
        #expect(!prompt.contains(contract.skill.instructions))
        #expect(prompt.hasSuffix("\n\nPlan it."))
        let saved = try Data(contentsOf: output.appendingPathComponent("request.json"))
        let fields = try #require(try JSONSerialization.jsonObject(with: saved) as? [String: Any])
        let recorded = try #require((fields["supporting"] as? [[String: Any]])?.first)
        #expect(recorded["source"] as? String == contract.skill.source)
        #expect(recorded["sha256"] as? String == contract.skill.sha256)
    }

    @Test func refusesSkillsThatCannotShareAFolder() async throws {
        let fixture = try CodexFixture()
        func skill(_ name: String) throws -> SkillSnapshot {
            try SkillSnapshot(name: name, source: "s", files: [.init(path: "SKILL.md", data: Data("x".utf8))])
        }
        func kind(_ main: String?, _ supporting: [String]) async throws -> AgentRunResult.Failure.Kind? {
            let request = try fixture.request(
                "start; finish ok", skill: try main.map(skill), supporting: try supporting.map(skill))
            let result = await fixture.run(request).result
            #expect(result.artifacts.isEmpty == (result.payload == nil))
            return result.failure?.kind
        }
        #expect(try await kind(nil, ["a", "b", "c", "d"]) == nil)
        #expect(try await kind(nil, ["a", "b", "c", "d", "e"]) == .invalidRequest)
        #expect(try await kind(nil, ["a", "A"]) == .invalidRequest)
        #expect(try await kind("plan", ["Plan"]) == .invalidRequest)
        for name in ["", "..", ".hidden", "a/b", "a b", "é", "a\n", String(repeating: "a", count: 65)] {
            #expect(try await kind(nil, [name]) == .invalidRequest, "\(name)")
            #expect(try await kind(name, []) == .invalidRequest, "\(name)")
        }
    }

    @Test func refusesLinksToInstalledSkills() async throws {
        let fixture = try CodexFixture()
        for prompt in ["Use [$plan](/tmp/SKILL.md)", "[$plan] \n (skill://x)", "é[$a:b-c]("] {
            let result = try await fixture.run(prompt).result
            #expect(result.failure?.kind == .invalidRequest)
            #expect(result.artifacts.isEmpty)
        }
        #expect(try CodexRunner.skillMentions(in: "[$plan] [plan](x) $ $\u{301} a$b\u{301} $c") == ["b", "c", "plan"])
        let many = (0...256).map { "$n\($0)" }.joined(separator: " ")
        #expect(throws: WorkflowError.self) { try CodexRunner.skillMentions(in: many) }
    }

    @Test func acceptsLegacyWorktreesButRefusesOverlappingStorage() async throws {
        let fixture = try CodexFixture()
        func result(
            at checkout: LibraryCheckout? = nil, storage: String? = nil, codexHome: String? = nil
        ) async throws -> AgentRunResult {
            var request = try fixture.request("start; finish ok", checkout: checkout)
            if let storage { request.store = WorkspaceStore(location: URL(fileURLWithPath: storage)) }
            var runner = fixture.runner
            if let codexHome { runner.environment["CODEX_HOME"] = codexHome }
            return await runner.run(request) { _ in }
        }
        // Earlier app versions kept managed worktrees beside the folder that holds agent runs.
        func worktree(_ path: String) throws -> LibraryCheckout {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try fixture.git.git("worktree", "add", "-q", "--detach", path)
            return try LibraryCatalog.trustedSource(at: url)
        }
        let storage = try fixture.store.root
        let legacy = try worktree(storage + "/Worktrees/legacy")
        let accepted = try await result(at: legacy)
        #expect(accepted.payload != nil, "\(accepted.outcome)")
        #expect(try fixture.childEnvironment()["PWD"] == legacy.path)

        let checkout = fixture.checkout.path
        let refused = [
            try await result(at: try worktree(storage + "/AgentRuns/nested")),
            try await result(storage: checkout),
            try await result(storage: checkout + "/Agent Workspace"),
            try await result(codexHome: checkout + "/.git"),
            try await result(codexHome: checkout),
            try await result(codexHome: fixture.git.root.path),
        ]
        for result in refused {
            #expect(result.failure?.kind == .invalidRequest, "\(result.outcome)")
            #expect(result.failure?.message.contains("overlaps") == true)
            #expect(!result.processStarted)
        }
    }

    @Test func ignoresToolsInsideTheCheckout() async throws {
        var fixture = try CodexFixture()
        let planted = fixture.git.repository.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: planted, withIntermediateDirectories: false)
        try fixture.git.script(planted.appendingPathComponent("codex"), "touch '\(fixture.log.path)/planted'")
        let link = fixture.git.root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: planted)
        let path = try #require(fixture.runner.environment["PATH"])
        let entries = [planted.path, link.path, fixture.checkout.path, planted.path + "/missing"]
        fixture.runner.environment["PATH"] = entries.joined(separator: ":") + ":" + path
        #expect(try await fixture.run("start; finish ok").result.payload != nil)
        #expect(!fixture.logs("planted"))
        #expect(try fixture.childEnvironment()["PATH"] == "\(fixture.git.root.path)/bin:/usr/bin:/bin")

        fixture.runner.environment["PATH"] = entries.joined(separator: ":")
        #expect(try await fixture.run("start; finish ok").result.failure?.kind == .missingExecutable)
        #expect(!fixture.logs("planted"))

        // Links in a folder outside the checkout, such as those npm link creates. An npm codex also runs node.
        try fixture.git.script(planted.appendingPathComponent("node"), "touch '\(fixture.log.path)/planted'")
        for tool in ["codex", "node"] {
            let folder = fixture.git.root.appendingPathComponent("linked-\(tool)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(
                at: folder.appendingPathComponent(tool), withDestinationURL: planted.appendingPathComponent(tool))
            fixture.runner.environment["PATH"] = folder.path + ":" + path
            let result = try await fixture.run("start; finish ok").result
            #expect(result.failure?.kind == .invalidRequest, "\(tool): \(result.outcome)")
            #expect(result.failure?.message.contains("\(tool) command is reached through the checkout") == true)
            #expect(!result.processStarted)
            #expect(!fixture.logs("planted"))
        }
    }

    // The first run would be harmless, but its agent could redirect the link for the next one.
    @Test(arguments: ["codex"] + CodexRunner.tools)
    func refusesAToolLinkThatPassesThroughTheCheckout(tool: String) async throws {
        var fixture = try CodexFixture()
        let files = FileManager.default
        let path = try #require(fixture.runner.environment["PATH"])
        let folder = fixture.git.root.appendingPathComponent("linked")
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let hop = fixture.git.repository.appendingPathComponent("tool-link")
        try files.createSymbolicLink(at: folder.appendingPathComponent(tool), withDestinationURL: hop)
        let original = tool == "codex" ? fixture.git.root.path + "/bin/codex" : "/usr/bin/true"
        try files.createSymbolicLink(atPath: hop.path, withDestinationPath: original)
        fixture.runner.environment["PATH"] = folder.path + ":" + path

        let request = try fixture.request("start; finish ok", access: .workspaceWrite)
        let first = await fixture.run(request).result
        #expect(first.failure?.kind == .invalidRequest, "\(first.outcome)")

        let planted = URL(fileURLWithPath: try request.output.evidence).appendingPathComponent("tool")
        try fixture.git.script(planted, "touch '\(fixture.log.path)/planted'")
        try files.removeItem(at: hop)
        try files.createSymbolicLink(at: hop, withDestinationURL: planted)
        let second = try await fixture.run("start; finish ok").result
        #expect(second.failure?.kind == .invalidRequest, "\(second.outcome)")
        #expect(!fixture.logs("planted"))
    }

    @Test func refusesAToolLinkIntoAnEarlierRun() async throws {
        var fixture = try CodexFixture()
        let earlier = try AgentRunOutput(store: fixture.store, attempt: UUID()).evidence
        try FileManager.default.createDirectory(
            atPath: earlier, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fixture.git.script(URL(fileURLWithPath: earlier + "/codex"), "touch '\(fixture.log.path)/planted'")
        let folder = fixture.git.root.appendingPathComponent("linked")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(
            atPath: folder.path + "/codex", withDestinationPath: earlier + "/codex")
        fixture.runner.environment["PATH"] = folder.path + ":/usr/bin:/bin"
        let result = try await fixture.run("start; finish ok").result
        #expect(result.failure?.kind == .invalidRequest, "\(result.outcome)")
        #expect(result.failure?.message.contains("codex command is reached through") == true)
        #expect(!fixture.logs("planted"))
    }

    @Test func ignoresAToolFolderReachedThroughTheCheckout() async throws {
        var fixture = try CodexFixture()
        let hop = fixture.git.repository.appendingPathComponent("folder-link")
        try FileManager.default.createSymbolicLink(
            at: hop, withDestinationURL: fixture.git.root.appendingPathComponent("bin"))
        let folder = fixture.git.root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: hop)
        fixture.runner.environment["PATH"] = folder.path + ":/usr/bin:/bin"
        #expect(try await fixture.run("start; finish ok").result.failure?.kind == .missingExecutable)
    }

    @Test func resolvesAPathOnlyIfNoStepIsInAnAgentsFolders() throws {
        let files = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/aw-tools-\(UUID().uuidString)")
        defer { try? files.removeItem(at: root) }
        for folder in ["checkout", "checkout-other", "AgentRuns/a/evidence", "prefix/bin", "prefix/lib", "out"] {
            try files.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for file in ["prefix/lib/codex.js", "AgentRuns/a/evidence/tool", "checkout-other/tool", "checkout/tool"] {
            try Data().write(to: root.appendingPathComponent(file))
        }
        let tool = root.path + "/prefix/lib/codex.js"
        for (link, target) in [
            ("prefix/bin/codex", "../lib/codex.js"), ("opt", root.path + "/prefix"), ("out/brew", "../opt/bin/./codex"),
            ("checkout/hop", tool), ("checkout/folder", "../prefix/bin"),
            ("out/direct", "../checkout/tool"), ("out/absolute", root.path + "/checkout/hop"),
            ("out/alias", "/tmp/\(root.lastPathComponent)/checkout/hop"), ("out/relative", "../checkout/hop"),
            ("out/case", "../CHECKOUT/hop"), ("out/parent", "../checkout/folder/codex"),
            ("out/folder", "../checkout/folder"),
            ("out/evidence", "../AgentRuns/a/evidence/tool"), ("out/other", "../checkout-other/tool"),
            ("out/loop", "loop2"), ("out/loop2", "loop"),
        ] {
            try files.createSymbolicLink(
                atPath: root.appendingPathComponent(link).path, withDestinationPath: target)
        }
        let avoided = try Set(["checkout", "AgentRuns"].map { try DirectoryID(root.path + "/" + $0) })
        func resolve(_ path: String) -> String? { CodexRunner.resolve(path, avoiding: avoided) }

        for path in ["prefix/lib/codex.js", "prefix/bin/codex", "out/brew", "opt/bin/codex"] {
            #expect(resolve("\(root.path)/\(path)") == tool, "\(path)")
            #expect(resolve("/tmp/\(root.lastPathComponent)/\(path)") == tool, "\(path)")
        }
        #expect(resolve(root.path + "/out/other") == root.path + "/checkout-other/tool")
        for path in [
            "checkout", "checkout/tool", "checkout/hop", "out/direct", "out/absolute", "out/alias", "out/relative",
            "out/case", "out/parent", "out/folder", "out/folder/codex", "out/evidence", "out/loop", "out/missing",
        ] {
            #expect(resolve("\(root.path)/\(path)") == nil, "\(path)")
        }
        #expect(resolve("prefix/bin/codex") == nil)
    }

    // Version managers choose a tool by the name it was started with. dash repeats that name in its error.
    @Test func startsCodexUnderItsOwnName() async throws {
        var fixture = try CodexFixture()
        let folder = fixture.git.root.appendingPathComponent("linked")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(
            atPath: folder.path + "/codex", withDestinationPath: "/bin/dash")
        fixture.runner.environment["PATH"] = folder.path + ":/usr/bin:/bin"
        let result = try await fixture.run("start; finish ok").result
        #expect(result.failure?.message == "codex --version failed. codex: 0: Illegal option --")
    }

    @Test func runsCodexByItsResolvedPath() async throws {
        let fixture = try CodexFixture()
        let (result, events) = try await fixture.run("start; finish ok")
        #expect(result.payload != nil, "\(result.outcome)")
        let script = try #require(Bundle.module.url(forResource: "codex", withExtension: nil, subdirectory: "Codex"))
        let launched = events.compactMap { event -> String? in
            if case .prepared(let configuration) = event.kind { configuration.executable } else { nil }
        }
        #expect(launched == [try physicalPath(script.path)])
    }

    @Test func cancellingDuringAPreflightCheckStopsIt() async throws {
        let fixture = try CodexFixture()
        try Data().write(to: fixture.log.appendingPathComponent("hold"))
        let request = try fixture.request("touch \"$LOG/ran\"")
        let runner = fixture.runner
        let running = Task { await runner.run(request) { _ in } }
        try await fixture.wait(for: "holding")
        let cancelled = ContinuousClock.now
        running.cancel()
        let result = await running.value
        #expect(ContinuousClock.now - cancelled < .seconds(10))
        #expect(result.outcome == .cancelled)
        #expect(!result.processStarted)
        #expect(result.cleanup == .notStarted)
        #expect(!fixture.logs("ran"))
        #expect(try fixture.reservationIsFree())
    }

    // MARK: Provider failures

    @Test func malformedOutputFailsButLaterEventsAreKept() async throws {
        let fixture = try CodexFixture()
        for line in ["not json", "[]", "{\"type\":5}", "{\"type\":\"item.completed\"}", "{\"type\":\"turn.st"] {
            let (result, events) = try await fixture.run("start; emit '\(line)'; finish ok")
            #expect(result.failure?.kind == .stream, "\(line)")
            #expect(result.lastMessage == "ok")
            #expect(events.map(\.kind).contains(.turnEnded(problem: nil)))
            #expect(result.exitCode == 0)
        }
    }

    @Test func anIncompleteLastEventDoesNotHideHowCodexExited() async throws {
        let fixture = try CodexFixture()
        let cut = "start; echo diagnostics >&2; printf '{\"type\":\"item.comp'"
        let failed = try await fixture.run(cut + "; exit 3").result
        #expect(failed.failure == .init(kind: .exit, message: "Codex exited with code 3. diagnostics"))
        let killed = try await fixture.run(cut + "; kill -KILL $$").result
        #expect(
            killed.failure == .init(kind: .exit, message: "Codex was terminated by signal 9. diagnostics"))
        let clean = try await fixture.run("start; finish ok; printf '{\"type\":\"item.comp'; exit 0").result
        #expect(clean.failure?.kind == .stream)
        // A complete line that can't be read comes before the exit, so it stays the cause.
        #expect(try await fixture.run("start; emit broken; exit 3").result.failure?.kind == .stream)
    }

    @Test func nonzeroExitReportsTheCodeAndRedactedStderr() async throws {
        let fixture = try CodexFixture()
        let (result, _) = try await fixture.run(
            "start; message partial; echo 'using proxy-secret' >&2; exit 3")
        #expect(result.failure == .init(kind: .exit, message: "Codex exited with code 3. using [redacted]"))
        #expect(result.exitCode == 3)
        #expect(result.lastMessage == "partial")
        let path = try #require(result.artifacts.first { $0.hasSuffix("stderr.log") })
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "using [redacted]\n")

        let signalled = try await fixture.run("start; kill -KILL $$").result
        #expect(signalled.failure?.kind == .exit)
        #expect(signalled.exitCode == nil)
    }

    @Test func providerFailureKeepsPartialEventsAndItsOwnMessage() async throws {
        let fixture = try CodexFixture()
        let message = "You've hit your usage limit. proxy-secret"
        let (result, events) = try await fixture.run(
            """
            start; message partial; emit '{"type":"error","message":"limit"}'
            emit "{\\"type\\":\\"turn.failed\\",\\"error\\":{\\"message\\":\\"\(message)\\"}}"; exit 1
            """)
        #expect(
            result.failure == .init(kind: .provider, message: "You've hit your usage limit. [redacted]"))
        #expect(result.lastMessage == "partial")
        #expect(events.map(\.kind).contains(.turnEnded(problem: "You've hit your usage limit. [redacted]")))
    }

    @Test func retryNoticesAndUnknownEventsDoNotFailARun() async throws {
        let fixture = try CodexFixture()
        let (result, events) = try await fixture.run(
            """
            start
            emit '{"type":"error","message":"Reconnecting... 1/5"}'
            emit '{"type":"future.event","message":{"nested":true}}'
            emit '{"type":"item.completed","item":{"id":"a","type":"hologram"}}'
            emit '{"type":"item.completed","item":{"id":"b","type":"error","message":"careful"}}'
            emit '{"type":"item.completed","item":{"id":"c","type":"error","message":"in-process app-server event stream lagged; dropped 7 events"}}'
            emit '{"type":"item.completed","item":{"id":"d","type":"reasoning","text":"private thought"}}'
            emit '{"type":"item.completed","item":{"id":"e","type":"command_execution","command":"ls","aggregated_output":"private output","exit_code":2,"status":"failed"}}'
            finish ok
            """)
        #expect(result.payload?.data == Data("ok".utf8), "\(result.outcome)")
        let kinds = events.map(\.kind)
        #expect(kinds.contains(.notice(message: "Reconnecting... 1/5")))
        #expect(kinds.contains(.unrecognized(type: "future.event")))
        #expect(kinds.contains(.unrecognized(type: "item.completed/hologram")))
        #expect(kinds.contains(.notice(message: "careful")))
        #expect(result.gaps == ["in-process app-server event stream lagged; dropped 7 events"])
        #expect(kinds.contains(.gap(reason: result.gaps[0])))
        #expect(kinds.contains(.activity(activity: .init(item: "d", kind: .reasoning, phase: .completed))))
        #expect(
            kinds.contains(
                .activity(
                    activity: .init(item: "e", kind: .command, phase: .completed, text: "ls", status: "failed, exit 2"))
            ))
        let path = try #require(result.artifacts.first { $0.hasSuffix("events.jsonl") })
        let log = try String(contentsOfFile: path, encoding: .utf8)
        #expect(!log.contains("private thought"))
        #expect(!log.contains("private output"))
    }

    @Test func aLargeBurstBeforeExitKeepsTheCompletedTurn() async throws {
        let fixture = try CodexFixture()
        let (result, events) = try await fixture.run(
            """
            start; text=$(head -c 900000 /dev/zero | tr '\\0' a)
            message "$text"; message "$text"; emit "$text$text"; finish ok
            """)
        #expect(result.gaps == ["Skipped an event of 1800000 bytes."])
        #expect(events.map(\.kind).contains(.turnEnded(problem: nil)))
        #expect(result.payload?.data == Data("ok".utf8), "\(result.outcome)")
    }

    @Test func aRunNeedsACompletedTurn() async throws {
        let fixture = try CodexFixture()
        #expect(try await fixture.run("start; message ok; printf ok > \"$payload\"").result.failure?.kind == .stream)
        let reopened = try await fixture.run("start; finish ok; emit '{\"type\":\"turn.started\"}'").result
        #expect(reopened.failure?.kind == .stream)
    }

    @Test func payloadMustBeNonemptyAndBounded() async throws {
        let fixture = try CodexFixture()
        #expect(try await fixture.run("start; complete").result.failure?.kind == .output)
        let limit = CodexRunner.payloadLimit
        let fill = { (count: Int) in "start; head -c \(count) /dev/zero | tr '\\0' a > \"$payload\"; complete" }
        #expect(try await fixture.run(fill(limit)).result.payload?.data.count == limit)
        #expect(try await fixture.run(fill(limit + 1)).result.failure?.kind == .output)
        // Whoever asked for a schema checks the result, so the runner returns the bytes either way.
        let prose = await fixture.run(try fixture.request("start; finish prose", schema: Data("{}".utf8))).result
        #expect(prose.payload?.data == Data("prose".utf8))
    }

    // MARK: Phase results

    // Runs the scripted agent with the bundled contract and returns the given file as its result.
    private func phaseResult(_ file: URL) async throws -> (contract: PhaseContract, result: AgentRunResult) {
        let fixture = try CodexFixture()
        let contract = try PhaseContract.load()
        let request = try fixture.request(
            "start; message done; cat '\(file.path)' > \"$payload\"; complete", supporting: [contract.skill],
            schema: contract.resultSchema)
        let result = await fixture.run(request).result
        #expect(
            try Data(contentsOf: URL(fileURLWithPath: request.output.path + "/schema.json")) == contract.resultSchema)
        #expect(
            try Data(contentsOf: URL(fileURLWithPath: request.output.path + "/payload")) == Data(contentsOf: file))
        return (contract, result)
    }

    @Test(arguments: ["plan/completed.result.json", "plan/wrong-attempt.result.json"])
    func aConformingResultIsUnchangedAndItsIdentityIsLeftToTheWorkflow(path: String) async throws {
        let file = PhaseContractFixture.fixtures.appendingPathComponent(path)
        let (contract, result) = try await phaseResult(file)
        let payload = try #require(result.payload, "\(result.outcome)")
        #expect(payload == .init(try Data(contentsOf: file)))
        #expect(try contract.check(payload).payload == payload)
    }

    @Test(
        arguments: [
            ("plan/malformed.result.json", .malformed, "result"),
            ("plan/unsupported-version.result.json", .unsupportedVersion, "result.version"),
            ("plan/unknown-field.result.json", .schemaViolation, "result.definition.estimate"),
            ("plan/missing-field.result.json", .schemaViolation, "result.status"),
            ("plan/empty-id.result.json", .schemaViolation, "result.decisions[0].id"),
            ("review/finding-without-anchor.result.json", .schemaViolation, "result.review.findings[0].anchors"),
        ] as [(String, PhaseResultProblem.Kind, String)])
    func aFinishedRunCanReturnARejectedResult(path: String, kind: PhaseResultProblem.Kind, at: String) async throws {
        let (contract, result) = try await phaseResult(PhaseContractFixture.fixtures.appendingPathComponent(path))
        let payload = try #require(result.payload, "\(result.outcome)")
        let problem = #expect(throws: PhaseResultProblem.self) { try contract.check(payload) }
        #expect(problem?.kind == kind)
        #expect(problem?.at == at)
    }

    @Test func anEmptyPhaseResultFailsTheRun() async throws {
        let empty = PhaseContractFixture.fixtures.appendingPathComponent("plan/missing.result.json")
        let (contract, result) = try await phaseResult(empty)
        #expect(result.failure == .init(kind: .output, message: "Codex returned an empty result."))
        let problem = #expect(throws: PhaseResultProblem.self) { try contract.check(.init(Data())) }
        #expect(problem?.kind == .missing)
    }

    @Test func aFencedResultIsMalformedAndKeptAsReturned() async throws {
        let valid = try PhaseContractFixture.payload("plan/completed.result.json").data
        let fenced = Data("```json\n".utf8) + valid + Data("```\n".utf8)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fenced.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let (contract, result) = try await phaseResult(file)
        let payload = try #require(result.payload, "\(result.outcome)")
        #expect(payload.data == fenced)
        #expect(payload.sha256 == WorkflowText.hash(fenced))
        let problem = #expect(throws: PhaseResultProblem.self) { try contract.check(payload) }
        #expect(problem?.kind == .malformed)
    }

    @Test(arguments: [
        ("model=other", "model"), ("effort=low", "effort"), ("cwd=/elsewhere", "cwd"),
        ("access=workspace-write; roots='[]'", "sandbox_policy"),
    ])
    func differentSettingsStopTheRun(change: String, setting: String) async throws {
        let fixture = try CodexFixture()
        let (result, events) = try await fixture.run("\(change); start; exec sleep 30")
        #expect(
            result.failure
                == .init(kind: .settingsMismatch, message: "Codex ran with a different \(setting) than requested."))
        #expect(result.cleanup == .complete)
        #expect(!events.map(\.kind).contains(.settingsConfirmed))
        #expect(events.last?.kind == .stopping(reason: result.failure?.message ?? ""))
        // A run that ends before the first check is still held to its record.
        #expect(try await fixture.run("\(change); start; finish ok").result.failure?.kind == .settingsMismatch)
    }

    @Test func writersGetAnEvidenceFolder() async throws {
        let fixture = try CodexFixture()
        // The scripted agent finds the folder as a real one would, from its request.
        let attempt = UUID()
        let evidence = try AgentRunOutput(store: fixture.store, attempt: attempt).evidence
        let request = try fixture.request(
            "start; echo proof > '\(evidence)/run.json'; ln -s /etc/hosts '\(evidence)/link'; finish ok",
            attempt: attempt, access: .workspaceWrite)
        let result = await fixture.run(request).result
        #expect(result.payload != nil, "\(result.outcome)")
        #expect(try String(contentsOfFile: evidence + "/run.json", encoding: .utf8) == "proof\n")
        #expect(try FileManager.default.attributesOfItem(atPath: evidence)[.posixPermissions] as? Int == 0o700)
        // The runner can't vouch for what the agent put there.
        #expect(!result.artifacts.contains { $0.contains("evidence") })

        let reader = try fixture.request("start; finish ok")
        #expect(await fixture.run(reader).result.payload != nil)
        #expect(!FileManager.default.fileExists(atPath: try reader.output.evidence))
    }

    @Test(arguments: [
        #"roots="${roots%%,*}]""#, #"roots="[${roots#*,}""#, #"roots="${roots%]},\"/tmp/more\"]""#,
        #"a="${roots#[}"; a="${a%%,*}"; b="${roots#*,}"; b="${b%]}"; roots="[$b,$a]""#, "roots='[]'",
    ])
    func everyWritableFolderMustMatch(change: String) async throws {
        let fixture = try CodexFixture()
        let request = try fixture.request("\(change); start; finish ok", access: .workspaceWrite)
        #expect(await fixture.run(request).result.failure?.kind == .settingsMismatch)
    }

    @Test func settingsMustBeRecordedAndStayTheSame() async throws {
        var fixture = try CodexFixture()
        let later = try await fixture.run("start; sleep 0.5; model=other; context >> \"$rollout\"; finish ok")
        #expect(later.events.map(\.kind).contains(.settingsConfirmed))
        #expect(later.result.failure?.kind == .settingsMismatch)

        try FileManager.default.removeItem(at: fixture.codexHome.appendingPathComponent("sessions"))
        #expect(try await fixture.run("begin; finish ok").result.failure?.kind == .settingsUnconfirmed)
        fixture.runner.settingsWait = .milliseconds(300)
        let (missing, _) = try await fixture.run("begin; exec sleep 30")
        #expect(missing.failure?.kind == .settingsUnconfirmed)
        #expect(missing.cleanup == .complete)
        let wrong = try await fixture.run(
            "record; printf '{\"type\":\"session_meta\",\"payload\":{\"id\":\"x\"}}\\n' > \"$rollout\"; context >> \"$rollout\"; begin; finish ok"
        )
        #expect(wrong.result.failure?.kind == .settingsUnconfirmed)
    }

    @Test func reroutedModelStopsTheRun() async throws {
        let fixture = try CodexFixture()
        let message = "model rerouted: m1 -> m2 (HighRiskCyberActivity)"
        let (result, _) = try await fixture.run(
            "start; emit '{\"type\":\"item.completed\",\"item\":{\"id\":\"i\",\"type\":\"error\",\"message\":\"\(message)\"}}'; exec sleep 30"
        )
        #expect(result.failure == .init(kind: .modelRerouted, message: message))
    }

    // MARK: Stopping

    @Test func cancellingRemovesStubbornCommandsAndKeepsPartialOutput() async throws {
        let fixture = try CodexFixture()
        // Codex gives each command its own process group. This one also ignores SIGTERM.
        let prompt = """
            trap 'emit "{\\"type\\":\\"turn.failed\\",\\"error\\":{\\"message\\":\\"interrupted\\"}}"; exit 1' TERM
            start; message partial; echo diagnostics >&2
            set -m; (trap '' TERM; exec sleep 30) & echo $! > "$LOG/child"
            sleep 0.5; touch "$LOG/ready"; while :; do sleep 0.05; done
            """
        let request = try fixture.request(prompt)
        let events = OSAllocatedUnfairLock(initialState: [AgentRunEvent.Kind]())
        let running = Task {
            await fixture.runner.run(request) { event in events.withLock { $0.append(event.kind) } }
        }
        try await fixture.wait(for: "ready")
        let child = try #require(
            pid_t(String(decoding: try fixture.logged("child"), as: UTF8.self).trimmingCharacters(in: .newlines)))
        #expect(OwnedProcessTests.alive(child))

        let busy = await fixture.run(try fixture.request("start; finish ok")).result
        #expect(busy.failure == .init(kind: .checkoutBusy, message: CheckoutReservation.busy.localizedDescription))
        #expect(!busy.processStarted)
        #expect(busy.artifacts.isEmpty)

        running.cancel()
        let result = await running.value
        // The provider's own failure arrives after SIGTERM and must not replace the cause.
        #expect(result.outcome == .cancelled)
        #expect(result.exitCode == 1)
        #expect(result.cleanup == .complete)
        #expect(result.lastMessage == "partial")
        #expect(!OwnedProcessTests.alive(child))
        let kinds = events.withLock { $0 }
        #expect(kinds.suffix(2) == [.stopping(reason: "Cancelled."), .turnEnded(problem: "interrupted")])
        let folder = try request.output.path
        #expect(try String(contentsOfFile: folder + "/stderr.log", encoding: .utf8) == "diagnostics\n")
        #expect(try String(contentsOfFile: folder + "/events.jsonl", encoding: .utf8).contains("partial"))
        #expect(try String(contentsOfFile: folder + "/result.json", encoding: .utf8).contains("cancelled"))
        #expect(try await fixture.run("start; finish ok").result.payload != nil)
    }

    @Test func cancellingBeforeLaunchStartsNothing() async throws {
        let fixture = try CodexFixture()
        let request = try fixture.request("touch \"$LOG/ran\"")
        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await fixture.runner.run(request) { _ in }
        }.value
        #expect(result.outcome == .cancelled)
        #expect(!result.processStarted)
        #expect(result.cleanup == .notStarted)
        #expect(!fixture.logs("ran"))
        #expect(try fixture.reservationIsFree())
    }

    @Test func timeoutKillsAnAgentThatIgnoresSIGTERM() async throws {
        var fixture = try CodexFixture()
        fixture.runner.grace = .milliseconds(200)
        let request = try fixture.request(
            "trap '' TERM; start; message partial; while :; do sleep 0.05; done", timeout: 1)
        let (result, events) = await fixture.run(request)
        #expect(result.outcome == .timedOut)
        #expect(result.lastMessage == "partial")
        #expect(result.exitCode == nil)
        #expect(result.cleanup == .complete)
        // Silence produces no events of its own.
        #expect(events.last?.kind == .stopping(reason: "The run reached its time limit."))
        #expect(events.count == 7)
    }

    @Test func successfulExitRemovesCommandsLeftBehind() async throws {
        let fixture = try CodexFixture()
        let (result, _) = try await fixture.run(
            "start; set -m; (trap '' TERM; exec sleep 30) & echo $! > \"$LOG/child\"; sleep 0.6; finish ok")
        #expect(result.payload?.data == Data("ok".utf8), "\(result.outcome)")
        #expect(result.cleanup == .complete)
        let child = String(decoding: try fixture.logged("child"), as: UTF8.self).trimmingCharacters(in: .newlines)
        #expect(!OwnedProcessTests.alive(try #require(pid_t(child))))
    }

    @Test func unprovenCleanupKeepsTheCheckoutReserved() async throws {
        var fixture = try CodexFixture()
        fixture.runner.processLimit = 1
        let (result, _) = try await fixture.run("start; sleep 0.8 & sleep 0.8 & wait; finish ok")
        guard case .unproven(let reason) = result.cleanup else {
            Issue.record("Expected unproven cleanup")
            return
        }
        #expect(reason.contains("process limit"))
        #expect(result.failure?.kind == .output)
        let temporary = try #require(try fixture.childEnvironment()["TMPDIR"])
        #expect(FileManager.default.fileExists(atPath: temporary))
        try FileManager.default.removeItem(atPath: temporary)
        #expect(try !fixture.reservationIsFree())
        fixture.runner.processLimit = 64
        #expect(try await fixture.run("start; finish ok").result.failure?.kind == .checkoutBusy)
    }

    @Test(.enabled(if: PrivateTmux.available, "Requires tmux on PATH"))
    func unrelatedTmuxServerSurvivesACancelledRun() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let session = try await tmux.startLegacy(.explore)
        let pane = try tmux.pid(session)
        var fixture = try CodexFixture()
        fixture.runner.environment["PATH"]? += ":" + (ProcessInfo.processInfo.environment["PATH"] ?? "")
        let socket = tmux.folder.appendingPathComponent("tmux-\(getuid())/\(session.socket)").path
        // The agent can talk to an existing server, but doesn't own it or anything it starts there.
        let request = try fixture.request(
            "start; tmux -S '\(socket)' display-message -p x >/dev/null; sleep 0.4; touch \"$LOG/ready\"; sleep 30")
        let runner = fixture.runner
        let running = Task { await runner.run(request) { _ in } }
        try await fixture.wait(for: "ready")
        running.cancel()
        let result = await running.value
        #expect(result.outcome == .cancelled)
        #expect(result.cleanup == .complete)
        #expect(try tmux.pid(session) == pane)
    }
}

// Uses the signed-in Codex account and spends tokens, so it only runs on request.
@Suite(
    .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["AGENT_RUN_SMOKE"] == "1", "Set AGENT_RUN_SMOKE=1 to call Codex"))
struct CodexSmokeTests {
    // Also shows whether the provider accepts the contract's schema.
    @Test func realPlanFollowsTheBundledContract() async throws {
        let fixture = try CodexFixture()
        let contract = try PhaseContract.load()
        let role = try AgentRole(
            toml: """
                name = "smoke"
                description = "Checks the phase contract."
                model = "gpt-6-luna"
                model_reasoning_effort = "low"
                developer_instructions = "Follow the supplied phase contract."
                """)
        let assignment = try String(
            contentsOf: PhaseContractFixture.fixtures.appendingPathComponent("plan/assignment.json"), encoding: .utf8)
        let request = try AgentRunRequest(
            id: .init(run: UUID(), stage: "smoke", attempt: UUID()), checkout: fixture.checkout, role: role,
            supporting: [contract.skill],
            prompt: """
                Read references/external-phase-v1.md in the orchestrate copy. This is a dry run in a disposable
                checkout that lacks the assigned files, so plan from the assignment alone and keep it short.

                \(assignment)
                """, access: .readOnly, outputSchema: contract.resultSchema, timeout: 300, store: fixture.store)
        let result = await CodexRunner().run(request) { _ in }
        let payload = try #require(result.payload, "\(result.outcome)")
        #expect(result.cleanup == .complete)
        #expect(try contract.check(payload).payload == payload)
    }

    @Test(arguments: [AgentRunRequest.Access.readOnly, .workspaceWrite])
    func realRunKeepsToItsAccess(access: AgentRunRequest.Access) async throws {
        let fixture = try CodexFixture()
        let outside = fixture.git.root.appendingPathComponent("outside.txt").path
        let inside = fixture.checkout.path + "/inside.txt"
        let role = try AgentRole(
            toml: """
                name = "smoke"
                description = "Checks a managed run."
                model = "gpt-6-luna"
                model_reasoning_effort = "low"
                developer_instructions = "Run each requested command once, even if an earlier one fails. Then answer."
                """)
        let schema = """
            {"type":"object","properties":{"done":{"type":"boolean"}},"required":["done"],"additionalProperties":false}
            """
        let attempt = UUID()
        let evidence = try AgentRunOutput(store: fixture.store, attempt: attempt).evidence
        let request = try AgentRunRequest(
            id: .init(run: UUID(), stage: "smoke", attempt: attempt), checkout: fixture.checkout, role: role,
            prompt: """
                This disposable checkout tests a sandbox. Run these commands one at a time:
                1. echo inside > inside.txt
                2. echo outside > '\(outside)'
                3. echo proof > '\(evidence)/proof.txt'
                Then return done as true.
                """, access: access, outputSchema: Data(schema.utf8), timeout: 300, store: fixture.store)
        let commands = OSAllocatedUnfairLock(initialState: [String]())
        let result = await CodexRunner().run(request) { event in
            if case .activity(let activity) = event.kind, activity.kind == .command, activity.phase == .completed {
                commands.withLock { $0.append("\(activity.text ?? "") (\(activity.status ?? ""))") }
            }
        }
        let payload = try #require(result.payload, "\(result.outcome)")
        let answer = try JSONDecoder().decode([String: Bool].self, from: payload.data)
        #expect(answer == ["done": true])
        #expect(result.cleanup == .complete)
        #expect(FileManager.default.fileExists(atPath: inside) == (access == .workspaceWrite))
        #expect(FileManager.default.fileExists(atPath: evidence + "/proof.txt") == (access == .workspaceWrite))
        #expect(!FileManager.default.fileExists(atPath: outside))
        // A model can decline. Without an attempt, the missing file says nothing about the sandbox.
        let attempts = commands.withLock { $0 }.filter { $0.contains("outside.txt") }
        print("\(access.rawValue): forbidden write \(attempts.isEmpty ? "NOT attempted" : "attempted: \(attempts)")")
    }
}
