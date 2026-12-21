import Foundation

/// Only this small vocabulary and an optional source filename can leave the hook helper.
/// The input is never executed, opened, logged or included in the snapshot.
struct SpecialistAction: Codable, Equatable, Sendable {
    enum Kind: String, Codable {
        case model, read, edit, create, delete, search, list, test, build, changes, status, command
        case dispatch, wait, question, permission, tool

        var allowsFile: Bool {
            switch self {
            case .read, .edit, .create, .delete: true
            default: false
            }
        }
    }

    enum Phase: String, Codable { case started, returned, succeeded, failed, cancelled }

    let date: Date
    let kind: Kind
    let phase: Phase
    var tool: String?
    var file: String?
    var call: String?
    var toolHash: String?

    var valid: Bool {
        (tool.map { SpecialistEvent.label($0) != nil } ?? true)
            && (call.map(SpecialistEvent.validDigest) ?? true)
            && (toolHash.map(SpecialistEvent.validDigest) ?? true)
            && (file == nil || kind.allowsFile)
    }

    var toolIdentity: String? { toolHash ?? (tool == "Tool" ? nil : tool) }

    private static func undisplayableTool(_ name: String) -> String? {
        guard !name.isEmpty, name.utf8.count <= 256 else { return nil }
        return WorkflowText.hash(Data(name.utf8))
    }

    static func permission(_ name: String, date: Date, call: String?) -> Self {
        let label = SpecialistEvent.label(toolAlias(name))
        return Self(
            date: date, kind: .permission, phase: .started, tool: label, call: call,
            toolHash: label == nil ? undisplayableTool(name) : nil)
    }

    var title: String {
        if phase == .failed && kind != .model { return "\(tool ?? "Tool") failed" }
        let ongoing = phase == .started
        switch kind {
        case .model:
            switch phase {
            case .started: return "Thinking"
            case .returned, .succeeded: return "Model responded"
            case .failed: return "Model request failed"
            case .cancelled: return "Model request cancelled"
            }
        case .read: return fileAction(start: "Reading", success: "Read", request: "Read", fallback: "a file")
        case .edit: return fileAction(start: "Editing", success: "Edited", request: "Edit", fallback: "files")
        case .create: return fileAction(start: "Creating", success: "Created", request: "Create", fallback: "a file")
        case .delete: return fileAction(start: "Removing", success: "Removed", request: "Remove", fallback: "a file")
        case .search: return ongoing ? "Searching code" : "Searched code"
        case .list: return ongoing ? "Exploring files" : "Listed files"
        case .test: return ongoing ? "Running tests" : "Ran tests"
        case .build: return ongoing ? "Building the app" : "Ran a build"
        case .changes: return ongoing ? "Reviewing changes" : "Reviewed changes"
        case .status: return ongoing ? "Checking Git status" : "Checked Git status"
        case .command: return ongoing ? "Running a command" : "Ran a command"
        case .dispatch: return ongoing ? "Starting a specialist" : "Requested a specialist"
        case .wait: return ongoing ? "Waiting for specialists" : "Checked on specialists"
        case .question:
            if ongoing { return "Waiting for input" }
            return tool == "request_user_input_async" ? "Requested input" : "Input returned"
        case .permission: return "Checking permissions"
        case .tool: return ongoing ? "Using \(tool ?? "a tool")" : "Used \(tool ?? "a tool")"
        }
    }

    private func fileAction(start: String, success: String, request: String, fallback: String) -> String {
        switch phase {
        case .started: return "\(start) \(file ?? fallback)"
        case .succeeded: return "\(success) \(file ?? fallback)"
        default: return file.map { "\(request) request · \($0)" } ?? "\(request) request"
        }
    }

    static func toolAlias(_ name: String) -> String {
        switch name {
        case "collaborationspawn_agent": "spawn_agent"
        case "collaborationwait_agent": "wait_agent"
        case "functionsrequest_user_input_async": "request_user_input_async"
        default: name
        }
    }

