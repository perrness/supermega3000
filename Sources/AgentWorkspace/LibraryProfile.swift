import Foundation

struct LibrarySkillPreference: Codable, Hashable, Sendable {
    enum Origin: String, Codable, Sendable { case personal, project }

    let origin: Origin
    let provider: LibraryProvider
    let path: String

    init(_ entry: LibraryEntry) {
        origin = entry.id.scope == .personal ? .personal : .project
        provider = entry.provider
        path = origin == .personal ? entry.id.path : entry.relativePath
    }
}

struct LibraryProfile: Codable, Equatable, Sendable {
    var client: Program?
    var pins: Set<LibrarySkillPreference> = []
    var sharing: Set<LibrarySkillPreference> = []
    var trustedSource: LibraryCheckout?

    func missing(in snapshot: LibrarySnapshot) -> [LibrarySkillPreference] {
        let found = Set(snapshot.entries.filter(\.isSkill).map(LibrarySkillPreference.init))
        return pins.union(sharing).subtracting(found).sorted { $0.path < $1.path }
    }

    func suggests(_ entry: LibraryEntry) -> Bool {
        entry.isSkill && (client.map(entry.provider.serves) ?? true)
            && (pins.isEmpty || pins.contains(LibrarySkillPreference(entry)))
    }
}

struct LibraryProfileStore: Sendable {
    private struct Record: Codable {
        let repository: LocalRepository
        var profile: LibraryProfile
    }

    private struct Catalog: Codable {
        var version = 1
        var records: [Record] = []
    }

    private let support: URL
    private let filename = "profiles.json"
    private let limit = 1024 * 1024

    init(support: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]) {
        self.support = support
    }

    func profile(for checkout: LibraryCheckout) throws -> LibraryProfile? {
        guard LibraryCatalog.verifies(checkout) else { throw WorkspaceError.stale }
        guard let location = try directory(for: checkout, create: false) else { return nil }
        return try load(location).records.first { $0.repository == checkout.repository }?.profile
    }

    func update(
        _ checkout: LibraryCheckout, trusting source: LibraryCheckout? = nil, _ change: (inout LibraryProfile) -> Void
    ) throws -> LibraryProfile {
        guard LibraryCatalog.verifies(checkout), source.map(LibraryCatalog.verifiesTrustedSource) ?? true,
            let location = try directory(for: checkout, trusting: source, create: true)
        else {
            throw WorkspaceError.stale
        }
        return try location.locked {
            var catalog = try load(location)
            let repository = checkout.repository
            let current = catalog.records.first { $0.repository == repository }
            var profile = current?.profile ?? LibraryProfile()
            change(&profile)
            if let source { profile.trustedSource = source }
            if let source = profile.trustedSource, overlaps(location.path, source) {
                throw WorkflowError("Library profile storage overlaps the trusted skills checkout.")
            }
            catalog.records.removeAll { $0.repository == repository }
            if profile != LibraryProfile() {
                catalog.records.append(Record(repository: repository, profile: profile))
            }
            let data = try JSONEncoder().encode(catalog)
            guard data.count <= limit else { throw WorkflowError("Library profiles exceed the local storage limit.") }
            guard LibraryCatalog.verifies(checkout) else { throw WorkspaceError.stale }
            _ = try location.publish(data, as: filename, replace: true)
            return profile
        }
    }

    private func load(_ location: WorkflowDirectory) throws -> Catalog {
        guard let data = try location.read(filename, limit: limit) else { return Catalog() }
        guard let catalog = try? JSONDecoder().decode(Catalog.self, from: data), catalog.version == 1,
            Set(catalog.records.map(\.repository)).count == catalog.records.count,
            catalog.records.allSatisfy({ record in
                record.profile.client != .shell && record.profile.sharing.allSatisfy { $0.origin == .project }
            })
        else { throw WorkflowError("Invalid or unsupported Library profiles at \(location.path)/\(filename).") }
        return catalog
    }

    private func directory(
        for checkout: LibraryCheckout, trusting source: LibraryCheckout? = nil, create: Bool
    ) throws -> WorkflowDirectory? {
        let folder = "Library Profiles-v1"
        let supportParent = try physicalPath(support.deletingLastPathComponent().path)
        let supportPath = supportParent + "/" + support.lastPathComponent
        let parent = try fileInfo(supportPath) == nil ? supportPath : physicalPath(supportPath)
        let root = parent + "/Agent Workspace"
        let path = root + "/" + folder
        guard !overlaps(path, checkout) else {
            throw WorkflowError("Library profile storage overlaps the project checkout.")
        }
        if let source, overlaps(path, source) {
            throw WorkflowError("Library profile storage overlaps the trusted skills checkout.")
        }
        if create, try fileInfo(parent) == nil {
            _ = try WorkflowDirectory(name: support.lastPathComponent, under: supportParent, create: true)
        }
        guard try fileInfo(parent) != nil,
            let app = try WorkflowDirectory(name: "Agent Workspace", under: parent, create: create),
            let location = try app.child(folder, create: create)
        else { return nil }
        guard let info = try fileInfo(location.path), info.st_mode & 0o077 == 0 else {
            throw WorkflowError("Library profile storage must be private to your Mac user.")
        }
        return location
    }

    private func overlaps(_ path: String, _ checkout: LibraryCheckout) -> Bool {
        overlaps(path, checkout.path, identity: checkout.directory)
            || overlaps(path, checkout.repository.path, identity: checkout.repository.directory)
    }

    private func overlaps(_ path: String, _ checkout: String, identity: DirectoryID) -> Bool {
        if containsPath(path, checkout) { return true }
        var ancestor = path
        while ancestor != "/" {
            if containsPath(checkout, ancestor)
                || (try? DirectoryID(ancestor)) == identity
            {
                return true
            }
            ancestor = (ancestor as NSString).deletingLastPathComponent
        }
        return false
    }
}
