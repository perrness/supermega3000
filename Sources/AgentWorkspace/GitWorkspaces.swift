import Foundation

// Use the same isolation as tmux start/stop so a new pane cannot race the last removal check.
extension SessionManager {
    func catalog() throws -> WorkspaceCatalog { try store.load() }

    func repository(at url: URL) throws -> LocalRepository { try git.repository(at: url) }

    func setMapping(_ key: MappingKey, to repository: LocalRepository?) throws -> WorkspaceCatalog {
        if let repository {
            try repository.verify()
            try store.checkLocation(of: repository)
        }
        return try store.update { catalog in
            catalog.mappings.removeAll { $0.key == key }
            if let repository { catalog.mappings.append(RepositoryMapping(key: key, repository: repository)) }
        }
    }

    func preview(task: WorkspaceTask, at url: URL, expecting saved: LocalRepository? = nil) throws -> WorkspacePreview {
        let repository = try git.repository(at: url, expecting: saved)
        try store.checkLocation(of: repository)
        let path = try store.destination(for: task)
        let trees = try git.trees(in: repository)
        guard !trees.contains(where: { containsPath($0.path, path) || containsPath(path, $0.path) }) else {
            throw WorkspaceError("The destination overlaps a registered checkout. Inspect Git worktrees first.")
        }
        try store.checkDestination(path, reserve: false)
        let branches = try git.branches(in: repository)
        guard !branches.isEmpty else { throw WorkspaceError("This repository has no committed local base branches.") }
        // Default macOS volumes also collide on loose refs that differ only in case.
        let names = Set(branches.map { $0.name.lowercased() })
        var name = task.workspaceBranch
        var number = 1
        while names.contains(name) {
            if let existing = trees.first(where: { $0.branch?.lowercased() == name }) {
                throw WorkspaceError("Branch \(name) is already in use at \(existing.path). Inspect it manually.")
            }
            number += 1
            name = "\(task.workspaceBranch)-\(number)"
        }
        guard !trees.contains(where: { $0.branch?.lowercased() == name }), !names.contains("aw"),
            !names.contains(where: { $0.hasPrefix(name + "/") })
        else { throw WorkspaceError("The branch \(name) conflicts with an existing ref. Inspect local branches.") }
        return WorkspacePreview(task: task, repository: repository, bases: branches, branch: name, path: path)
    }

    func create(_ preview: WorkspacePreview, from base: LocalBranch) throws -> WorkspaceCatalog {
        let repository = preview.repository
        try store.checkLocation(of: repository)
        guard preview.bases.contains(base), preview.path == (try store.destination(for: preview.task))
        else { throw WorkspaceError.changed }
        return try store.update { catalog in
            if let saved = catalog.workspace(for: preview.task) {
                guard saved.repository == repository, saved.base == base, saved.branch == preview.branch,
                    try status(of: saved).problem == nil
                else { throw WorkspaceError.changed }
                return
            }
            guard !catalog.worktrees.contains(where: { $0.path == preview.path }) else { throw WorkspaceError.changed }
            let fresh = try self.preview(
                task: preview.task, at: URL(fileURLWithPath: repository.path), expecting: repository)
            guard fresh.bases.contains(base), fresh.branch == preview.branch, fresh.path == preview.path else {
                throw WorkspaceError.changed
            }
            try store.checkDestination(fresh.path, reserve: true)
            do {
                let directory = try DirectoryID(fresh.path)
                try git.add(fresh, from: base)
                let admin = try git.adminDirectory(at: fresh.path, in: repository)
                let tree = ManagedWorktree(
                    id: UUID(), task: fresh.task, repository: repository, base: base, branch: fresh.branch,
                    path: fresh.path, directory: directory, admin: try DirectoryID(admin))
                let state = try status(of: tree)
                guard state.tip == base.tip, state.problem == nil else { throw WorkspaceError.changed }
                catalog.worktrees.append(tree)
            } catch {
                throw WorkspaceError(
                    "Could not confirm creation. Inspect \(fresh.branch) and \(fresh.path) with Git before retrying. No cleanup was attempted."
                )
            }
        }
    }

    // A slow status read must not queue an attach-only Resume behind Git.
    nonisolated func inspect(_ tree: ManagedWorktree) async throws -> WorktreeStatus {
        try Task.checkCancellation()
        guard try store.load().workspace(for: tree.task) == tree else { throw WorkspaceError.changed }
        return try status(of: tree)
    }

