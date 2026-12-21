import CryptoKit
import Foundation

enum LibraryUpstream {
    static let reportLimit = 2 * 1024 * 1024
    static let previewLimit = 8 * 1024 * 1024

    struct SourceIdentity: Decodable, Equatable, Identifiable, Sendable {
        let id: String
        let repository: String
        let ref: String
        let root: String

        func validate() throws {
            try require(
                validID(id)
                    && repository.wholeMatch(of: /https:\/\/github\.com\/[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+/) != nil
                    && repository.split(separator: "/").suffix(2).allSatisfy { $0 != "." && $0 != ".." }
                    && (ref.hasPrefix("refs/heads/") || ref.hasPrefix("refs/tags/"))
                    && path(ref) && path(root), "Invalid upstream source identity.")
        }

        func contains(_ value: String) -> Bool { path(value) && value.hasPrefix(root + "/") }
    }

    struct MappingIdentity: Decodable, Equatable, Identifiable, Sendable {
        let id: String
        let source: String?
        let upstreamDirs: [String]
        let localDestination: String?
        let mode: String

        func validate(sources: [String: SourceIdentity]) throws {
            try require(validID(id) && localDestination.map(path) != false, "Invalid mapping identity or destination.")
            if mode == "personal" {
                try require(
                    source == nil && upstreamDirs.isEmpty && localDestination != nil, "Invalid personal mapping.")
            } else {
                try require(
                    ["unchanged", "adapted", "watch-only"].contains(mode)
                        && (mode == "watch-only") == (localDestination == nil)
                        && !upstreamDirs.isEmpty && Set(upstreamDirs).count == upstreamDirs.count
                        && source.flatMap { sources[$0] }.map { owner in upstreamDirs.allSatisfy(owner.contains) }
                            == true,
                    "Mapping directories must be inside their source root.")
            }
        }
    }

    struct Change: Decodable, Equatable, Identifiable, Sendable {
        let path: String
        let status: String
        let oldMode: String?
        let newMode: String?
        let oldOid: String?
        let newOid: String?
        var id: String { path }

        func validate() throws {
            try require(
                LibraryUpstream.path(path) && oid(oldOid) && oid(newOid)
                    && oldMode.map(validMode) != false && newMode.map(validMode) != false
                    && ["added", "deleted", "modified"].contains(status), "Invalid changed file.")
        }
    }

    struct Source: Decodable, Identifiable, Sendable {
        struct Discovery: Decodable, Identifiable, Sendable {
            let path: String
            let url: String
            let treeOid: String
            var id: String { path }
        }

        struct Move: Decodable, Identifiable, Sendable {
            let path: String
            let movedTo: String
            var id: String { path }
        }

        let identity: SourceIdentity
        let oldSha: String
        let newSha: String?
        let commitTime: String?
        let diffUrl: String?
        let newSkills: [Discovery]
        let movedSkills: [Move]
        let deletedSkills: [String]
        let errors: [String]
        var id: String { identity.id }

        init(from decoder: Decoder) throws {
            identity = try SourceIdentity(from: decoder)
            let values = try decoder.container(keyedBy: CodingKeys.self)
            oldSha = try values.decode(String.self, forKey: .oldSha)
            newSha = try values.decodeIfPresent(String.self, forKey: .newSha)
            commitTime = try values.decodeIfPresent(String.self, forKey: .commitTime)
            diffUrl = try values.decodeIfPresent(String.self, forKey: .diffUrl)
            newSkills = try values.decode([Discovery].self, forKey: .newSkills)
            movedSkills = try values.decode([Move].self, forKey: .movedSkills)
            deletedSkills = try values.decode([String].self, forKey: .deletedSkills)
            errors = try values.decode([String].self, forKey: .errors)
        }

        private enum CodingKeys: String, CodingKey {
            case oldSha, newSha, commitTime, diffUrl, newSkills, movedSkills, deletedSkills, errors
        }

