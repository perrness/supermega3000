import Foundation

struct ReviewComplexity: Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case type = "Types"
        case interface = "Interfaces"
        case method = "Methods"
    }

    struct Declaration {
        struct Identity: Hashable {
            let kind: Kind
            let owners: [Data]
            let name: Data
        }

        struct Content: Hashable {
            let kind: Kind
            let language: String
            let bytes: Data
        }

        let identity: Identity
        let content: Content
    }

    struct Group: Identifiable, Sendable {
        let id: ReviewFile.Group
        var lines = ReviewFile.Stats(added: 0, removed: 0)
        var linesUnavailable = 0
        var declarationsAnalyzed = 0
        var declarationsUnavailable = 0
        var added: [Kind: Int] = [:]
        var removed: [Kind: Int] = [:]
        var manifests: [ReviewFile.Key] = []
    }

    struct Checkout: Identifiable, Sendable {
        let id: String
        let groups: [Group]
    }

    // The per-side parser limits also apply. Bound the comparison-wide work
    // independently so opting into this section cannot parse an entire large PR.
    struct Budget {
        var files = 128
        var bytes = 16 * 1024 * 1024
        let deadline = ContinuousClock.now + .seconds(8)

        var available: Bool { files > 0 && bytes > 0 && ContinuousClock.now < deadline }
    }

    private static let manifestNames: Set<String> = [
        "Package.swift", "Package.resolved", "package.json", "package-lock.json", "npm-shrinkwrap.json",
        "yarn.lock", "pnpm-lock.yaml", "bun.lock", "bun.lockb", "Cargo.toml", "Cargo.lock", "go.mod", "go.sum",
        "go.work", "go.work.sum", "Gemfile", "Gemfile.lock", "Podfile", "Podfile.lock", "Cartfile", "Cartfile.resolved",
        "pyproject.toml", "requirements.txt", "Pipfile", "Pipfile.lock", "poetry.lock", "uv.lock", "setup.py",
        "setup.cfg",
        "pom.xml", "gradle.lockfile", "build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts",
        "libs.versions.toml", "build.sbt", "composer.json", "composer.lock", "mix.exs", "mix.lock",
        "pubspec.yaml", "pubspec.lock", "packages.config", "packages.lock.json", "Directory.Packages.props",
        "deno.json", "deno.jsonc", "deno.lock", "flake.nix", "flake.lock", "MODULE.bazel", "MODULE.bazel.lock",
    ]

    static func isManifest(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return manifestNames.contains(name)
            || ["csproj", "fsproj", "vbproj"].contains((name as NSString).pathExtension)
    }

    struct Changes {
        let before: [Declaration]
        let after: [Declaration]

        // Match unchanged declarations before looking for relocations.
        init(before: [Declaration], after: [Declaration]) {
            struct Exact: Hashable {
                let identity: Declaration.Identity
                let content: Declaration.Content
            }
            let exact = { (value: Declaration) in Exact(identity: value.identity, content: value.content) }
            self.before = ReviewComplexity.difference(before, after, key: exact)
            self.after = ReviewComplexity.difference(after, before, key: exact)
        }
    }

    private static func difference<Key: Hashable>(
        _ left: [Declaration], _ right: [Declaration],
        key: (Declaration) -> Key
    ) -> [Declaration] {
        var counts = right.reduce(into: [Key: Int]()) { $0[key($1), default: 0] += 1 }
        return left.filter {
            let value = key($0)
            guard let count = counts[value], count > 0 else { return true }
            counts[value] = count - 1
            return false
        }
    }

    static func count(_ files: [Changes], in group: inout Group) {
        func excess(_ left: [Declaration], _ right: [Declaration]) -> [Declaration.Identity: Int] {
            var counts = left.reduce(into: [Declaration.Identity: Int]()) { $0[$1.identity, default: 0] += 1 }
            for declaration in right { counts[declaration.identity, default: 0] -= 1 }
            return counts.filter { $0.value > 0 }
        }
        var departures = files.map { excess($0.before, $0.after) }
        var arrivals = files.map { excess($0.after, $0.before) }

        // A relocation can consume only a net removal and a net addition from
        // their respective owner/name counts. Coincidental matches between two
        // edited bodies cannot turn either edit into an added or removed declaration.
        var origins: [Declaration.Content: Int] = [:]
        var destinations: [Declaration.Content: [(file: Int, identity: Declaration.Identity)]] = [:]
        for (index, file) in files.enumerated() {
            for declaration in file.before where departures[index][declaration.identity, default: 0] > 0 {
                origins[declaration.content, default: 0] += 1
            }
            for declaration in file.after where arrivals[index][declaration.identity, default: 0] > 0 {
                destinations[declaration.content, default: []].append((index, declaration.identity))
            }
        }
        for (index, file) in files.enumerated() {
            for declaration in file.before {
                guard departures[index][declaration.identity, default: 0] > 0,
                    origins[declaration.content] == 1, let matches = destinations[declaration.content],
                    matches.count == 1, let match = matches.first, arrivals[match.file][match.identity, default: 0] > 0
                else { continue }
                departures[index][declaration.identity, default: 0] -= 1
                arrivals[match.file][match.identity, default: 0] -= 1
            }
        }
        for counts in departures {
            for (identity, count) in counts where count > 0 { group.removed[identity.kind, default: 0] += count }
        }
        for counts in arrivals {
            for (identity, count) in counts where count > 0 { group.added[identity.kind, default: 0] += count }
        }
    }
}
