import Darwin
import Foundation

extension LibraryMaintenance {
    struct Inventory: Sendable {
        enum Status: String, Sendable {
            case available = "Available"
            case installed = "Installed"
            case linked = "Linked"
            case copied = "Copied"
            case missing = "Missing"
            case conflict = "Conflict"
            case unknown = "Unknown"
        }

        struct Entry: Identifiable, Sendable {
            let name: String
            let location: String
            let status: Status
            var id: String { location + "/" + name }
        }

        struct Role: Identifiable, Sendable {
            let name: String
            let model: String?
            let effort: String?
            let id: String
        }

        var skills: [Entry] = []
        var agents: [Entry] = []
        var availableSkills: [String] = []
        var codexRoles: [Role] = []
        var copilotRoles: [Role] = []
        var partial = false

        func validSkips(_ skipped: Set<String>) -> Set<String> {
            partial ? skipped : skipped.intersection(availableSkills)
        }
    }

    func inventory(source: LibraryCheckout?) -> Inventory {
        var inventory = Inventory()
        let source = source.flatMap { LibraryCatalog.verifiesTrustedSource($0) ? $0.path : nil }
        let home = catalog.home
        let codex = catalog.codexHome
        let copilot = catalog.copilotHome
        let origin = source.map { "\($0)/" }
        var partial = false

        func names(_ path: String) -> [String] {
            guard !Task.isCancelled else { return [] }
            do {
                guard try fileInfo(path) != nil else { return [] }
                let root = URL(fileURLWithPath: path, isDirectory: true)
                guard
                    let children = FileManager.default.enumerator(
                        at: root, includingPropertiesForKeys: nil,
                        options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles],
                        errorHandler: { _, _ in
                            partial = true
                            return false
                        })
                else {
                    partial = true
                    return []
                }
                var result: [String] = []
                for (index, item) in children.enumerated() {
                    guard let child = item as? URL else { continue }
                    guard index < 512 else {
                        partial = true
                        break
                    }
                    if Task.isCancelled { break }
                    let name = child.lastPathComponent
                    if Self.identifier(name) != nil { result.append(name) }
                }
                return result.sorted()
            } catch {
                partial = true
                return []
            }
        }

        func kind(_ path: String) -> mode_t? {
            (try? fileInfo(path)).map { $0.st_mode & S_IFMT }
        }

        // Observe recognized discovery locations. The installer alone decides destination,
        // ownership and permissions, so the Preview can report additional conflicts.
        func entries(
            expected: [String: String], observed: [String], directory: String,
            label: String, skills: Bool, compareCopies: Bool = false
        ) -> [Inventory.Entry] {
            Set(observed).union(expected.keys).sorted().map { name in
                let path = directory + "/" + name
                let source = expected[name]
                let status: Inventory.Status
                do {
                    if let info = try fileInfo(path) {
                        let type = info.st_mode & S_IFMT
                        let valid =
                            skills ? kind(path + "/SKILL.md") == S_IFREG : FileManager.default.fileExists(atPath: path)
                        if type == S_IFLNK {
                            if let resolved = try? physicalPath(path), valid {
                                status = source.map { resolved == $0 ? .linked : .conflict } ?? .linked
                            } else {
                                status = .conflict
                            }
                        } else if !valid || type != (skills ? S_IFDIR : S_IFREG) {
                            status = .conflict
                        } else if let source {
                            if compareCopies {
                                let local = Self.read(path)
                                let shipped = Self.read(source)
                                let original = try fileInfo(source)
                                if let local, let shipped, let original {
                                    let sameFile = info.st_dev == original.st_dev && info.st_ino == original.st_ino
                                    status = local == shipped && !sameFile ? .copied : .conflict
                                } else {
                                    status = .unknown
                                }
                            } else {
                                status = .conflict
                            }
                        } else {
                            status = .installed
                        }
                    } else {
                        status = .missing
                    }
                } catch {
                    status = .unknown
                }
                return Inventory.Entry(name: name, location: label, status: status)
            }
        }

        let available =
            origin.map { prefix in
                names(String(prefix.dropLast())).filter {
                    kind(prefix + $0) == S_IFDIR && kind(prefix + $0 + "/SKILL.md") == S_IFREG
                }
            } ?? []
        inventory.availableSkills = available
        let expected = Dictionary(
            uniqueKeysWithValues: (origin.map { prefix in available.map { ($0, prefix + $0) } } ?? []))
        inventory.skills = available.map { .init(name: $0, location: "Trusted checkout", status: .available) }
        for (path, label) in [
            (home + "/.agents/skills", "Shared"), (codex + "/skills", "Codex"),
            (copilot + "/skills", "Copilot"),
        ] {
            inventory.skills += entries(
                expected: expected, observed: names(path), directory: path, label: label, skills: true)
        }

