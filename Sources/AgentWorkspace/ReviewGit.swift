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

struct ReviewCheckout: Codable, Hashable, Sendable {
    let task: WorkspaceTask
    let repository: LocalRepository
    let managed: ManagedWorktree?

    var path: String { managed?.path ?? repository.path }
    var name: String { managed?.url.lastPathComponent ?? repository.name }
}

struct ReviewTarget: Sendable {
    let checkout: ReviewCheckout
    let branch: String?
    let head: String
    let bases: [LocalBranch]

    func sameBranch(as name: String?) -> Bool {
        (branch ?? "").utf8.elementsEqual((name ?? "").utf8)
    }
}

struct ReviewSnapshot: Sendable {
    let target: ReviewTarget
    let base: LocalBranch
    let mergeBase: String
    let files: [ReviewFile]
    let checkoutID: String
    let digest: String
    let date = Date()

    var complete: Bool { !files.contains { $0.problem != nil } }
    var localChanges: Bool { files.contains { $0.group != .branch && $0.group != .omitted } }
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
        let common = repository.path + "/.git"
        try store.checkLocation(of: repository)
        try repository.verify()
        guard try fileInfo(common + "/commondir") == nil else { throw WorkspaceError.stale }
        try checkStorage(common)
        var admin = common
        if let tree = checkout.managed {
            guard tree.matches(checkout.task), tree.repository == repository,
                try store.load().workspace(for: tree.task, in: repository) == tree,
                try DirectoryID(tree.path) == tree.directory
            else { throw WorkspaceError.stale }
            // Do not let Git follow a replaced worktree pointer before checking its destination.
            let prefix = "gitdir: " + common + "/worktrees/"
            let pointer = try metadata(tree.path + "/.git")
            guard pointer.utf8.starts(with: prefix.utf8), !pointer.dropFirst(prefix.count).contains("/"),
                try DirectoryID(common + "/worktrees").device == repository.gitDirectory.device
            else { throw WorkspaceError.stale }
            admin = String(pointer.dropFirst("gitdir: ".count))
            guard try DirectoryID(admin) == tree.admin, try metadata(admin + "/commondir") == "../..",
                try metadata(admin + "/gitdir") == tree.path + "/.git"
            else { throw WorkspaceError.stale }
            try checkStorage(admin)
        }
        _ = try git.repository(at: URL(fileURLWithPath: repository.path), expecting: repository)
        if checkout.managed != nil, try git.adminDirectory(at: checkout.path, in: repository) != admin {
            throw WorkspaceError.stale
        }
        let entries = try git.trees(in: repository).filter { $0.path == checkout.path }
        guard entries.count == 1, let entry = entries.first, !entry.prunable else { throw WorkspaceError.stale }
        let bases = try git.branches(in: repository)
        guard entry.tip.contains(where: { $0 != "0" }), !bases.isEmpty else {
            throw WorkspaceError("Review needs a committed HEAD and at least one committed local base branch.")
        }
        if let branch = entry.branch {
            guard bases.contains(where: { $0.name.utf8.elementsEqual(branch.utf8) && $0.tip == entry.tip }) else {
                throw WorkspaceError.changed
            }
        }
        return ReviewTarget(checkout: checkout, branch: entry.branch, head: entry.tip, bases: bases)
    }

    private func metadata(_ path: String) throws -> String {
        let data = try WorkflowDirectory.readFile(path, name: "Git metadata", limit: 4096)
        guard data.last == 10, let text = String(data: data.dropLast(), encoding: .utf8),
            !text.contains(where: \.isNewline), !text.utf8.contains(0)
        else { throw WorkspaceError.stale }
        return text
    }

    private func checkStorage(_ path: String) throws {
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
        for file in [path + "/config", path + "/config.worktree"] {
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
                    || key.hasPrefix("hook.") || key == "core.worktree" || key == "core.alternaterefscommand"
                {
                    throw unsafe
                }
            }
        }
    }

    func read(_ checkout: ReviewCheckout, expecting previous: ReviewSnapshot? = nil) throws -> ReviewSnapshot {
        let current = try inspect(checkout)
        guard let main = current.bases.first(where: { $0.name == "main" }) else {
            throw WorkspaceError("No local main branch. Create or update main in Git, then refresh Review.")
        }
        if let previous {
            guard previous.target.checkout == checkout, current.sameBranch(as: previous.target.branch),
                current.head == previous.target.head, main == previous.base
            else { throw WorkspaceError.changed }
        }
        return try snapshot(current, base: main)
    }

    private func snapshot(_ current: ReviewTarget, base selected: LocalBranch) throws -> ReviewSnapshot {
        let path = current.checkout.path
        let common = try git.reviewData(
            ["merge-base", "--all", selected.tip, current.head], in: path, allowingOne: true)
        guard common.last == 10, let merge = String(data: common.dropLast(), encoding: .utf8),
            merge.utf8.count == current.head.utf8.count, merge.wholeMatch(of: /[0-9a-f]+/) != nil
        else { throw WorkspaceError("No unique merge base with \(selected.name). Check the local history.") }
        let flags = ["--no-ext-diff", "--no-textconv", "-O/dev/null", "--ita-invisible-in-index"]
        let raw =
            flags + [
                "--raw", "--numstat", "-z", "--no-abbrev", "--find-renames", "-l256", "--ignore-submodules=none",
            ]
        let branch = try git.reviewData(["diff-tree", "-r"] + raw + [merge, current.head, "--"], in: path)
        let indexArgs = ["ls-files", "--stage", "-v", "-z", "--"]
        let index = try git.reviewData(indexArgs, in: path)
        let staged = try git.reviewData(["diff-index", "--cached"] + raw + [current.head, "--"], in: path)
        let intent = try git.reviewData(
            ["diff-files"] + flags
                + ["--no-renames", "--ignore-submodules=all", "--name-only", "--diff-filter=A", "-z", "--"], in: path)
        let others = try git.reviewData(["ls-files", "--others", "--exclude-standard", "-z", "--"], in: path)

        var files = try ReviewFile.changes(branch, group: .branch) + ReviewFile.changes(staged, group: .staged)
        let disk = try ReviewDisk.scan(path: path, index: index, intent: intent, others: others, files: &files)
        let end = try inspect(current.checkout)
        guard end.head == current.head, end.sameBranch(as: current.branch), end.bases.contains(selected),
            try git.reviewData(indexArgs, in: path) == index
        else { throw WorkspaceError.changed }

        let checkoutID = try WorkflowText.hash(WorkflowText.encode(current.checkout))
        let parts = [
            checkoutID, current.branch ?? "", current.head, selected.name, selected.tip, merge,
            WorkflowText.hash(branch), WorkflowText.hash(index), WorkflowText.hash(staged),
            WorkflowText.hash(intent), WorkflowText.hash(others), disk,
        ]
        return ReviewSnapshot(
            target: current, base: selected, mergeBase: merge, files: files, checkoutID: checkoutID,
            digest: try WorkflowText.hash(WorkflowText.encode(parts)))
    }

    func patch(_ file: ReviewFile, in snapshot: ReviewSnapshot) throws -> ReviewPatch {
        guard snapshot.files.contains(where: { $0.id == file.id }) else { throw WorkspaceError.changed }
        if let reason = file.problem ?? file.special { return ReviewPatch(message: reason) }
        let target = try inspect(snapshot.target.checkout)
        guard target.head == snapshot.target.head, target.sameBranch(as: snapshot.target.branch),
            target.bases.contains(snapshot.base)
        else { throw WorkspaceError.changed }
        let path = target.checkout.path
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
            after = disk.bytes
        } else {
            after = try blob(file.after)
        }
        return try ReviewPatch(before, after)
    }
}