    nonisolated func status(of tree: ManagedWorktree, forRemoval: Bool = false) throws -> WorktreeStatus {
        let repository = try git.repository(at: URL(fileURLWithPath: tree.repository.path), expecting: tree.repository)
        let registrations = try git.trees(in: repository)
        let linked = registrations.dropFirst()
        let matches = linked.filter { $0.path == tree.path }
        guard matches.count == 1, let entry = matches.first, !entry.prunable else {
            if let moved = linked.first(where: { $0.branch == tree.branch && $0.path != tree.path }) {
                throw WorkspaceError("Git now reports \(tree.branch) at \(moved.path). Inspect the move manually.")
            }
            throw WorkspaceError.stale
        }
        guard try DirectoryID(tree.path) == tree.directory,
            let link = try fileInfo(tree.path + "/.git"), link.st_mode & S_IFMT == S_IFREG
        else { throw WorkspaceError.stale }
        let admin = try git.adminDirectory(at: tree.path, in: repository)
        guard admin.hasPrefix(repository.path + "/.git/worktrees/"), try DirectoryID(admin) == tree.admin else {
            throw WorkspaceError.stale
        }
        let branches = try git.branches(in: repository)
        let base = branches.first { $0.name == tree.base.name }
        let operations = [
            "index.lock", "HEAD.lock", "MERGE_HEAD", "REVERT_HEAD", "CHERRY_PICK_HEAD", "BISECT_LOG",
            "rebase-apply", "rebase-merge", "sequencer",
        ]
        var problem: String?
        if entry.branch != tree.branch || !branches.contains(LocalBranch(name: tree.branch, tip: entry.tip))
            || registrations.filter({ $0.branch == tree.branch }).count != 1
        {
            problem = "Expected the original branch \(tree.branch). Check the linked checkout."
        } else if entry.locked {
            problem = "This worktree is locked in Git."
        } else if try operations.contains(where: { try fileInfo(admin + "/" + $0) != nil }) {
            problem = "A Git operation is in progress. Finish it manually."
        } else if let base {
            if base.tip != tree.base.tip, try !git.isAncestor(tree.base.tip, of: base.tip, in: repository) {
                problem = "The local base \(base.name) no longer contains the selected starting commit."
            }
        } else {
            problem = "The local base \(tree.base.name) is missing or no longer a branch."
        }
        let integrated = try base.map { try git.isAncestor(entry.tip, of: $0.tip, in: repository) }
        if forRemoval, problem == nil, integrated == true { try git.verifyContents(at: tree.path) }
        return WorktreeStatus(
            workspace: tree, actualBranch: entry.branch, tip: entry.tip, baseTip: base?.tip,
            changes: try git.changes(at: tree.path), integrated: integrated, problem: problem)
    }

    func remove(_ confirmed: WorktreeStatus) throws -> WorkspaceCatalog {
        let tree = confirmed.workspace
        if let block = confirmed.removalBlock { throw WorkspaceError(block) }
        return try store.update { catalog in
            guard catalog.workspace(for: tree.task) == tree else { throw WorkspaceError.changed }
            try requireUnused(tree)
            let current = try status(of: tree, forRemoval: true)
            if let block = current.removalBlock { throw WorkspaceError(block) }
            guard current == confirmed else { throw WorkspaceError.changed }
            do {
                try git.remove(tree)
                guard try fileInfo(tree.path) == nil,
                    try !git.trees(in: tree.repository).contains(where: { $0.path == tree.path }),
                    try git.branches(in: tree.repository).contains(LocalBranch(name: tree.branch, tip: current.tip))
                else { throw WorkspaceError.uncertain }
            } catch {
                throw WorkspaceError(
                    "Git removal could not be confirmed. Inspect \(tree.path) and \(tree.branch) manually.")
            }
            catalog.worktrees.removeAll { $0.id == tree.id }
        }
    }

    func forget(_ tree: ManagedWorktree) throws -> WorkspaceCatalog {
        try store.update { catalog in
            guard catalog.workspace(for: tree.task) == tree else { throw WorkspaceError.changed }
            catalog.worktrees.removeAll { $0.id == tree.id }
        }
    }
}