        func validate() throws {
            try identity.validate()
            try require(
                oid(oldSha) && oid(newSha) && diffUrl == comparison(identity.repository, oldSha, newSha),
                "Invalid source revisions or comparison URL.")
            try require(
                commitTime.map { ISO8601DateFormatter().date(from: $0) != nil } != false,
                "Invalid source commit time.")
            try unique(newSkills.map(\.path) + movedSkills.map(\.path) + deletedSkills)
            for skill in newSkills {
                guard let newSha, identity.contains(skill.path), oid(skill.treeOid),
                    let link = URLComponents(string: skill.url),
                    link.scheme == "https", link.host == "github.com", link.user == nil, link.password == nil,
                    link.port == nil, link.query == nil, link.fragment == nil,
                    link.path == String(identity.repository.dropFirst("https://github.com".count))
                        + "/tree/" + newSha + "/" + skill.path
                else {
                    throw WorkflowError("Invalid discovery path or URL.")
                }
            }
            try require(
                movedSkills.allSatisfy { identity.contains($0.path) && identity.contains($0.movedTo) }
                    && deletedSkills.allSatisfy(identity.contains), "Discovery paths must be inside their source root.")
        }
    }

    struct Mapping: Decodable, Identifiable, Sendable {
        enum Comparison: Equatable {
            case previewable, personal, reviewed, skipped, unavailable

            var guidance: String {
                switch self {
                case .previewable: "Import the producer review preview for diff text. The report lists file changes."
                case .personal: "This personal skill has only local report information."
                case .reviewed: "The displayed upstream revision has already been reviewed."
                case .skipped: "The displayed upstream revision was skipped."
                case .unavailable: "The report has incomplete upstream revision or file information for this mapping."
                }
            }
        }

        struct Directory: Decodable, Identifiable, Sendable {
            let path: String
            let status: String
            let movedTo: String?
            let files: [Change]
            var id: String { path }
        }

        let identity: MappingIdentity
        let oldSha: String?
        let newSha: String?
        let skippedSha: String?
        let diffUrl: String?
        let status: String
        let directories: [Directory]
        let localStatus: String
        let localChanges: [Change]
        let errors: [String]
        var id: String { identity.id }
        var reviewed: Bool { ["unchanged", "skipped"].contains(status) }
        var variant: Bool { ["personal", "adapted"].contains(identity.mode) || localStatus == "edited" }
        var comparison: Comparison {
            guard identity.source != nil else { return .personal }
            guard let newSha else { return .unavailable }
            if skippedSha == newSha { return .skipped }
            if oldSha == newSha { return .reviewed }
            return directories.isEmpty ? .unavailable : .previewable
        }

        init(from decoder: Decoder) throws {
            identity = try MappingIdentity(from: decoder)
            let values = try decoder.container(keyedBy: CodingKeys.self)
            oldSha = try values.decodeIfPresent(String.self, forKey: .oldSha)
            newSha = try values.decodeIfPresent(String.self, forKey: .newSha)
            skippedSha = try values.decodeIfPresent(String.self, forKey: .skippedSha)
            diffUrl = try values.decodeIfPresent(String.self, forKey: .diffUrl)
            status = try values.decode(String.self, forKey: .status)
            directories = try values.decode([Directory].self, forKey: .directories)
            localStatus = try values.decode(String.self, forKey: .localStatus)
            localChanges = try values.decode([Change].self, forKey: .localChanges)
            errors = try values.decode([String].self, forKey: .errors)
        }

        private enum CodingKeys: String, CodingKey {
            case oldSha, newSha, skippedSha, diffUrl, status, directories, localStatus, localChanges, errors
        }

