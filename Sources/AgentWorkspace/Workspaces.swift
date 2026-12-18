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
    // Optional for catalogs written before repository selection was introduced.
    var activeRepository: LocalRepository?
    var recentRepositories: [LocalRepository]?

    mutating func select(_ repository: LocalRepository?) {
        activeRepository = repository
        if let repository { remember(repository) }
    }

    mutating func remember(_ repository: LocalRepository) {
        let others = (recentRepositories ?? []).filter { $0.path != repository.path }
        // Detached sessions and saved issue tasks may still refer to an older checkout.
        recentRepositories = [repository] + others
    }

    var repositories: [LocalRepository] {
        var paths = Set<String>()
        return ((recentRepositories ?? []) + worktrees.map(\.repository) + mappings.map(\.repository))
            .filter { paths.insert($0.path).inserted }
    }

    func suggestion(for project: JiraProject) -> RepositorySuggestion {
        let keys = Set(project.components.map { project.key(componentID: $0.id) })
        let matches = Set(mappings.filter { keys.contains($0.key) }.map(\.repository))
        if matches.count > 1 { return .conflict }
        if let match = matches.first { return .component(match) }
        if let match = mappings.first(where: { $0.key == project.key() }) { return .project(match.repository) }
        return .missing
    }

    func workspace(for task: WorkspaceTask, in repository: LocalRepository? = nil) -> ManagedWorktree? {
        let matches = worktrees.filter { (repository == nil || $0.repository == repository) && $0.matches(task) }
        return matches.count == 1 ? matches.first : nil
    }

    func workspace(for session: WorkspaceSession) -> ManagedWorktree? {
        guard let id = session.worktreeID else { return nil }
        return worktrees.first { $0.id == id && $0.path == session.directory.path && $0.matches(session.task) }
    }

    func repository(for task: WorkspaceTask) -> LocalRepository? {
        guard task.repositoryID != nil else { return nil }
        return repositories.first(where: task.belongs)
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
        self.init(stat: info)
    }

    init(descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw WorkspaceError.stale
        }
        self.init(stat: info)
    }

    private init(stat info: stat) {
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

    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
    var name: String { url.lastPathComponent }

    func destination(for name: String) -> String {
        let prefix = GitName.slug(self.name)
        let folder = "\(prefix.isEmpty ? "repo" : prefix)-\(name)"
        return url.deletingLastPathComponent().appendingPathComponent(folder, isDirectory: true).path
    }
}

struct LocalBranch: Hashable, Codable, Sendable {
    enum Remote: String, Codable, Sendable { case origin }

    let name: String
    let tip: String
    // Older worktrees always used refs/heads, even for a local branch named "origin/main".
    var remote: Remote?

    var label: String { remote == nil ? name : "origin/\(name)" }
}

extension WorkspaceTask {
    // Retain the original names for existing associations and issues without visible text.
    var workspaceName: String {
        if isJira { return "jira-" + source.id.suffix(20) }
        if isGitHub { return "github-" + source.id.suffix(20) }
        return source.id.lowercased()
    }

    func suggestedName(key: String? = nil, title: String? = nil) -> String {
        if let key, let title {
            let slug = GitName.slug("\(key)-\(title)")
            return slug.isEmpty ? workspaceName : slug
        }
        if isIssue { return workspaceName }
        if isRepository { return "01-new-task" }
        return GitName.slug("\(source.id.suffix(2))-\(self.title)")
    }
}

enum GitName {
    // One bounded path component for both Git refs and sibling directories.
    static func slug(_ text: String) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
        var result = ""
        var separator = false
        for byte in folded.utf8 {
            guard (97...122).contains(byte) || (48...57).contains(byte) else {
                separator = !result.isEmpty
                continue
            }
            guard result.utf8.count + (separator ? 2 : 1) <= 80 else { break }
            if separator { result.append("-") }
            result.unicodeScalars.append(UnicodeScalar(byte))
            separator = false
        }
        return result
    }

    static func valid(_ value: String) -> Bool { !value.isEmpty && value == slug(value) }
}

struct RepositorySnapshot: Sendable {
    let repository: LocalRepository
    let branches: [LocalBranch]
    let trees: [GitClient.Tree]
    let originID: Data?
    let originBranches: [LocalBranch]

    var current: LocalBranch? {
        guard let first = trees.first else { return nil }
        return branches.first { $0.name == first.branch && $0.tip == first.tip }
    }

    var main: LocalBranch? {
        branches.first { $0.name == "main" } ?? originBranches.first { $0.name == "main" }
    }

    var choices: [LocalBranch] {
        let local = Set(branches.map(\.name))
        return branches + originBranches.filter { !local.contains($0.name) }
    }

    var headLabel: String {
        if let branch = trees.first?.branch { return branch }
        return "Detached HEAD \(trees.first?.tip.prefix(10) ?? "")"
    }

    func otherCheckout(of branch: LocalBranch) -> String? {
        trees.dropFirst().first { $0.branch == branch.name }?.path
    }