    private static func fileOperation(_ name: String) -> Kind? {
        switch name {
        case "view", "read", "read_file", "read_text_file", "open_file": .read
        case "edit", "write", "write_file", "edit_file", "str_replace", "replace", "multi_edit": .edit
        case "create", "create_file": .create
        default: nil
        }
    }

    static func isFileTool(_ name: String) -> Bool { fileOperation(name.lowercased()) != nil }

    static func tool(
        _ name: String, input: Any?, phase: Phase, date: Date, call: String? = nil
    ) -> Self {
        let arguments: [String: Any]
        if let value = input as? String, let data = value.data(using: .utf8),
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        {
            arguments = object
        } else {
            arguments = input as? [String: Any] ?? [:]
        }
        let command = arguments["command"] as? String ?? arguments["cmd"] as? String ?? ""
        let path = arguments["path"] as? String ?? arguments["file_path"] as? String ?? arguments["filePath"] as? String
        let displayName = toolAlias(name)
        let key = displayName.lowercased()
        let operation: (Kind, String?)
        switch key {
        case "bash", "shell", "exec_command", "shell_command", "powershell":
            operation = shell(command)
        case "apply_patch":
            operation = patch(command)
        case "grep", "rg", "search", "search_files", "code_search": operation = (.search, nil)
        case "glob", "ls", "list_dir", "list_directory": operation = (.list, nil)
        case "spawn_agent", "task": operation = (.dispatch, nil)
        case "wait", "wait_agent": operation = (.wait, nil)
        case "ask_user", "request_user_input", "request_user_input_async": operation = (.question, nil)
        default:
            if let file = fileOperation(key) {
                operation = (file, path)
            } else if key.hasPrefix("mcp__"), key.hasSuffix("__read_file") || key.hasSuffix("__read_text_file") {
                operation = (.read, path)
            } else {
                operation = (.tool, nil)
            }
        }
        let label = SpecialistEvent.label(displayName)
        return Self(
            date: date, kind: operation.0, phase: phase, tool: label ?? "Tool",
            file: operation.1.flatMap(basename), call: call,
            toolHash: label == nil && call != nil ? undisplayableTool(name) : nil)
    }