        let codexFolder = codex + "/agents"
        let copilotFolder = copilot + "/agents"
        let codexFiles = names(codexFolder).filter { $0.hasSuffix(".toml") }
        let copilotFiles = names(copilotFolder).filter { $0.hasSuffix(".md") }
        let (codexSourceFiles, copilotSourceFiles) = (
            origin.map { names($0 + "agents").filter { $0.hasSuffix(".toml") } } ?? [],
            origin.map { names($0 + "copilot/agents").filter { $0.hasSuffix(".agent.md") } } ?? []
        )
        let codexExpected = Dictionary(
            uniqueKeysWithValues: codexSourceFiles.map { ($0, (origin ?? "") + "agents/" + $0) })
        var copilotExpected = Dictionary(
            uniqueKeysWithValues: copilotSourceFiles.map { ($0, (origin ?? "") + "copilot/agents/" + $0) })
        for name in copilotSourceFiles {
            let alternate = String(name.dropLast(".agent.md".count)) + ".md"
            if copilotFiles.contains(alternate) { copilotExpected[alternate] = copilotExpected[name] }
        }
        inventory.agents = (codexSourceFiles + copilotSourceFiles).map {
            .init(name: $0, location: "Trusted checkout", status: .available)
        }
        inventory.agents += entries(
            expected: codexExpected, observed: codexFiles, directory: codexFolder,
            label: "Codex", skills: false, compareCopies: true)
        inventory.agents += entries(
            expected: copilotExpected, observed: copilotFiles, directory: copilotFolder,
            label: "Copilot", skills: false)
        inventory.codexRoles = codexFiles.map { file in
            let path = codexFolder + "/" + file
            let fields = Self.codexFields(at: path)
            return Inventory.Role(
                name: fields["name"] ?? String(file.dropLast(".toml".count)),
                model: fields["model"], effort: fields["model_reasoning_effort"], id: file)
        }
        inventory.copilotRoles = Self.copilotRoles(at: copilot + "/settings.json", files: copilotFiles)
        inventory.partial = partial
        return inventory
    }

    private static func read(_ path: String) -> Data? {
        try? WorkflowDirectory.readFile(path, name: "Library maintenance file", limit: 256 * 1024)
    }

    private static func identifier(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 160, value.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9._:-]*/) != nil else {
            return nil
        }
        return value
    }

    // Read the top-level scalar form used in the shipped TOML role files.
    // Leave escaped, multiline or otherwise unrecognized forms unknown.
    private static func codexFields(at path: String) -> [String: String] {
        guard let data = read(path), let text = String(data: data, encoding: .utf8) else { return [:] }
        var fields: [String: String] = [:]
        var seen: Set<String> = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let assignment = line.wholeMatch(of: /([a-zA-Z0-9_-]+)\s*=\s*(.*)/) else { break }
            let key = String(assignment.1)
            let value = assignment.2
            let basic = value.wholeMatch(of: /"((?:[^"\\]|\\.)*)"\s*(?:#.*)?/)
            let literal = value.wholeMatch(of: /'([^']*)'\s*(?:#.*)?/)
            let scalar = basic.map { String($0.1) } ?? literal.map { String($0.1) }
            // Stop at unsupported forms such as a multiline prompt before interpreting
            // any of its text as role metadata. Shipped role settings precede the prompt.
            guard let scalar else { break }
            guard ["name", "model", "model_reasoning_effort"].contains(key) else { continue }
            guard seen.insert(key).inserted else {
                fields[key] = nil
                continue
            }
            fields[key] = identifier(scalar)
        }
        return fields
    }

    private static func copilotRoles(at path: String, files: [String]) -> [Inventory.Role] {
        let json = read(path).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let subagents = json?["subagents"] as? [String: Any]
        let agents = subagents?["agents"] as? [String: Any] ?? [:]
        let localNames = files.map { String($0.dropLast($0.hasSuffix(".agent.md") ? ".agent.md".count : ".md".count)) }
        return Set(localNames).union(agents.keys).sorted().prefix(512).compactMap { name in
            guard identifier(name) != nil else { return nil }
            let role = agents[name] as? [String: Any]
            return Inventory.Role(
                name: name, model: identifier(role?["model"] as? String),
                effort: identifier(role?["effortLevel"] as? String), id: name)
        }
    }
}
