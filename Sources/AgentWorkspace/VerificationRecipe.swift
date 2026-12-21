import CoreFoundation
import Foundation

struct VerificationRecipe: Equatable, Sendable {
    struct Check: Decodable, Equatable, Sendable {
        let argv: [String]
        let cwd: String

        var isValid: Bool {
            argv.first.map(VerificationRecipe.nonblank) == true
                && argv.allSatisfy { !$0.utf8.contains(0) } && VerificationRecipe.relative(cwd)
        }
    }

    struct Journey: Decodable, Equatable, Identifiable, Sendable {
        let id: String
        let goal: String
        let startingConditions: [String]
        let interactions: [String]
        let expectedOutcome: String
        let checkNames: [String]
        let artifacts: [String]
        let failurePath: Bool
        let status: String
    }

    let project: String
    let setup: [String: [String]]
    let surface: String
    let checks: [String: Check]
    let journeys: [Journey]

    init(_ data: Data) throws {
        let invalid = WorkflowError("Invalid feature map v1. Check the create-verification feature map contract.")
        guard String(data: data, encoding: .utf8) != nil,
            let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            Self.fields(root, ["version", "project", "setup", "checks", "journeys"]),
            let project = root["project"] as? String, Self.slug(project),
            let setupObject = root["setup"] as? [String: Any],
            let surface = setupObject["surface"] as? String, ["ui", "api", "cli"].contains(surface),
            let checkObjects = root["checks"] as? [String: [String: Any]], !checkObjects.isEmpty,
            checkObjects.allSatisfy({ Self.slug($0.key) && Self.fields($0.value, ["argv", "cwd"]) }),
            let journeyObjects = root["journeys"] as? [[String: Any]], (1...5).contains(journeyObjects.count),
            journeyObjects.allSatisfy({
                Self.fields(
                    $0,
                    [
                        "id", "goal", "startingConditions", "interactions", "expectedOutcome",
                        "checkNames", "artifacts", "failurePath", "status",
                    ])
                    && ($0["failurePath"] as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } == true
            })
        else { throw invalid }

        var scan = FeatureMapKeys(bytes: Array(data))
        try scan.verify()
        let lists = ["drivers", "prerequisites", "build", "data", "start", "readiness", "cleanup"]
        guard Self.fields(setupObject, lists + ["surface"]) else { throw invalid }
        var setup: [String: [String]] = [:]
        for key in lists {
            guard let list = setupObject[key] as? [String], list.allSatisfy(Self.nonblank),
                !list.isEmpty || ["drivers", "prerequisites", "build", "start"].contains(key)
            else { throw invalid }
            setup[key] = list
        }

        let decoded = try JSONDecoder().decode(Commands.self, from: data)
        guard decoded.checks.values.allSatisfy(\.isValid),
            Set(decoded.journeys.map(\.id)).count == decoded.journeys.count,
            decoded.journeys.contains(where: \.failurePath),
            decoded.journeys.allSatisfy({ journey in
                Self.slug(journey.id) && Self.nonblank(journey.goal) && Self.nonblank(journey.expectedOutcome)
                    && journey.status == "unverified"
                    && [journey.startingConditions, journey.interactions, journey.checkNames, journey.artifacts]
                        .allSatisfy { !$0.isEmpty && $0.allSatisfy(Self.nonblank) }
                    && journey.checkNames.allSatisfy { decoded.checks[$0] != nil }
                    && journey.artifacts.allSatisfy { Self.relative($0) && !Self.parts($0).isEmpty }
            })
        else { throw invalid }
        self.project = project
        self.surface = surface
        self.setup = setup
        self.checks = decoded.checks
        self.journeys = decoded.journeys
    }

    func relevant(to selection: Set<String>) -> [String] {
        var seen = Set<String>()
        return journeys.filter { selection.contains($0.id) }.flatMap(\.checkNames).filter { seen.insert($0).inserted }
    }

    static func nonblank(_ text: String) -> Bool {
        !text.utf8.contains(0) && text.contains { !$0.isWhitespace }
    }

    static func relative(_ path: String) -> Bool {
        nonblank(path) && path.utf8.first != 47 && !path.utf8.contains(92) && !parts(path).contains("..")
    }