        func validate(sources: [String: Source]) throws {
            try identity.validate(sources: sources.mapValues(\.identity))
            let owner = identity.source.flatMap { sources[$0] }
            try require(
                oid(oldSha) && oid(newSha) && oid(skippedSha) && newSha == owner?.newSha
                    && diffUrl == owner.flatMap { LibraryUpstream.comparison($0.identity.repository, oldSha, newSha) }
                    && [
                        "personal", "error", "unchanged", "missing", "deleted", "moved", "first-review", "changed",
                        "skipped",
                    ].contains(status)
                    && ["not-applicable", "missing", "edited", "clean", "error"].contains(localStatus),
                "Invalid mapping status, revisions or comparison URL.")
            if owner == nil {
                try require(
                    status == "personal" && oldSha == nil && skippedSha == nil, "Invalid personal mapping status.")
            }
            try require(
                directories.map(\.path) == identity.upstreamDirs
                    || (directories.isEmpty && ["error", "skipped"].contains(status)),
                "Report directories do not match the mapping.")
            for directory in directories {
                try require(
                    directory.movedTo.map { owner?.identity.contains($0) == true } != false
                        && ["changed", "unchanged", "missing", "deleted", "moved"].contains(directory.status),
                    "Invalid directory status or move destination.")
                try validateChanges(directory.files)
            }
            try validateChanges(localChanges)
        }
    }

    struct Report: Decodable, Sendable {
        struct Issue: Decodable, Sendable {
            let scope: String
            let id: String
            let message: String
        }

        let version: Int
        let localSha: String?
        let sources: [Source]
        let mappings: [Mapping]
        let errors: [Issue]
        var partial: Bool {
            localSha == nil || !errors.isEmpty || sources.contains { !$0.errors.isEmpty }
                || mappings.contains { !$0.errors.isEmpty || $0.status == "error" || $0.localStatus == "error" }
        }

        func validate() throws {
            try require(oid(localSha), "Invalid report checkout revision.")
            try unique(sources.map(\.id))
            try unique(mappings.map(\.id))
            for source in sources { try source.validate() }
            let byID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
            for mapping in mappings { try mapping.validate(sources: byID) }
            for error in errors {
                switch error.scope {
                case "source": try require(byID[error.id] != nil, "Unknown source in report error.")
                case "mapping": try require(mappings.contains { $0.id == error.id }, "Unknown mapping in report error.")
                default: throw WorkflowError("Unknown report error scope.")
                }
            }
        }
    }

    struct Manifest: Decodable, Sendable {
        struct SourcePin: Decodable, Sendable {
            let identity: SourceIdentity
            let discoverySha: String

            init(from decoder: Decoder) throws {
                identity = try SourceIdentity(from: decoder)
                discoverySha = try decoder.container(keyedBy: Key.self).decode(String.self, forKey: .discoverySha)
            }

            private enum Key: String, CodingKey { case discoverySha }
        }

        struct MappingPin: Decodable, Sendable {
            let identity: MappingIdentity
            let reviewedSha: String?
            let skippedSha: String?

            init(from decoder: Decoder) throws {
                identity = try MappingIdentity(from: decoder)
                let values = try decoder.container(keyedBy: Key.self)
                reviewedSha = try values.decodeIfPresent(String.self, forKey: .reviewedSha)
                skippedSha = try values.decodeIfPresent(String.self, forKey: .skippedSha)
            }

            private enum Key: String, CodingKey { case reviewedSha, skippedSha }
        }

        let version: Int
        let sources: [SourcePin]
        let mappings: [MappingPin]

        func validate() throws {
            try unique(sources.map(\.identity.id))
            try unique(mappings.map(\.identity.id))
            let identities = Dictionary(uniqueKeysWithValues: sources.map { ($0.identity.id, $0.identity) })
            for source in sources {
                try source.identity.validate()
                try require(oid(source.discoverySha), "Invalid discovery baseline.")
            }
            for mapping in mappings {
                try mapping.identity.validate(sources: identities)
                try require(oid(mapping.reviewedSha) && oid(mapping.skippedSha), "Invalid review baseline.")
            }
        }

