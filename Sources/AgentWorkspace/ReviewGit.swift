import Darwin
import Foundation

struct ReviewContext: Hashable, Sendable {
    let task: WorkspaceTask
    let sessionID: UUID?
    let checkout: ReviewCheckout?

    init(
        task: WorkspaceTask, repository: LocalRepository? = nil, managed: ManagedWorktree? = nil,
        session: WorkspaceSession? = nil
    ) {
        self.task = task
        sessionID = session?.id
        // A task can have both a main-checkout session and a saved worktree.
        // A missing or mismatched session association must never fall back to the other one.
        let tree = session != nil && session?.worktreeID == nil ? nil : managed
        guard let repo = repository ?? tree?.repository,
            task.repositoryID == nil || task.belongs(to: repo),
            tree == nil || (tree?.repository == repo && tree?.matches(task) == true),
            session == nil
                || (session?.task == task && session?.worktreeID == tree?.id
                    && session?.directory.path == (tree?.path ?? repo.path))
        else {
            checkout = nil
            return
        }
        checkout = ReviewCheckout(task: task, repository: repo, managed: tree)
    }
}

struct LinkedReviewCheckout: Codable, Hashable, Sendable {
    let path: String
    let directory: DirectoryID
    let admin: DirectoryID
}

struct ReviewCheckout: Codable, Hashable, Sendable {
    let task: WorkspaceTask
    let repository: LocalRepository
    let managed: ManagedWorktree?

    var linked: LinkedReviewCheckout? = nil

    var path: String { managed?.path ?? linked?.path ?? repository.path }
    var name: String { URL(fileURLWithPath: path).lastPathComponent }
}

struct ReviewTarget: Sendable {
    let checkout: ReviewCheckout
    let branch: String?
    let head: String

    var unborn: Bool { head.allSatisfy { $0 == "0" } }

    func sameBranch(as name: String?) -> Bool {
        (branch ?? "").utf8.elementsEqual((name ?? "").utf8)
    }
}

struct ReviewSnapshot: Sendable {
    let target: ReviewTarget
    let files: [ReviewFile]
    let digest: String
    let date = Date()

    var complete: Bool { !files.contains { $0.problem != nil } }
}

struct ReviewGit: Sendable {
    let store: WorkspaceStore
    let git: GitClient

    init(store: WorkspaceStore = WorkspaceStore(), git: GitClient = GitClient()) {
        self.store = store
        self.git = git
    }

    func checkout(at url: URL) throws -> ReviewCheckout {
        guard url.isFileURL, !url.path.utf8.contains(0), !url.pathComponents.contains("..") else {
            throw WorkspaceError.stale
        }
        let fd = open(url.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw WorkspaceError("Choose the checkout directly, without links or aliases.") }
        defer { close(fd) }
        let path = try physicalPath(url.path)
        let catalog = try store.load()
        if let tree = catalog.worktrees.first(where: { $0.path == path }) {
            return ReviewCheckout(task: tree.task, repository: tree.repository, managed: tree)
        }
        guard let repository = try? LocalRepository(path: path) else {
            throw WorkspaceError("Choose the root of a trusted Git repository or a saved worktree.")
        }
        try store.checkLocation(of: repository)
        if let saved = catalog.repositories.first(where: { $0.path == path }), saved != repository {
            throw WorkspaceError.stale
        }
        return ReviewCheckout(task: WorkspaceTask(repository: repository), repository: repository, managed: nil)
    }

    func inspect(_ checkout: ReviewCheckout) throws -> ReviewTarget {
        let repository = checkout.repository
        try checkRepositoryStorage(repository)
        _ = try git.repository(at: repository.url, expecting: repository)
        let admin: String?
        if let tree = checkout.managed {
            guard checkout.linked == nil, tree.matches(checkout.task), tree.repository == repository,
                try store.load().workspace(for: tree.task, in: repository) == tree
            else { throw WorkspaceError.stale }
            let (identity, directory) = try linkedIdentity(at: tree.path, repository: repository)
            guard identity.directory == tree.directory, identity.admin == tree.admin else { throw WorkspaceError.stale }
            admin = directory
        } else if let linked = checkout.linked {
            guard checkout.task.belongs(to: repository),
                try !store.load().worktrees.contains(where: { $0.path == linked.path }),
                try allowsExternalCheckout(at: linked.path)
            else { throw WorkspaceError.stale }
            let (identity, directory) = try linkedIdentity(at: linked.path, repository: repository)
            guard identity == linked else { throw WorkspaceError.stale }
            admin = directory
        } else {
            admin = nil
        }
        if let admin { try checkStorage(admin, externalWorktree: checkout.linked?.path) }
        let entries = try git.trees(in: repository).filter { $0.path == checkout.path }
        guard entries.count == 1, let entry = entries.first, !entry.prunable else { throw WorkspaceError.stale }
        if let admin, try git.adminDirectory(at: checkout.path, in: repository) != admin {
            throw WorkspaceError.stale
        }
        return ReviewTarget(checkout: checkout, branch: entry.branch, head: entry.tip)
    }

