import Foundation
import Testing

@testable import AgentWorkspace

@Suite(.serialized)
struct LibraryMaintenanceTests {
    @Test func previewAndApplyWithExplicitTrustAndCustomPaths() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let selection = fixture.selection
        let command = try fixture.service.invocation(.preview, selection)
        #expect(command.directory == fixture.source.path)
        #expect(command.executable == fixture.root.path + "/custom bin/python3")
        #expect(command.arguments == ["-B", "scripts/link.py", "--client", "codex", "--skip-skill", "plan"])
        #expect(command.terminal.contains("'\\''"))
        #expect(command.environment["TEST_SECRET"] == nil)
        _ = fixture.service.inventory(source: fixture.source)
        #expect(!fixture.exists("home's/preview"))
        #expect(throws: WorkflowError.self) { try fixture.service.preview(selection) }
        #expect(!fixture.exists("home's/preview"))
        try fixture.trust()
        let preview = try fixture.service.preview(selection)
        #expect(preview.result.cleanPreview)
        #expect(fixture.exists("home's/preview"))
        #expect(!fixture.exists("home's/apply"))
        let result = try fixture.service.apply(selection, preview: preview)
        #expect(result.status == 0 && result.recognized)
        #expect(fixture.exists("home's/apply"))
        #expect(try fixture.text("codex custom/agents/reviewer.toml").contains("local-custom"))
    }

    @Test func changedInstallerOptionsInstallationAndTrustBlockApply() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.trust()
        let selection = fixture.selection
        let preview = try fixture.service.preview(selection)
        try fixture.write("skills' checkout/scripts/link.py", ###": > "$HOME/changed-script""###)
        #expect(throws: WorkflowError.self) { try fixture.service.apply(selection, preview: preview) }
        #expect(!fixture.exists("home's/changed-script"))
        try fixture.write("skills' checkout/scripts/link.py", Fixture.installer)
        var changed = selection
        changed.skipped = []
        #expect(throws: WorkflowError.self) { try fixture.service.apply(changed, preview: preview) }
        try fixture.write("home's/conflict", "")
        let conflict = try fixture.service.preview(selection)
        #expect(!conflict.result.cleanPreview)
        #expect(conflict.result.lines.contains(where: { $0.hasPrefix("Conflict  ") }))
        #expect(throws: WorkflowError.self) { try fixture.service.apply(selection, preview: preview) }
        #expect(!fixture.exists("home's/apply"))
        _ = try fixture.service.profiles.update(fixture.project) { $0.trustedSource = nil }
        #expect(throws: WorkflowError.self) { try fixture.service.preview(selection) }
    }

    @Test func inventoryRefreshObservesLinksCopiesMissingAndRoleSettings() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.trust()
        let before = fixture.service.inventory(source: fixture.source)
        #expect(before.availableSkills == ["plan"])
        #expect(before.validSkips(["plan", "removed"]) == ["plan"])
        var incomplete = before
        incomplete.partial = true
        #expect(incomplete.validSkips(["plan", "removed"]) == ["plan", "removed"])
        #expect(before.skills.contains { $0.location == "Shared" && $0.status == .missing })
        #expect(before.agents.contains { $0.location == "Codex" && $0.status == .conflict })
        #expect(before.codexRoles.first?.model == "local-custom")
        #expect(before.codexRoles.first?.effort == "high")
        #expect(before.copilotRoles.first?.model == "copilot-custom")
        #expect(before.copilotRoles.first?.effort == nil)
        #expect(!String(describing: before).contains("SECRET_value"))
        try fixture.write(
            "codex custom/agents/reviewer.toml", try fixture.text("skills' checkout/agents/reviewer.toml"))
        try fixture.mkdir("home's/.agents/skills")
        try FileManager.default.createSymbolicLink(
            atPath: fixture.root.path + "/home's/.agents/skills/plan",
            withDestinationPath: fixture.source.path + "/plan")
        let after = fixture.service.inventory(source: fixture.source)
        #expect(after.skills.contains { $0.location == "Shared" && $0.status == .linked })
        #expect(after.agents.contains { $0.location == "Codex" && $0.status == .copied })
    }

    @Test func roleInventoryWithholdsSymlinkTargetsAndMultilinePromptContents() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.write("outside.toml", #"model = "SECRET_value""#)
        try FileManager.default.createSymbolicLink(
            atPath: fixture.root.path + "/codex custom/agents/linked.toml",
            withDestinationPath: fixture.root.path + "/outside.toml")
        try fixture.write(
            "codex custom/agents/prompt.toml",
            #"""
            name = "prompt"
            developer_instructions = """
            Here is some sample text with a harmless escaped triple quote: \"""
            model = "SECRET_value"
            model_reasoning_effort = "SECRET_effort"
            """
            """#)
        let roles = fixture.service.inventory(source: fixture.source).codexRoles
        #expect(roles.contains { $0.name == "linked" && $0.model == nil })
        #expect(roles.contains { $0.name == "prompt" && $0.model == nil && $0.effort == nil })
        #expect(!String(describing: roles).contains("SECRET"))
    }

    @Test func missingToolsAndOfflineEvaluation() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.trust()
        let selection = fixture.selection
        let missing = LibraryMaintenance(
            profiles: fixture.service.profiles, home: fixture.root.path + "/home's",
            environment: ["PATH": fixture.root.path + "/missing"])
        #expect(throws: LaunchError.missing("python3")) { try missing.preview(selection) }
        #expect(missing.fallback(.evaluate, selection).hasSuffix("python3 -B -m unittest discover -s evals -v"))
        try FileManager.default.removeItem(atPath: fixture.root.path + "/custom bin/codex")
        #expect(throws: LaunchError.missing("codex")) { try fixture.service.preview(selection) }
        let command = try fixture.service.invocation(.evaluate, selection)
        #expect(command.arguments == ["-B", "-m", "unittest", "discover", "-s", "evals", "-v"])
        let result = try fixture.service.evaluate(selection)
        #expect(result.status == 0)
        #expect(result.lines == ["Ran 1 test in 0.001s", "OK"])
        #expect(!fixture.exists("home's/preview"))
        try fixture.write("custom bin/codex", "#!/bin/sh\nexit 0\n", executable: true)
        try fixture.write(
            "custom bin/python3",
            """
            #!/bin/sh
            if [ "$1" = "--version" ]; then
                case "$PWD" in
                    *checkout) echo "Python 3.9.6" ;;
                    *) echo "Python 3.11.0" ;;
                esac
                exit 0
            fi
            : > "$HOME/old-python-ran-script"
            """, executable: true)
        #expect(throws: WorkflowError.self) { try fixture.service.preview(selection) }
        #expect(!fixture.exists("home's/old-python-ran-script"))
    }

    @Test func cancellationStopsTheCommandAndReleasesTheRunner() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.trust()
        try fixture.write("home's/wait", "")
        let task = Task.detached { try fixture.service.preview(fixture.selection) }
        defer { task.cancel() }
        for _ in 0..<100 where !fixture.exists("home's/preview") {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(fixture.exists("home's/preview"))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try FileManager.default.removeItem(atPath: fixture.root.path + "/home's/wait")
        #expect(try fixture.service.preview(fixture.selection).result.cleanPreview)
    }

    @Test func cancellingAfterApplyStartsLetsInstallerFinish() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.trust()
        try fixture.write("home's/slow-apply", "")
        let preview = try fixture.service.preview(fixture.selection)
        let task = Task.detached { try fixture.service.apply(fixture.selection, preview: preview) }
        defer { task.cancel() }
        for _ in 0..<200 where !fixture.exists("home's/apply") {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(fixture.exists("home's/apply"))
        task.cancel()
        #expect(try await task.value.status == 0)
        #expect(fixture.exists("home's/apply-finished"))
    }

    @Test func currentProducerInDisposableHomeWhenProvided() throws {
        guard let root = ProcessInfo.processInfo.environment["SKILLS_FIXTURE_ROOT"] else { return }
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let producer = URL(fileURLWithPath: root)
        for file in try FileManager.default.contentsOfDirectory(at: producer, includingPropertiesForKeys: nil)
        where file.lastPathComponent != ".git" {
            let target = URL(fileURLWithPath: fixture.source.path).appendingPathComponent(file.lastPathComponent)
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
            try FileManager.default.copyItem(at: file, to: target)
        }
        try fixture.trust()
        let service = LibraryMaintenance(
            profiles: fixture.service.profiles, home: fixture.root.path + "/home's",
            environment: TerminalLaunch.appEnvironment([
                "PATH": "/usr/bin:/bin:" + fixture.root.path + "/client",
                "CODEX_HOME": fixture.root.path + "/codex custom",
            ]))
        try fixture.write("client/codex", "#!/bin/sh\nexit 0\n", executable: true)
        try fixture.write("client/copilot", "#!/bin/sh\nexit 0\n", executable: true)
        let selection = fixture.selection
        let conflict = try service.preview(selection)
        #expect(!conflict.result.cleanPreview)
        #expect(conflict.result.lines.contains(where: { $0.hasPrefix("Conflict  ") }))
        #expect(try fixture.text("codex custom/agents/reviewer.toml").contains("local-custom"))
        // Switch to the isolated default homes for a fresh Codex and Copilot install.
        var environment = service.environment
        environment["CODEX_HOME"] = nil
        let clean = LibraryMaintenance(
            profiles: service.profiles, home: fixture.root.path + "/home's",
            environment: environment)
        let preview = try clean.preview(selection)
        try #require(preview.result.cleanPreview)
        #expect(try clean.apply(selection, preview: preview).status == 0)
        #expect(
            clean.inventory(source: fixture.source).agents.contains { $0.location == "Codex" && $0.status == .copied })
        let copilot = LibraryMaintenance.Selection(project: fixture.project, source: fixture.source, client: .copilot)
        let copilotPreview = try clean.preview(copilot)
        #expect(copilotPreview.result.cleanPreview)
        #expect(try clean.apply(copilot, preview: copilotPreview).status == 0)
        #expect(
            clean.inventory(source: fixture.source).agents.contains { $0.location == "Copilot" && $0.status == .linked }
        )
        // The producer optionally runs CLI discovery. The install-only stub clients
        // cannot answer those commands, so omit them from this offline run.
        try fixture.mkdir("eval bin")
        let python = try clean.invocation(.evaluate, selection).executable
        try FileManager.default.createSymbolicLink(
            atPath: fixture.root.path + "/eval bin/python3", withDestinationPath: python)
        let offline = LibraryMaintenance(
            profiles: clean.profiles, home: fixture.root.path + "/home's",
            environment: ["PATH": fixture.root.path + "/eval bin:/usr/bin:/bin"])
        let evaluation = try offline.evaluate(selection)
        #expect(evaluation.status == 0 && evaluation.recognized)
        #expect(evaluation.lines.contains { $0.hasPrefix("Ran ") && !$0.hasPrefix("Ran 0 ") })
    }
}

private struct Fixture: Sendable {
    let root: URL
    let project: LibraryCheckout
    let source: LibraryCheckout
    let service: LibraryMaintenance
    var selection: LibraryMaintenance.Selection {
        .init(project: project, source: source, client: .codex, skipped: ["plan"])
    }

    static let installer = """
        : > "$HOME/preview"
        if [ -f "$HOME/wait" ]; then exec /bin/sleep 30; fi
        if [ -f "$HOME/conflict" ]; then
            echo "Conflict  $HOME/.agents/skills/plan"
            exit 1
        fi
        echo "Skip bundled skill  plan"
        case "$*" in
            *--apply)
                : > "$HOME/apply"
                if [ -f "$HOME/slow-apply" ]; then /bin/sleep 1; fi
                : > "$HOME/apply-finished"
                echo "Created 0 links. Roles: 0 copied, 0 migrated, 0 retired." ;;
            *) echo "Preview only. Run with --apply to make these changes." ;;
        esac
        """

    init() throws {
        let root = URL(fileURLWithPath: "/private/tmp/aw-maintenance-\(UUID())", isDirectory: true)
        self.root = root
        func checkout(_ name: String) throws -> LibraryCheckout {
            let directory = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory.appendingPathComponent(".git"), withIntermediateDirectories: true)
            try Data("ref: refs/heads/main\n".utf8).write(to: directory.appendingPathComponent(".git/HEAD"))
            return try LibraryCatalog.trustedSource(at: directory)
        }
        project = try checkout("project")
        source = try checkout("skills' checkout")
        service = LibraryMaintenance(
            profiles: .init(support: root.appendingPathComponent("app support")),
            home: root.path + "/home's",
            environment: [
                "PATH": root.path + "/custom bin",
                "CODEX_HOME": root.path + "/codex custom",
                "COPILOT_HOME": root.path + "/copilot custom",
                "TEST_SECRET": "SECRET_value",
            ])
        try mkdir("home's")
        try write("custom bin/codex", "#!/bin/sh\nexit 0\n", executable: true)
        try write(
            "custom bin/python3",
            """
            #!/bin/sh
            if [ "$1" = "--version" ]; then echo "Python 3.11.0"; exit 0; fi
            shift
            if [ "$1" = "-m" ]; then
                printf '%s\n' "Ran 1 test in 0.001s" "OK" >&2
                exit 0
            fi
            exec /bin/sh "$@"
            """, executable: true)
        try write("skills' checkout/scripts/link.py", Self.installer)
        try write("skills' checkout/plan/SKILL.md", "---\nname: plan\n---\n")
        try write("skills' checkout/agents/reviewer.toml", #"name = "reviewer""#)
        try write(
            "codex custom/agents/reviewer.toml",
            """
            name = "reviewer"
            model = "local-custom"
            model_reasoning_effort = 'high' # saved override
            developer_instructions = "SECRET_value"
            """)
        try write(
            "copilot custom/settings.json",
            """
            {"token":"SECRET_value","subagents":{"agents":{"reviewer":{"model":"copilot-custom","token":"SECRET_value"}}}}
            """)
    }

    func trust() throws { _ = try service.profiles.update(project, trusting: source) { _ in } }

    func mkdir(_ path: String) throws {
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(path), withIntermediateDirectories: true)
    }

    func write(_ path: String, _ value: String, executable: Bool = false) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(value.utf8).write(to: url)
        if executable {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
    }

    func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path)
    }
    func text(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
}
