import Darwin
import Foundation

struct ReviewCheckpoint: Codable, Equatable, Sendable {
    struct Scope: Codable, Equatable, Sendable {
        let task: String
        let session: UUID?
        let path: Data
        let directory: DirectoryID
        let admin: DirectoryID
        let repository: LocalRepository
        let branch: Data?
        let detachedHead: String?
        let baseRef: Data?
        let mergeBase: String?
        let includeWorkingTree: Bool

        init(_ context: ReviewContext, _ snapshot: ReviewSnapshot) {
            let target = snapshot.target
            let checkout = target.checkout
            task = context.task.id
            session = context.sessionID
            path = Data(checkout.path.utf8)
            repository = checkout.repository
            directory = checkout.managed?.directory ?? checkout.linked?.directory ?? repository.directory
            admin = checkout.managed?.admin ?? checkout.linked?.admin ?? repository.gitDirectory
            branch = target.branch.map { Data($0.utf8) }
            detachedHead = target.branch == nil ? target.head : nil
            baseRef = snapshot.branch?.request.ref
            mergeBase = snapshot.branch?.mergeBase
            includeWorkingTree = snapshot.branch?.includeWorkingTree ?? false
        }
    }

    struct Revision: Codable, Equatable, Sendable {
        let change: String
        let oldPath: Data?
        let before: ReviewBlob?
        let after: ReviewBlob?
        let lineEndings: ReviewLineEndings
        let disk: ReviewFile.DiskSide?

        init(_ file: ReviewFile) {
            change = file.change
            oldPath = file.oldName.map { Data($0.utf8) }
            before = file.before
            after = file.after
            lineEndings = file.lineEndings
            disk = file.disk
        }

        var valid: Bool {
            [before, after, disk?.version].compactMap { $0 }.allSatisfy {
                (try? ReviewBlob.parse(mode: Substring($0.mode), oid: Substring($0.oid))) == $0 && $0.isRegular
            } && (oldPath == nil || oldPath.flatMap { try? ReviewFile.path($0) } != nil)
        }
    }

    let scope: Scope
    let key: ReviewFile.Key
    let revision: Revision
    let viewedAt: Date
    let diskBytes: Data?

    func matches(_ file: ReviewFile) -> Bool {
        key == file.key && revision == Revision(file) && file.problem == nil
    }
}

struct ReviewCheckpointStore: Sendable {
    static let diskLimit = 64 * 1024
    private static let storeLimit = 4 * 1024 * 1024
    private static let countLimit = 512
    private static let lifetime: TimeInterval = 30 * 24 * 60 * 60
    private static let folder = "ReviewCheckpoints-v1"
    private static let name = "checkpoints.json"

    private struct Catalog: Codable {
        var version = 1
        var entries: [ReviewCheckpoint]
    }

    let workspace: WorkspaceStore

    private func directory(create: Bool) throws -> WorkflowDirectory? {
        let root = try workspace.root
        if !create, try fileInfo(root) == nil { return nil }
        guard let directory = try WorkflowDirectory(name: Self.folder, under: root, create: create) else { return nil }
        guard let info = try fileInfo(directory.path), info.st_mode & 0o077 == 0 else {
            throw WorkspaceError("Review checkpoint storage must be private to your account.")
        }
        return directory
    }

    private func load(from directory: WorkflowDirectory) throws -> [ReviewCheckpoint] {
        guard let data = try directory.read(Self.name, limit: Self.storeLimit) else { return [] }
        let now = Date()
        guard let catalog = try? JSONDecoder().decode(Catalog.self, from: data), catalog.version == 1,
            catalog.entries.count <= Self.countLimit,
            catalog.entries.allSatisfy({
                $0.viewedAt <= now && $0.key.group != .omitted && (try? ReviewFile.path($0.key.path)) != nil
                    && $0.revision.valid && ($0.diskBytes?.count ?? 0) <= Self.diskLimit
            })
        else {
            throw WorkspaceError("Review checkpoints could not be read. Clear local review checkpoints to start again.")
        }
        return catalog.entries.filter { now.timeIntervalSince($0.viewedAt) < Self.lifetime }
            .sorted { $0.viewedAt > $1.viewedAt }
    }

    func load() throws -> [ReviewCheckpoint] {
        guard let directory = try directory(create: false) else { return [] }
        return try load(from: directory)
    }

    func save(_ checkpoint: ReviewCheckpoint?, scope: ReviewCheckpoint.Scope, key: ReviewFile.Key) throws {
        try update { entries in
            entries.removeAll { $0.scope == scope && $0.key == key }
            if let checkpoint { entries.insert(checkpoint, at: 0) }
        }
    }

    func clear() throws {
        try update(reset: true) { _ in }
    }

    private func update(reset: Bool = false, _ change: (inout [ReviewCheckpoint]) -> Void) throws {
        try workspace.locked { _ in
            guard let directory = try directory(create: true) else { throw WorkspaceError.stale }
            try directory.locked {
                var entries = reset ? [] : try load(from: directory)
                change(&entries)
                entries = Array(entries.prefix(Self.countLimit))
                let encoder = JSONEncoder()
                var bytes = try encoder.encode(Catalog(entries: entries))
                while bytes.count > Self.storeLimit && entries.count > 1 {
                    entries.removeLast(max(1, entries.count / 8))
                    bytes = try encoder.encode(Catalog(entries: entries))
                }
                guard bytes.count <= Self.storeLimit else {
                    throw WorkspaceError("The review checkpoint is too large.")
                }
                _ = try directory.publish(bytes, as: Self.name, replace: true)
            }
        }
    }
}

struct ReviewCheckpointDifference: Sendable {
    struct Side: Identifiable, Sendable {
        let title: String
        let previousPath: Data
        let currentPath: Data
        let previous: ReviewBlob?
        let current: ReviewBlob?
        var viewedLineEndings: String?
        var currentLineEndings: String?
        let patch: ReviewPatch?

        var id: String { title }
    }

    let viewedAt: Date
    let sides: [Side]
}
