import Darwin
import Foundation
import os

struct WorkspaceStore: Sendable {
    private let location: URL

    init(
        location: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Agent Workspace", isDirectory: true)
    ) {
        self.location = location
    }

    var root: String {
        get throws {
            try physicalPath(location.deletingLastPathComponent().path) + "/" + location.lastPathComponent
        }
    }

    func containsWorktreePath(_ directory: URL) -> Bool {
        guard let root = try? root, let path = try? physicalPath(directory.path) else { return false }
        if containsPath(root + "/Worktrees", path) { return true }
        return (try? load().worktrees.contains { containsPath($0.path, path) }) == true
    }

    func checkLocation(of repository: LocalRepository) throws {
        let root = try root
        guard repository.path.hasPrefix("/"), !repository.path.contains(where: \.isNewline),
            !repository.path.utf8.contains(0),
            repository.path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
            !containsPath(repository.path, root), !containsPath(root, repository.path)
        else {
            throw WorkspaceError("The checkout overlaps the app's workspace storage. Choose another repository.")
        }
    }

    private func privateDirectory(_ path: String, create: Bool) throws -> Bool {
        if create, mkdir(path, 0o700) != 0 && errno != EEXIST { throw WorkspaceError.stale }
        guard let info = try fileInfo(path) else { return false }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o022 == 0,
            try physicalPath(path) == path, try fileInfo(path + "/.git") == nil
        else { throw WorkspaceError.stale }
        return true
    }

    func checkDestination(_ preview: WorkspacePreview, reserve: Bool) throws {
        let path = preview.path
        let parent = preview.repository.url.deletingLastPathComponent().path
        let root = try root
        guard GitName.valid(preview.name), path == preview.repository.destination(for: preview.name),
            !containsPath(root, path), !containsPath(path, root), try privateDirectory(parent, create: false)
        else { throw WorkspaceError.changed }
        guard try fileInfo(path) == nil, !reserve || mkdir(path, 0o700) == 0 else {
            throw WorkspaceError("The destination is occupied or unavailable: \(path). Choose another name.")
        }
    }

    func load() throws -> WorkspaceCatalog {
        let root = try root
        let path = root + "/workspaces-v1.json"
        guard try privateDirectory(root, create: false), let info = try fileInfo(path) else {
            return WorkspaceCatalog()
        }
        let invalid = WorkspaceError("Cannot read the workspace catalog at \(path). Check it before making changes.")
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
            let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
            let catalog = try? JSONDecoder().decode(WorkspaceCatalog.self, from: data),
            Set(catalog.mappings.map(\.key)).count == catalog.mappings.count,
            Set(catalog.worktrees.map(\.path)).count == catalog.worktrees.count,
            Set(catalog.worktrees.map(\.id)).count == catalog.worktrees.count
        else { throw invalid }
        if let active = catalog.activeRepository { try checkLocation(of: active) }
        for repository in catalog.recentRepositories ?? [] { try checkLocation(of: repository) }
        var tasks: [LocalRepository: Set<WorkspaceTask>] = [:]
        for tree in catalog.worktrees {
            try checkLocation(of: tree.repository)
            let name: String
            if tree.path == root + "/Worktrees/" + tree.task.workspaceName {
                // Legacy checkouts stay in place, including their existing tmux and Git registrations.
                name = tree.task.workspaceName
            } else {
                let start = tree.repository.destination(for: "")
                guard tree.path.hasPrefix(start), !containsPath(root, tree.path), !containsPath(tree.path, root)
                else { throw invalid }
                name = String(tree.path.dropFirst(start.count))
                guard GitName.valid(name), tree.path == tree.repository.destination(for: name) else { throw invalid }
            }
            let prefix = "aw/" + name
            guard tasks[tree.repository, default: []].insert(tree.task.source).inserted,
                WorkspaceTask(metadata: tree.task.id) == tree.task,
                tree.task.repositoryID == nil || tree.task.belongs(to: tree.repository),
                tree.branch == prefix
                    || (tree.branch.hasPrefix(prefix + "-")
                        && tree.branch.dropFirst(prefix.count + 1).wholeMatch(of: /[1-9][0-9]*/) != nil),
                tree.base.remote != nil || tree.branch != tree.base.name
            else { throw invalid }
        }
        return catalog
    }

    // Serialize read/modify/write and managed Start vs. Remove across app instances.
    func locked<T>(_ body: (WorkspaceCatalog) throws -> T) throws -> T {
        let root = try root
        guard try privateDirectory(root, create: true) else { throw WorkspaceError.stale }
        let descriptor = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw WorkspaceError.stale }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            guard errno == EWOULDBLOCK else { throw WorkspaceError.stale }
            throw WorkspaceError("Another workspace operation is in progress. Retry when it finishes.")
        }
        // A concurrent child spawn can briefly share the open file description before exec.
        defer { flock(descriptor, LOCK_UN) }
        return try body(load())
    }

    func update(_ change: (inout WorkspaceCatalog) throws -> Void) throws -> WorkspaceCatalog {
        try locked { current in
            var catalog = current
            try change(&catalog)
            do {
                let url = URL(fileURLWithPath: try root + "/workspaces-v1.json")
                try JSONEncoder().encode(catalog).write(to: url, options: .atomic)
            } catch {
                throw WorkspaceError(
                    "Could not save the catalog. Git may already have changed. Inspect the branch and worktree manually before retrying."
                )
            }
            return catalog
        }
    }
}

// Agent runs, verification, branch changes, and managed removal hold this advisory lock
// on the checkout directory. This ties the lock to the directory identity
// across app windows and processes.
final class CheckoutReservation: Sendable {
    static let busy = WorkspaceError(
        "An agent run, verification, a branch change, or worktree removal is already using this checkout.")

    private let descriptor: OSAllocatedUnfairLock<Int32?>

    private init(_ descriptor: Int32) { self.descriptor = OSAllocatedUnfairLock(initialState: descriptor) }

    // Returns nil when the checkout is busy. The reservation lasts until release() or app exit, even if
    // the object is discarded, so losing track of it can't expose a checkout that is still in use.
    static func acquire(_ path: String, identity: DirectoryID) throws -> CheckoutReservation? {
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { throw WorkspaceError.stale }
        var reserved = false
        defer { if !reserved { close(descriptor) } }
        guard try DirectoryID(descriptor: descriptor) == identity else { throw WorkspaceError.stale }
        while flock(descriptor, LOCK_EX | LOCK_NB) == -1 {
            if errno == EINTR { continue }
            if errno == EWOULDBLOCK { return nil }
            throw WorkspaceError("The checkout could not be reserved.")
        }
        reserved = true
        return CheckoutReservation(descriptor)
    }

    func release() {
        descriptor.withLock { held in
            guard let descriptor = held else { return }
            // A concurrent child spawn can briefly inherit this open description before exec.
            flock(descriptor, LOCK_UN)
            close(descriptor)
            held = nil
        }
    }

    static func withExclusiveAccess<T>(_ path: String, identity: DirectoryID, _ body: () throws -> T) throws -> T {
        guard let reservation = try acquire(path, identity: identity) else { throw busy }
        defer { reservation.release() }
        return try body()
    }
}