        func matches(_ report: Report) -> Bool {
            sources.count == report.sources.count && mappings.count == report.mappings.count
                && sources.allSatisfy { pin in
                    report.sources.contains { $0.identity == pin.identity && $0.oldSha == pin.discoverySha }
                }
                && mappings.allSatisfy { pin in
                    report.mappings.contains {
                        $0.identity == pin.identity && $0.oldSha == pin.reviewedSha
                            && ($0.status != "skipped"
                                || ($0.skippedSha != nil && $0.skippedSha == pin.skippedSha
                                    && $0.newSha == pin.skippedSha))
                    }
                }
        }
    }

    struct CheckoutPins: Equatable, Sendable {
        let head: String
        let branch: String?
        let manifestData: Data
        var digest: String { SHA256.hash(data: manifestData).map { String(format: "%02x", $0) }.joined() }

        init(head: String, branch: String?, manifestData: Data) {
            self.head = head
            self.branch = branch
            self.manifestData = manifestData
        }

        init(_ checkout: LibraryCheckout, git: GitClient = GitClient()) throws {
            let unavailable = WorkflowError(
                "The trusted skills checkout is unavailable or its manifest differs from HEAD.")
            guard LibraryCatalog.verifiesTrustedSource(checkout) else { throw unavailable }
            let manifestPath = "upstream/manifest.json"
            let data = try WorkflowDirectory.readFile(
                checkout.path + "/" + manifestPath,
                name: "trusted upstream manifest", limit: reportLimit)
            let head = try git.reviewData(["rev-parse", "--verify", "HEAD^{commit}"], in: checkout.path)
            let revision = String(decoding: head, as: UTF8.self).trimmingCharacters(in: .newlines)
            let committed = try git.reviewData(["cat-file", "blob", revision + ":" + manifestPath], in: checkout.path)
            let symbolic = try git.reviewData(
                ["symbolic-ref", "--quiet", "HEAD"], in: checkout.path, allowingOne: true)
            let ref = String(decoding: symbolic, as: UTF8.self).trimmingCharacters(in: .newlines)
            let prefix = "refs/heads/"
            guard oid(revision), data == committed, ref.isEmpty || ref.hasPrefix(prefix),
                try git.reviewData(["rev-parse", "--verify", "HEAD^{commit}"], in: checkout.path) == head,
                LibraryCatalog.verifiesTrustedSource(checkout)
            else { throw unavailable }
            self.init(
                head: revision, branch: ref.isEmpty ? nil : String(ref.dropFirst(prefix.count)), manifestData: data)
        }
    }

    enum Status: Equatable, Sendable {
        case current, partial, stale, mismatched, unavailable

        var message: String {
            switch self {
            case .current: "Report matches the trusted skills checkout."
            case .partial: "The report is partial. Review decisions require a complete report."
            case .stale: "The report is stale. Open a report for the current skills revision."
            case .mismatched: "Report sources or mappings do not match the trusted manifest."
            case .unavailable: "The trusted skills checkout or committed manifest is unavailable. Inspection only."
            }
        }
    }

    struct ImportedReport: Sendable {
        let report: Report
        let modified: Date?

        init(data: Data, modified: Date? = nil) throws {
            let report = try decode(Report.self, data: data, limit: reportLimit, name: "upstream report")
            try report.validate()
            self.report = report
            self.modified = modified
        }

        init(url: URL) throws {
            let data = try reportData(url)
            try self.init(
                data: data,
                modified: fileInfo(url.path).map {
                    Date(
                        timeIntervalSince1970: Double($0.st_mtimespec.tv_sec) + Double($0.st_mtimespec.tv_nsec)
                            / 1_000_000_000)
                })
        }

        func status(pins: CheckoutPins?) -> Status {
            guard let pins,
                let manifest = try? decode(
                    Manifest.self, data: pins.manifestData,
                    limit: reportLimit, name: "upstream manifest"), (try? manifest.validate()) != nil
            else { return .unavailable }
            guard let revision = report.localSha else { return .partial }
            guard revision == pins.head else { return .stale }
            guard manifest.matches(report) else { return .mismatched }
            return report.partial ? .partial : .current
        }
    }