    static func parts(_ path: String) -> [String] {
        path.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }.filter { $0 != "." }
    }

    private static func slug(_ text: String) -> Bool {
        text.utf8.count <= 57 && text.wholeMatch(of: /[a-z0-9]+(?:-[a-z0-9]+)*/) != nil
    }

    private static func fields(_ object: [String: Any], _ keys: [String]) -> Bool {
        Set(object.keys) == Set(keys)
    }

    private struct Commands: Decodable {
        let checks: [String: Check]
        let journeys: [Journey]
    }
}

// Foundation validates the JSON grammar before this scan. Inspect the original
// object fields because Foundation dictionaries collapse duplicate names.
private struct FeatureMapKeys {
    let bytes: [UInt8]
    var offset = 0

    mutating func verify() throws {
        whitespace()
        guard next == 123, !bytes.contains(0) else {
            throw WorkflowError("Save the feature map as a UTF-8 JSON object.")
        }
        try value(depth: 0)
        whitespace()
        guard offset == bytes.count else { throw WorkflowError("Unexpected bytes after the feature map.") }
    }

    private var next: UInt8 { offset < bytes.count ? bytes[offset] : 0 }

    private mutating func whitespace() {
        while [9, 10, 13, 32].contains(next) { offset += 1 }
    }

    private mutating func string() -> Data {
        let start = offset
        offset += 1
        while next != 34 && next != 0 {
            offset += next == 92 ? 2 : 1
        }
        offset += 1
        return Data(bytes[start..<offset])
    }

    private mutating func value(depth: Int) throws {
        whitespace()
        switch next {
        case 123, 91:
            let object = next == 123
            let end: UInt8 = object ? 125 : 93
            offset += 1
            whitespace()
            var seen = Set<String>()
            while next != end {
                var key = ""
                if object {
                    key = try JSONDecoder().decode(String.self, from: string())
                    guard seen.insert(key).inserted else { throw WorkflowError("Duplicate feature map field \(key).") }
                    whitespace()
                    offset += 1
                }
                whitespace()
                let start = offset
                try value(depth: depth + 1)
                if depth == 0 && key == "version", bytes[start..<offset].elementsEqual([49]) == false {
                    throw WorkflowError("The feature map version must be integer 1.")
                }
                whitespace()
                if next == 44 {
                    offset += 1
                    whitespace()
                    guard next != end else { throw WorkflowError("Remove trailing commas from the feature map.") }
                } else if next != end {
                    throw WorkflowError("Invalid JSON separator in the feature map.")
                }
            }
            offset += 1
        case 34:
            _ = string()
        default:
            while next != 0 && ![9, 10, 13, 32, 44, 93, 125].contains(next) { offset += 1 }
        }
    }
}

struct VerificationSource: Equatable, Identifiable, Sendable {
    let entry: LibraryEntry
    let path: String
    let data: Data
    let recipe: VerificationRecipe
    var id: LibraryEntry.ID { entry.id }
}

struct VerificationCatalog: Equatable, Sendable {
    let profile: LibraryProfile?
    let sources: [VerificationSource]
    let problems: [String]

    init(checkout: LibraryCheckout, library: LibraryCatalog, profiles: LibraryProfileStore) throws {
        profile = try profiles.profile(for: checkout)
        let snapshot = library.scan(checkout: checkout)
        var sources: [VerificationSource] = []
        var problems: [String] = []
        for entry in snapshot.entries
        where (profile ?? LibraryProfile()).suggests(entry)
            && entry.declaredSkillName?.hasPrefix("verify-") == true
        {
            do {
                guard let file = try LibraryCatalog.verificationFeatureMap(entry) else { continue }
                let recipe = try VerificationRecipe(file.data)
                let installedFolder = (entry.id.path as NSString).deletingLastPathComponent as NSString
                guard "verify-" + recipe.project == entry.declaredSkillName,
                    installedFolder.lastPathComponent == entry.declaredSkillName
                else { throw WorkflowError("The feature map project does not match its installed verification skill.") }
                sources.append(.init(entry: entry, path: file.path, data: file.data, recipe: recipe))
            } catch {
                problems.append("\(entry.sourcePath) — \(error.localizedDescription)")
            }
        }
        self.sources = sources
        self.problems = problems
    }
}
