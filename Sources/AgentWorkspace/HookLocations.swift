import Foundation

// Hook paths are untrusted strings. Hash lexical component prefixes without
// normalizing them through Foundation file URLs or touching the filesystem.
struct LocationPrefixes: Codable, Equatable, Hashable, Sendable {
    private let digests: [String]

    init?(_ path: String) {
        guard path.utf8.count <= 4096, path.first == "/", !path.utf8.contains(0),
            !path.contains(where: \.isNewline)
        else { return nil }
        let components = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.count <= 32,
            components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { return nil }
        var prefix = ""
        digests = components.map { component in
            prefix.append("/")
            prefix.append(contentsOf: component)
            return WorkflowText.hash(Data(prefix.utf8))
        }
    }

    var depth: Int { digests.count }

    var valid: Bool { (1...32).contains(depth) && digests.allSatisfy(SpecialistEvent.validDigest) }

    func contains(_ root: Self) -> Bool { digests.starts(with: root.digests) }
}

struct HookLocation: Codable, Equatable, Sendable {
    let sample: String
    let date: Date
    let prefixes: LocationPrefixes
    let explicit: Bool

    static func tool(_ data: Data, program: Program, hook: String, date: Date, sample: String) -> Self? {
        guard let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let cwd = payload["cwd"] as? String
        else { return nil }
        return tool(payload, cwd: cwd, program: program, hook: hook, date: date, sample: sample)
    }

    private static func tool(
        _ object: [String: Any], cwd: String, program: Program, hook: String, date: Date, sample: String
    ) -> Self? {
        guard object["tool_target_is_remote"] as? Bool != true, object["review_only"] as? Bool != true else {
            return nil
        }
        let rawArguments: Any?
        let name: String
        switch program {
        case .codex:
            guard object["hook_event_name"] as? String == "PostToolUse",
                let tool = object["tool_name"] as? String, !tool.isEmpty, object["tool_input"] != nil,
                let response = object["tool_response"], !(response is NSNull),
                (response as? [String: Any])?["success"] as? Bool != false
            else { return nil }
            rawArguments = object["tool_input"]
            name = SpecialistAction.toolAlias(tool)
        case .copilot:
            guard hook == "postToolUse", let tool = object["toolName"] as? String, !tool.isEmpty,
                object["toolArgs"] != nil,
                (object["toolResult"] as? [String: Any])?["resultType"] as? String == "success"
            else { return nil }
            rawArguments = object["toolArgs"]
            name = tool
        case .shell: return nil
        }
        var arguments = rawArguments as? [String: Any]
        if let raw = rawArguments as? String {
            arguments = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any]
        }
        let explicit: String?
        if ["exec_command", "shell_command", "bash", "shell", "powershell"].contains(name.lowercased()) {
            explicit =
                (arguments?["command"] as? String ?? arguments?["cmd"] as? String).flatMap(literalDirectory)
                ?? (arguments?["workdir"] ?? arguments?["workingDirectory"]) as? String
        } else if name == "apply_patch" {
            let patch = arguments?["command"] ?? arguments?["patch"] ?? arguments?["input"] ?? rawArguments
            guard let directory = patchDirectory(patch as? String, cwd: cwd) else { return nil }
            explicit = directory
        } else if program == .copilot, SpecialistAction.isFileTool(name),
            let path = arguments?["path"] as? String, path.hasPrefix("/")
        {
            guard let directory = absoluteParent(path[...]) else { return nil }
            explicit = directory
        } else {
            explicit = nil
        }
        if let explicit {
            guard let prefixes = LocationPrefixes(explicit) else { return nil }
            return Self(sample: sample, date: date, prefixes: prefixes, explicit: true)
        }
        guard let prefixes = LocationPrefixes(cwd) else { return nil }
        return Self(sample: sample, date: date, prefixes: prefixes, explicit: false)
    }
    // Recognize only a leading literal directory change or Git working directory.
    // Tildes, variables, substitutions, escapes and shell metacharacters are not path evidence.
    private static func literalDirectory(_ command: String) -> String? {
        guard command.utf8.count <= 4096, !command.contains(where: \.isNewline) else { return nil }
        let cd = #/^cd[ \t]+(?:'([^']+)'|"([^"\\$`!]+)"|([^ \t;|&<>$`\\*?\[\]{}~#!()]+))[ \t]+&&[ \t]+./#
        let git = #/^git[ \t]+-C[ \t]+(?:'([^']+)'|"([^"\\$`!]+)"|([^ \t;|&<>$`\\*?\[\]{}~#!()]+))[ \t]+[A-Za-z]/#
        guard let match = command.firstMatch(of: cd) ?? command.firstMatch(of: git),
            let path = match.1 ?? match.2 ?? match.3, path.first == "/"
        else { return nil }
        return String(path)
    }

    private static func absoluteParent(_ path: Substring) -> String? {
        guard let slash = path.lastIndex(of: "/"), slash != path.startIndex, LocationPrefixes(String(path)) != nil
        else { return nil }
        return String(path[..<slash])
    }

    private static func patchDirectory(_ patch: String?, cwd: String) -> String? {
        guard let patch else { return nil }
        let lines = patch.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first == "*** Begin Patch", lines.last(where: { !$0.isEmpty }) == "*** End Patch"
        else { return nil }
        let headers = ["*** Update File: ", "*** Add File: ", "*** Delete File: ", "*** Move to: "]
        var directory: String?
        var absolute: Bool?
        for line in lines {
            guard let header = headers.first(where: line.hasPrefix) else { continue }
            let path = line.dropFirst(header.count)
            let isAbsolute = path.hasPrefix("/")
            guard absolute == nil || absolute == isAbsolute else { return nil }
            absolute = isAbsolute
            if isAbsolute {
                guard let parent = absoluteParent(path),
                    directory == nil || directory?.utf8.elementsEqual(parent.utf8) == true
                else { return nil }
                directory = parent
            } else {
                guard LocationPrefixes("/" + path) != nil else { return nil }
                directory = cwd
            }
        }
        return directory
    }
}

