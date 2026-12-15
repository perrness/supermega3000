import Darwin
import Foundation

struct WorkspaceError: LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }

    static let stale = WorkspaceError(
        "The repository or worktree moved, disappeared or was replaced. Check the saved paths. Nothing was recreated.")
    static let changed = WorkspaceError("The workspace changed. Refresh and review it again.")
    static let uncertain = WorkspaceError("Git could not verify this workspace. Inspect the repository manually.")
    static let inUse = WorkspaceError("A running pane uses this worktree. Stop it first. Detaching is not enough.")
    static let sessions = WorkspaceError("Could not verify all live panes. Check tmux and refresh before removing.")
}

struct MappingKey: Hashable, Codable, Sendable {
    let cloudID: UUID
    let projectID: UInt64
    let componentID: UInt64?
}

extension JiraProject {
    func key(componentID: UInt64? = nil) -> MappingKey {
        MappingKey(cloudID: cloudID, projectID: project.id, componentID: componentID)
    }
}

struct RepositoryMapping: Codable, Sendable {
    let key: MappingKey
    let repository: LocalRepository
}

enum RepositorySuggestion: Equatable {
    case missing, conflict
    case project(LocalRepository)
    case component(LocalRepository)

    var repository: LocalRepository? {
        switch self {
        case .project(let repo), .component(let repo): repo
        case .missing, .conflict: nil
        }
    }

    var description: String {
        switch self {
        case .project(let repo): "Project suggestion: \(repo.path)"
        case .component(let repo): "Component suggestion: \(repo.path)"
        case .missing: "No matching mapping. Choose a trusted repository."
        case .conflict: "Components map to different repositories. Choose one."
        }
    }
}

struct WorkspaceCatalog: Codable, Sendable {
    var mappings: [RepositoryMapping] = []
    var worktrees: [ManagedWorktree] = []

    func suggestion(for project: JiraProject) -> RepositorySuggestion {
        let keys = Set(project.components.map { project.key(componentID: $0.id) })
        let matches = Set(mappings.filter { keys.contains($0.key) }.map(\.repository))
        if matches.count > 1 { return .conflict }
        if let match = matches.first { return .component(match) }
        if let match = mappings.first(where: { $0.key == project.key() }) { return .project(match.repository) }
        return .missing
    }

    func workspace(for task: WorkspaceTask) -> ManagedWorktree? {
        worktrees.first { $0.task == task }
    }
}

// Resolve /tmp and other aliases consistently with Git. Foundation may shorten /private/tmp back to /tmp.
func physicalPath(_ path: String) throws -> String {
    guard path.hasPrefix("/"), !path.utf8.contains(0), let buffer = realpath(path, nil) else {
        throw WorkspaceError.stale
    }
    defer { free(buffer) }
    guard let result = String(validatingCString: buffer) else { throw WorkspaceError.stale }
    return result
}

func containsPath(_ directory: String, _ path: String) -> Bool {
    path == directory || path.hasPrefix(directory == "/" ? "/" : directory + "/")
}

// fileExists follows dangling links and also returns false on some access errors.
func fileInfo(_ path: String) throws -> stat? {
    var info = stat()
    guard !path.utf8.contains(0) else { throw WorkspaceError.stale }
    if lstat(path, &info) == 0 { return info }
    if errno == ENOENT { return nil }
    throw WorkspaceError.stale
}

struct DirectoryID: Hashable, Codable, Sendable {
    let device: dev_t
    let inode: ino_t
    let created: Int
    let nanoseconds: Int

    init(_ path: String) throws {
        guard let info = try fileInfo(path), info.st_mode & S_IFMT == S_IFDIR,
            try physicalPath(path) == path
        else { throw WorkspaceError.stale }
        device = info.st_dev
        inode = info.st_ino
        created = info.st_birthtimespec.tv_sec
        nanoseconds = info.st_birthtimespec.tv_nsec
    }
}

struct LocalRepository: Hashable, Codable, Sendable {
    let path: String
    let directory: DirectoryID
    let gitDirectory: DirectoryID

    init(path: String) throws {
        self.path = path
        directory = try DirectoryID(path)
        gitDirectory = try DirectoryID(path + "/.git")
    }

    func verify() throws {
        guard try LocalRepository(path: path) == self else { throw WorkspaceError.stale }
    }
}

struct LocalBranch: Hashable, Codable, Sendable {
    let name: String
    let tip: String
}

extension WorkspaceTask {
    // The full task ID joins records and sessions. Keep the shell prompt and Git ref readable.
    var workspaceName: String { isJira ? "jira-" + id.suffix(20) : id.lowercased() }
    var workspaceBranch: String { "aw/" + workspaceName }
}

struct WorkspacePreview: Sendable {
    let task: WorkspaceTask
    let repository: LocalRepository
    let bases: [LocalBranch]
    let branch: String
    let path: String
}

struct ManagedWorktree: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let task: WorkspaceTask
    let repository: LocalRepository
    let base: LocalBranch
    let branch: String
    let path: String
    let directory: DirectoryID
    let admin: DirectoryID

    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
}

struct WorktreeStatus: Equatable, Sendable {
    let workspace: ManagedWorktree
    let actualBranch: String?
    let tip: String
    let baseTip: String?
    let changes: Set<String>
    let integrated: Bool?
    let problem: String?

    var changeSummary: String { changes.isEmpty ? "Clean" : changes.sorted().joined(separator: ", ") }
    var integrationSummary: String {
        switch integrated {
        case true: "Reachable from \(workspace.base.name)"
        case false: "Not merged into \(workspace.base.name)"
        case nil: "Unknown integration with \(workspace.base.name)"
        }
    }

    var removalBlock: String? {
        if let problem { return problem }
        if !changes.isEmpty { return "Preserve all changes and ignored files before removing." }
        if integrated != true { return "The worktree tip must be reachable from \(workspace.base.name)." }
        return nil
    }
}