    func checkRepositoryStorage(_ repository: LocalRepository) throws {
        let common = repository.path + "/.git"
        try store.checkLocation(of: repository)
        try repository.verify()
        guard try fileInfo(common + "/commondir") == nil else { throw WorkspaceError.stale }
        try checkStorage(common)
    }

    func allowsExternalCheckout(at path: String) throws -> Bool {
        let root = try store.root
        return !containsPath(root, path) && !containsPath(path, root)
    }

    // Only call with a path obtained from the verified repository's registrations
    // or a pinned checkout. Process and hook evidence never supplies this path.
    func linkedIdentity(at path: String, repository: LocalRepository) throws -> (LinkedReviewCheckout, String) {
        let directory = try DirectoryID(path)
        guard path != repository.path else { throw WorkspaceError.stale }
        let common = repository.path + "/.git"
        let parent = common + "/worktrees"
        let prefix = "gitdir: " + parent + "/"
        let pointer = try metadata(path + "/.git")
        let name = pointer.dropFirst(prefix.count)
        guard pointer.utf8.starts(with: prefix.utf8), !name.isEmpty, name != ".", name != "..", !name.contains("/"),
            try DirectoryID(parent).device == repository.gitDirectory.device
        else { throw WorkspaceError.stale }
        let admin = parent + "/" + name
        let identity = try DirectoryID(admin)
        guard try metadata(admin + "/commondir") == "../..",
            try metadata(admin + "/gitdir").utf8.elementsEqual((path + "/.git").utf8),
            try DirectoryID(path) == directory, try DirectoryID(admin) == identity
        else { throw WorkspaceError.stale }
        return (LinkedReviewCheckout(path: path, directory: directory, admin: identity), admin)
    }

    private func metadata(_ path: String) throws -> String {
        let data = try WorkflowDirectory.readFile(path, name: "Git metadata", limit: 4096)
        guard data.last == 10, let text = String(data: data.dropLast(), encoding: .utf8),
            !text.contains(where: \.isNewline), !text.utf8.contains(0)
        else { throw WorkspaceError.stale }
        return text
    }

    private func checkStorage(_ path: String, externalWorktree: String? = nil) throws {
        let unsafe = WorkspaceError(
            "Review requires ordinary local Git storage without config includes, redirected paths or external commands."
        )
        for name in [
            "objects", "objects/info", "objects/pack", "refs", "refs/heads", "info", "HEAD", "index", "packed-refs",
            "info/exclude", "info/attributes", "config", "config.worktree", "shallow", "worktrees",
        ] {
            if let info = try fileInfo(path + "/" + name), info.st_mode & S_IFMT == S_IFLNK { throw unsafe }
        }
        guard try fileInfo(path + "/objects/info/alternates") == nil, try fileInfo(path + "/info/grafts") == nil
        else { throw unsafe }
        guard try fileInfo(path + "/index.lock") == nil, try fileInfo(path + "/HEAD.lock") == nil else {
            throw WorkspaceError("Git is updating the checkout. Wait for it to finish, then refresh.")
        }
        for name in ["config", "config.worktree"] {
            let file = path + "/" + name
            guard let info = try fileInfo(file) else { continue }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size <= 1024 * 1024 else {
                throw unsafe
            }
            // Read keys outside the checkout before allowing repository discovery or includes.
            let keys = try git.reviewData(
                ["config", "--file", file, "--no-includes", "--name-only", "-z", "--list"], in: "/")
            for key in keys.split(separator: 0) {
                let key = String(decoding: key, as: UTF8.self).lowercased()
                if key.hasPrefix("include.") || key.hasPrefix("includeif.") || key.hasPrefix("filter.")
                    || key.hasPrefix("hook.") || key == "core.alternaterefscommand"
                {
                    throw unsafe
                }
                if key == "core.worktree" {
                    // An external worktree can name its own verified physical root.
                    guard name == "config.worktree", let externalWorktree,
                        try physicalPath(externalWorktree).utf8.elementsEqual(externalWorktree.utf8),
                        try git.reviewData(
                            ["config", "--file", file, "--no-includes", "-z", "--get-all", "core.worktree"],
                            in: "/") == Data(externalWorktree.utf8) + Data([0])
                    else { throw unsafe }
                }
            }
        }
    }