    private static func patch(_ text: String) -> (Kind, String?) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first == "*** Begin Patch", lines.last(where: { !$0.isEmpty }) == "*** End Patch"
        else { return (.edit, nil) }
        let headers: [(String, Kind)] = [
            ("*** Update File: ", .edit), ("*** Add File: ", .create), ("*** Delete File: ", .delete),
        ]
        var match: (Kind, String?)?
        for line in lines {
            if let (prefix, kind) = headers.first(where: { line.hasPrefix($0.0) }) {
                guard match == nil else { return (.edit, nil) }
                match = (kind, String(line.dropFirst(prefix.count)))
            }
        }
        return match ?? (.edit, nil)
    }

    // Match known command prefixes only. In particular, never assume the last
    // word in an arbitrary command is a filename, or expand shell syntax.
    private static func shell(_ command: String) -> (Kind, String?) {
        let words = command.split(whereSeparator: { $0.isWhitespace })
        guard let first = words.first, let executable = first.split(separator: "/").last else {
            return (.command, nil)
        }
        let subcommand = words.dropFirst().first
        switch executable {
        case "swift", "go", "cargo", "npm", "pnpm", "yarn", "make", "gradle", "gradlew", "mvn", "mvnw",
            "xcodebuild", "bun", "dotnet":
            if ["test", "tests", "check", "verify"].contains(subcommand) { return (.test, nil) }
            if ["build", "app", "compile", "package"].contains(subcommand) { return (.build, nil) }
            if subcommand == "run", words.count > 2 {
                if words[2] == "test" { return (.test, nil) }
                if words[2] == "build" { return (.build, nil) }
            }
        case "pytest", "jest", "vitest", "xctest", "ctest": return (.test, nil)
        case "python", "python3":
            if subcommand == "-m", words.count > 2, ["pytest", "unittest"].contains(words[2]) { return (.test, nil) }
        case "git":
            if subcommand == "status" { return (.status, nil) }
            if ["diff", "log", "show", "blame"].contains(subcommand) { return (.changes, nil) }
        case "rg", "grep", "ag", "ack": return (.search, nil)
        case "find", "ls", "tree", "fd": return (.list, nil)
        case "cat", "head", "tail", "less", "sed":
            guard !command.contains(where: { ";&|<>$`\\\n\r".contains($0) }) else { return (.command, nil) }
            let plainRead = words.count == 2 && executable != "sed"
            let rangeRead =
                words.count == 4 && subcommand == "-n"
                && (executable == "head" || executable == "tail"
                    || (executable == "sed"
                        && words[2].wholeMatch(of: /['"]?[0-9]+(,[0-9]+)?p['"]?/) != nil))
            guard plainRead || rangeRead, let source = words.last, !source.hasPrefix("-") else {
                return (.command, nil)
            }
            return (.read, String(source))
        default: break
        }
        return (.command, nil)
    }

    private static let extensions: Set<String> = [
        "swift", "m", "mm", "h", "c", "cc", "cpp", "hpp", "rs", "go", "java", "kt", "kts", "cs", "rb", "py",
        "js", "jsx", "mjs", "ts", "tsx", "vue", "svelte", "html", "css", "scss", "sql", "lua", "sh", "zsh",
        "md", "rst", "toml", "yaml", "yml", "json", "xml", "plist", "gradle", "proto", "graphql", "dart", "php",
    ]

    private static func basename(_ path: String) -> String? {
        guard path.utf8.count <= 1024,
            path.utf8.allSatisfy({ $0 >= 32 && $0 < 127 }),
            !path.contains(where: { ":\\?*|<>$`%#".contains($0) }),
            !path.hasSuffix("/")
        else { return nil }
        let parts = path.split(separator: "/")
        guard !parts.contains(".."), let part = parts.last else { return nil }
        let leaf = String(part)
        return validBasename(leaf) ? leaf : nil
    }

    static func validBasename(_ leaf: String) -> Bool {
        let bytes = leaf.utf8
        guard bytes.count <= 56, let first = bytes.first, alphanumeric(first),
            bytes.allSatisfy({ alphanumeric($0) || $0 == 46 || $0 == 95 || $0 == 45 }),
            !leaf.contains("..")
        else { return false }

        let lower = leaf.lowercased()
        if ["makefile", "dockerfile", "readme"].contains(lower) { return true }
        guard let dot = lower.lastIndex(of: "."), extensions.contains(String(lower[lower.index(after: dot)...]))
        else { return false }

        let stem = lower[..<dot]
        let parts = stem.split(whereSeparator: { ".-_".contains($0) })
        guard
            !parts.contains(where: { part in
                (part.utf8.count >= 16 && part.utf8.allSatisfy(hex))
                    || (part.utf8.count >= 8 && part.utf8.allSatisfy(digit))
                    || ["auth", "config", "env", "key", "keys", "private", "certificate", "oauth", "ssh"].contains(part)
            }),
            !containsUUID(stem),
            !["call_", "thread_", "agent_", "req_", "sk_", "ghp_", "github_pat_"].contains(where: stem.hasPrefix),
            ![
                "secret", "password", "passwd", "credential", "accesskey", "api_key", "apikey", "token", "private_key",
                "id_rsa", "keychain", "keystore", "signingkey", "clientkey",
            ].contains(where: stem.contains)
        else { return false }
        return true
    }

    private static func containsUUID(_ stem: Substring) -> Bool {
        guard stem.utf8.count >= 36 else { return false }
        let bytes = Array(stem.utf8)
        for start in 0...(bytes.count - 36) {
            guard bytes[start + 8] == 45, bytes[start + 13] == 45, bytes[start + 18] == 45,
                bytes[start + 23] == 45
            else { continue }
            if (0..<36).allSatisfy({ [8, 13, 18, 23].contains($0) || hex(bytes[start + $0]) }) { return true }
        }
        return false
    }

    private static func digit(_ byte: UInt8) -> Bool { byte >= 48 && byte <= 57 }
    private static func hex(_ byte: UInt8) -> Bool { digit(byte) || (byte >= 97 && byte <= 102) }
    private static func alphanumeric(_ byte: UInt8) -> Bool {
        digit(byte) || (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
    }
}