    func fetchOrigin(for base: LocalBranch, latest: Bool) throws -> Data? {
        guard (base.remote == nil ? branches : originBranches).contains(base) else { throw WorkspaceError.changed }
        guard latest || base.remote != nil else { return nil }
        guard let originID else { throw WorkspaceError("No origin is configured for this repository.") }
        return originID
    }

    func change(to base: LocalBranch, latest: Bool, newName: String? = nil) throws -> BranchChange {
        guard let current else { throw WorkspaceError("Switching requires a committed current branch.") }
        if newName == nil, let path = otherCheckout(of: base) {
            throw WorkspaceError("\(base.name) is already checked out at \(path).")
        }
        let target = try newName.map { try branch(for: $0, worktree: false) } ?? base.name
        return try BranchChange(
            repository: repository, current: current, base: base, fetchOrigin: fetchOrigin(for: base, latest: latest),
            newName: newName, branch: target)
    }

    func branch(for name: String, worktree: Bool) throws -> String {
        guard GitName.valid(name) else { throw WorkspaceError("Enter a name with letters or numbers.") }
        let names = Set(branches.map { $0.name.lowercased() })
        let prefix = "aw/" + name
        var candidate = prefix
        var number = 1
        while names.contains(candidate) {
            if worktree, let existing = trees.dropFirst().first(where: { $0.branch?.lowercased() == candidate }) {
                throw WorkspaceError("Branch \(candidate) is already in use at \(existing.path). Choose another name.")
            }
            number += 1
            candidate = "\(prefix)-\(number)"
        }
        guard !trees.contains(where: { $0.branch?.lowercased() == candidate }), !names.contains("aw"),
            !names.contains(where: { $0.hasPrefix(candidate + "/") })
        else { throw WorkspaceError("The branch \(candidate) conflicts with an existing ref. Choose another name.") }
        return candidate
    }

    func preview(task: WorkspaceTask, name: String) throws -> WorkspacePreview {
        let scope = WorkspaceTask(repository: repository)
        guard task.repositoryID == nil || task.repositoryID == scope.id else { throw WorkspaceError.changed }
        let branch = try branch(for: name, worktree: true)
        let path = repository.destination(for: name)
        guard !trees.contains(where: { containsPath($0.path, path) || containsPath(path, $0.path) }) else {
            throw WorkspaceError("The destination overlaps a registered checkout. Choose another name.")
        }
        guard !branches.isEmpty || !originBranches.isEmpty else {
            throw WorkspaceError("This repository has no committed base branches.")
        }
        return WorkspacePreview(
            task: task.scoped(to: scope), repository: repository, bases: branches + originBranches, name: name,
            branch: branch, path: path)
    }
}

struct BranchChange: Equatable, Sendable {
    let repository: LocalRepository
    let current: LocalBranch
    let base: LocalBranch
    let fetchOrigin: Data?
    let newName: String?
    let branch: String
}

struct WorkspacePreview: Equatable, Sendable {
    let task: WorkspaceTask
    let repository: LocalRepository
    let bases: [LocalBranch]
    let name: String
    let branch: String
    let path: String
    var fetchOrigin: Data?
}

enum LaunchPlan: Equatable, Sendable {
    case checkout(LocalRepository)
    case branch(BranchChange)
    case worktree(WorkspacePreview, base: LocalBranch)
    case saved(ManagedWorktree)

    var fetchesOrigin: Bool {
        switch self {
        case .branch(let change): change.fetchOrigin != nil
        case .worktree(let preview, _): preview.fetchOrigin != nil
        case .checkout, .saved: false
        }
    }

    var repository: LocalRepository {
        switch self {
        case .checkout(let repo): repo
        case .branch(let change): change.repository
        case .worktree(let preview, _): preview.repository
        case .saved(let tree): tree.repository
        }
    }

    var directory: URL {
        switch self {
        case .checkout, .branch: repository.url
        case .worktree(let preview, _): URL(fileURLWithPath: preview.path, isDirectory: true)
        case .saved(let tree): tree.url
        }
    }
}

struct ManagedWorktree: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let task: WorkspaceTask
    let repository: LocalRepository
    let base: LocalBranch
    let branch: String
    let path: String
    let directory: DirectoryID
    let admin: DirectoryID

    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

    // Pre-repository catalogs have only a source ID. They already record the owning checkout.
    func matches(_ candidate: WorkspaceTask) -> Bool {
        if task == candidate { return true }
        return task.source == candidate.source && (candidate.repositoryID == nil || candidate.belongs(to: repository))
    }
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
        case true: "Reachable from \(workspace.base.label)"
        case false: "Not merged into \(workspace.base.label)"
        case nil: "Unknown integration with \(workspace.base.label)"
        }
    }

    var removalBlock: String? {
        if let problem { return problem }
        if !changes.isEmpty { return "Preserve all changes and ignored files before removing." }
        if integrated != true { return "The worktree tip must be reachable from \(workspace.base.label)." }
        return nil
    }
}
