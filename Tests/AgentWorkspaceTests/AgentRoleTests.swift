import Foundation
import Testing

@testable import AgentWorkspace

struct AgentRoleTests {
    private static let required = "name = \"reviewer\"\ndescription = 'Reviews changes.'\n"

    private static func role(_ instructions: String) throws -> AgentRole {
        try AgentRole(toml: required + "developer_instructions = " + instructions)
    }

    @Test func readsAPersonalRoleWithMultilineInstructions() throws {
        let home = URL(fileURLWithPath: "/private/tmp/aw-role-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let agents = home.appendingPathComponent("agents")
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        let source = #"""
            # Personal role
            name = "reviewer" # used by the coordinator
            description = 'Checks C:\paths.'
            model = "gpt-6.2-sol"
            model_reasoning_effort = "high"

            developer_instructions = """
            Check the diff.
              Keep "quotes", tabs	and \\ intact.
            # Not a comment
            sandbox_mode = "not a setting"
            Join \
                this line. Unicode: \u00E9 \U0001F600"""
            """#
        try Data(source.utf8).write(to: agents.appendingPathComponent("reviewer.toml"))

        let role = try AgentRole.personal("reviewer", codexHome: home.path)
        #expect(role.name == "reviewer")
        #expect(role.description == #"Checks C:\paths."#)
        #expect(role.model == "gpt-6.2-sol")
        #expect(role.effort == "high")
        #expect(
            role.instructions
                == "Check the diff.\n  Keep \"quotes\", tabs\tand \\ intact.\n# Not a comment\n"
                + "sandbox_mode = \"not a setting\"\nJoin this line. Unicode: \u{E9} \u{1F600}")

        try Data(source.utf8).write(to: agents.appendingPathComponent("other.toml"))
        #expect(throws: WorkflowError("other.toml defines the role reviewer.")) {
            try AgentRole.personal("other", codexHome: home.path)
        }
        #expect(throws: WorkflowError.self) { try AgentRole.personal("../reviewer", codexHome: home.path) }
        #expect(throws: WorkflowError.self) { try AgentRole.personal("missing", codexHome: home.path) }
    }

    @Test func modelAndEffortAreOptional() throws {
        let role = try Self.role("'Check.'")
        #expect(role.model == nil)
        #expect(role.effort == nil)
    }

    @Test(arguments: [
        (#""""a "quoted" word"""""#, #"a "quoted" word""#),
        ("'''\r\none\r\ntwo'''\r\n", "one\ntwo"),
        (#"'''C:\n''' # comment"#, #"C:\n"#),
        (#""\b\t\n\f\r\"\\""#, "\u{8}\t\n\u{C}\r\"\\"),
    ])
    func readsStringForms(source: String, expected: String) throws {
        #expect(Array(try Self.role(source).instructions.utf8) == Array(expected.utf8))
    }

    @Test(arguments: [
        ("sandbox_mode = \"read-only\"", "sandbox_mode"),
        ("nickname_candidates = [\"a\"]", "nickname_candidates"),
        ("[mcp_servers.docs]\ncommand = \"docs\"", "[mcp_servers.docs]"),
        ("[[skills]]", "[[skills]]"),
        ("features.apps = true", "features.apps"),
        ("\"model\" = \"quoted key\"", "\"model\""),
        ("name = \"again\"", "name"),
        ("model = 5", "model"),
        ("model = \"open", "model"),
        ("model = \"a\" \"b\"", "model"),
        ("model = \"\\q\"", "model"),
        ("model = \"\\uD800\"", "model"),
        ("model = \"\\u+123\"", "model"),
        ("model = \"line\nbreak\"", "model"),
        ("model = \"\u{7F}\"", "model"),
        ("model = \"\"\"a\"\"\"\"\"\"", "model"),
        ("model = \" \"", "model"),
        ("stray", "stray"),
    ])
    func rejectsUnsupportedSettingsByName(line: String, key: String) {
        let error = #expect(throws: WorkflowError.self) {
            try AgentRole(toml: Self.required + line + "\ndeveloper_instructions = 'Check.'\n")
        }
        #expect(error?.message.contains(key) == true)
    }

    @Test(arguments: ["name", "description", "developer_instructions"])
    func namesAMissingSetting(key: String) {
        let lines = (Self.required + "developer_instructions = 'Check.'").split(separator: "\n")
        let error = #expect(throws: WorkflowError.self) {
            try AgentRole(toml: lines.filter { !$0.hasPrefix(key) }.joined(separator: "\n"))
        }
        #expect(error?.message == "The role file is missing \(key).")
    }

    @Test func encodedStringsRoundTrip() throws {
        let text =
            "\"quotes\" 'single' \"\"\" back\\slash a/b \\n\nline\r\n\ttab \0\u{1}\u{1F}\u{7F}\u{80} "
            + "e\u{301} \u{E9} \u{1F468}\u{200D}\u{1F469} $(touch x) \u{2028}"
        let encoded = TOMLString.encode(text)
        #expect(Array(try Self.role(encoded).instructions.utf8) == Array(text.utf8))
        #expect(encoded.contains("a/b"))
        #expect(encoded.contains("\\u007F"))
        #expect(encoded.utf8.allSatisfy { $0 >= 0x20 && $0 != 0x7F })
    }
}