    func read(_ checkout: ReviewCheckout, reusing previous: ReviewSnapshot? = nil) throws -> ReviewSnapshot {
        let current = try inspect(checkout)
        let path = current.checkout.path
        let flags = ["--no-ext-diff", "--no-textconv", "-O/dev/null", "--ita-invisible-in-index"]
        let raw =
            flags + [
                "--raw", "--numstat", "-z", "--no-abbrev", "--find-renames", "-l256", "--ignore-submodules=none",
            ]
        let indexArgs = ["ls-files", "--stage", "-v", "-z", "--"]
        let index = try git.reviewData(indexArgs, in: path)
        // This fixed attribute pathspec has no checkout paths or user input.
        let attributeArgs = [
            "--no-literal-pathspecs", "ls-files", "-z", "--format=%(eolattr)%x09%(path)", "--",
            ":(attr:!working-tree-encoding)", ":(attr:-working-tree-encoding)", ":(exclude,attr:ident)",
        ]
        let attributes = try git.reviewData(attributeArgs, in: path)
        // With no explicit revision, diff --cached also handles the first commit on an unborn branch.
        let staged = try git.reviewData(["diff", "--cached"] + raw + ["--"], in: path)
        let intent = try git.reviewData(
            ["diff-files"] + flags
                + ["--no-renames", "--ignore-submodules=all", "--name-only", "--diff-filter=A", "-z", "--"], in: path)
        let others = try git.reviewData(["ls-files", "--others", "--exclude-standard", "-z", "--"], in: path)

        var files = try ReviewFile.changes(staged, group: .staged)
        let disk = try ReviewDisk.scan(
            path: path, index: index, attributes: ReviewLineEndings.attributes(attributes), intent: intent, others: others,
            files: &files)
        let end = try inspect(current.checkout)
        guard end.head == current.head, end.sameBranch(as: current.branch),
            try git.reviewData(indexArgs, in: path) == index,
            try git.reviewData(attributeArgs, in: path) == attributes
        else { throw WorkspaceError.changed }

        let parts = [
            current.branch ?? "", current.head, WorkflowText.hash(index), WorkflowText.hash(staged),
            WorkflowText.hash(attributes), WorkflowText.hash(intent), WorkflowText.hash(others), disk,
        ]
        if let previous, previous.target.checkout == checkout,
            previous.target.sameBranch(as: current.branch), previous.target.head == current.head
        {
            let known = Dictionary(grouping: previous.files, by: \.key)
            for index in files.indices {
                if let prior = known[files[index].key]?.first, prior.matches(files[index]) { files[index] = prior }
            }
        }
        return ReviewSnapshot(
            target: current, files: files,
            digest: try WorkflowText.hash(WorkflowText.encode(parts)))
    }

    // Validate the checkout once for a batch. Read only blobs and paths from this snapshot.
    func patches(_ ids: Set<UUID>, in snapshot: ReviewSnapshot, statsOnly: Bool = false) throws -> [UUID: ReviewPatch] {
        let target = try inspect(snapshot.target.checkout)
        guard target.head == snapshot.target.head, target.sameBranch(as: snapshot.target.branch)
        else { throw WorkspaceError.changed }
        var result: [UUID: ReviewPatch] = [:]
        for file in snapshot.files where ids.contains(file.id) {
            try Task.checkCancellation()
            do {
                result[file.id] = try patch(file, at: target.checkout.path, statsOnly: statsOnly)
            } catch let error as WorkspaceError where error == .changed || error == .stale {
                throw error
            } catch {
                result[file.id] = ReviewPatch(message: error.localizedDescription)
            }
        }
        guard result.count == ids.count else { throw WorkspaceError.changed }
        return result
    }

    private func patch(_ file: ReviewFile, at path: String, statsOnly: Bool) throws -> ReviewPatch {
        if let reason = file.problem ?? file.special { return ReviewPatch(message: reason) }
        func blob(_ version: ReviewBlob?) throws -> Data {
            guard let version else { return Data() }
            let size = try git.reviewData(["cat-file", "-s", version.oid], in: path)
            guard let count = Int(String(decoding: size.dropLast(), as: UTF8.self)), count <= ReviewPatch.limit else {
                throw ReviewPatch.tooLarge
            }
            let data = try git.reviewData(["cat-file", "blob", version.oid], in: path)
            guard data.count == count else { throw WorkspaceError.changed }
            return data
        }
        let before = try blob(file.before)
        let after: Data
        if file.group == .unstaged || file.group == .untracked {
            let disk = try ReviewDisk.read(
                file.name, under: path, limit: ReviewPatch.limit, hashLength: file.before?.oid.count ?? 64)
            guard disk.version == file.after else { throw WorkspaceError.changed }
            after = before == disk.bytes ? disk.bytes : file.lineEndings.workingBytes(disk.bytes, index: before)
        } else {
            after = try blob(file.after)
        }
        return try ReviewPatch(before, after, statsOnly: statsOnly)
    }
}
