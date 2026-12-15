import Darwin
import Foundation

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

    func destination(for task: WorkspaceTask) throws -> String {
        try root + "/Worktrees/" + task.workspaceName
    }

    func containsWorktreePath(_ directory: URL) -> Bool {
        guard let root = try? root, let path = try? physicalPath(directory.path) else { return false }
        return containsPath(root + "/Worktrees", path)
    }

    func checkLocation(of repository: LocalRepository) throws {
        let root = try root
        guard !containsPath(repository.path, root), !containsPath(root, repository.path) else {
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

    func checkDestination(_ path: String, reserve: Bool) throws {
        let parent = try root + "/Worktrees"
        if try privateDirectory(root, create: false) {
            _ = try privateDirectory(parent, create: reserve)
        }
        guard try fileInfo(path) == nil, !reserve || mkdir(path, 0o700) == 0 else {
            throw WorkspaceError("The destination is occupied or unavailable: \(path). Inspect it manually.")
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
            Set(catalog.worktrees.map(\.task)).count == catalog.worktrees.count,
            Set(catalog.worktrees.map(\.path)).count == catalog.worktrees.count,
            Set(catalog.worktrees.map(\.id)).count == catalog.worktrees.count
        else { throw invalid }
        for tree in catalog.worktrees {
            let prefix = tree.task.workspaceBranch
            guard WorkspaceTask(metadata: tree.task.id) == tree.task,
                tree.path == root + "/Worktrees/" + tree.task.workspaceName,
                tree.branch == prefix
                    || (tree.branch.hasPrefix(prefix + "-")
                        && tree.branch.dropFirst(prefix.count + 1).wholeMatch(of: /[1-9][0-9]*/) != nil),
                tree.branch != tree.base.name
            else { throw invalid }
            try checkLocation(of: tree.repository)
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