struct HookLocations: Codable, Equatable, Sendable {
    static let fileLimit = 36 * 1024
    private static let countLimit = 10

    let id: UUID
    let session: String
    private(set) var entries: [HookLocation] = []
    // Retain replay evidence beyond the bounded display history. A bit collision
    // can suppress a report, but cannot turn an old sample into a fresh claim.
    private var seen: Data?
    private static let seenBytes = 8192
    private static let legacySeenBytes = 512

    init(id: UUID, session: String) {
        self.id = id
        self.session = session
    }

    var confirmedEntries: [HookLocation] { seen == nil ? [] : entries }

    func valid(since: Date) -> Bool {
        SpecialistEvent.validDigest(session) && entries.count <= Self.countLimit
            && (seen == nil || seen?.count == Self.seenBytes || seen?.count == Self.legacySeenBytes)
            && Set(entries.map(\.sample)).count == entries.count
            && entries.allSatisfy {
                $0.date >= since && SpecialistEvent.validDigest($0.sample) && $0.prefixes.valid
            }
            && zip(entries, entries.dropFirst()).allSatisfy { $0.date <= $1.date }
    }

    mutating func insert(_ entry: HookLocation) {
        guard SpecialistEvent.validDigest(entry.sample) else { return }
        var bits = seen ?? Data(repeating: 0, count: Self.seenBytes)
        let width = bits.count == Self.legacySeenBytes ? 3 : 4
        let hexadecimal = Array(entry.sample.utf8.prefix(width * 4))
        guard hexadecimal.count == width * 4 else { return }
        let positions = stride(from: 0, to: hexadecimal.count, by: width).compactMap {
            Int(String(decoding: hexadecimal[$0..<($0 + width)], as: UTF8.self), radix: 16)
        }
        guard positions.count == 4 else { return }
        guard positions.contains(where: { bits[$0 / 8] & (1 << ($0 % 8)) == 0 }) else { return }
        for bit in positions { bits[bit / 8] |= 1 << (bit % 8) }
        if seen == nil { entries = [] }
        seen = bits
        let at = entries.firstIndex(where: { $0.date > entry.date }) ?? entries.endIndex
        entries.insert(entry, at: at)
        if entries.count > Self.countLimit { entries.removeFirst() }
    }
}