    static func read(_ url: URL, limit: Int, name: String) throws -> Data {
        try require(
            url.isFileURL && url.pathExtension.lowercased() == "json"
                && !url.pathComponents.contains(".."), "Choose a local JSON file.")
        return try WorkflowDirectory.readFile(url.path, name: name, limit: limit)
    }

    static func decode<T: Decodable>(_ type: T.Type, data: Data, limit: Int, name: String) throws -> T {
        try require(data.count <= limit, "The \(name) exceeds \(limit) bytes.")
        try require(!data.contains(0) && String(data: data, encoding: .utf8) != nil, "Save the \(name) as UTF-8 JSON.")
        let decoder = JSONDecoder()
        do {
            try checkJSONKeys(data)
            let header = try decoder.decode(Version.self, from: data)
            try require(header.version == 1, "Unsupported \(name) version \(header.version). Expected version 1.")
            return try decoder.decode(type, from: data)
        } catch is DecodingError {
            throw WorkflowError("Invalid \(name) JSON for version 1.")
        }
    }

    private struct Version: Decodable { let version: Int }

    // JSONDecoder and JSONSerialization can select different values for a repeated key.
    // Scan strings followed by a colon within each object. The decoder validates the grammar.
    private static func checkJSONKeys(_ data: Data) throws {
        let bytes = Array(data)
        let decoder = JSONDecoder()
        var objects: [Set<String>?] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case 123, 91:  // { [
                try require(objects.count < 64, "Upstream JSON exceeds the nesting limit.")
                objects.append(byte == 123 ? [] : nil)
            case 125, 93:  // } ]
                if !objects.isEmpty { objects.removeLast() }
            case 34:  // "
                let start = index - 1
                while index < bytes.count && bytes[index] != 34 {
                    index += bytes[index] == 92 ? 2 : 1
                }
                guard index < bytes.count else { return }
                index += 1
                let end = index
                while index < bytes.count && [9, 10, 13, 32].contains(bytes[index]) { index += 1 }
                if index < bytes.count, bytes[index] == 58, let top = objects.indices.last, objects[top] != nil {
                    let key = try decoder.decode(String.self, from: Data(bytes[start..<end]))
                    try require(objects[top]?.insert(key).inserted == true, "Duplicate key in upstream JSON.")
                }
            default: break
            }
        }
    }

    static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw WorkflowError(message) }
    }

    static func validID(_ value: String) -> Bool { value.wholeMatch(of: /[a-z0-9][a-z0-9-]*/) != nil }

    static func oid(_ value: String?) -> Bool {
        value.map { $0.wholeMatch(of: /[0-9a-f]{40}|[0-9a-f]{64}/) != nil } ?? true
    }

    static func validMode(_ value: String) -> Bool { value.wholeMatch(of: /[0-7]{6}/) != nil }

    static func safeEditPath(_ value: String) -> Bool {
        path(value)
            && value.split(separator: "/").allSatisfy {
                let lower = $0.lowercased()
                return ![".gitmodules", ".gitattributes", ".gitignore"].contains(lower)
                    && !lower.hasPrefix(".git~") && !$0.hasSuffix(" ") && !$0.hasSuffix(".")
            }
    }

    static func path(_ value: String) -> Bool {
        !value.isEmpty && !value.contains("\\")
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && value.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git"
            }
    }

    static func comparison(_ repo: String, _ old: String?, _ new: String?) -> String? {
        guard let old, let new else { return nil }
        return "\(repo)/compare/\(old)...\(new)"
    }

    static func unique(_ values: [String]) throws {
        try require(Set(values).count == values.count, "Duplicate IDs or paths in upstream data.")
    }

    static func validateChanges(_ changes: [Change]) throws {
        try unique(changes.map(\.path))
        for change in changes { try change.validate() }
    }
}
