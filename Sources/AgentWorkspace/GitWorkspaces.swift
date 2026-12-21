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

    func selectRepository(at url: URL?, expecting saved: LocalRepository? = nil) throws -> WorkspaceCatalog {
        let repository = try url.map { try git.repository(at: $0, expecting: saved) }
        if let repository { try store.checkLocation(of: repository) }
        return try store.update { $0.select(repository) }
    }

    nonisolated func snapshot(_ repository: LocalRepository) throws -> RepositorySnapshot {
        try store.checkLocation(of: repository)
        _ = try git.repository(at: repository.url, expecting: repository)
        let originID = try git.originID(in: repository)
        return RepositorySnapshot(
            repository: repository, branches: try git.branches(in: repository), trees: try git.trees(in: repository),
            originID: originID,
            originBranches: originID == nil ? [] : try git.branches(in: repository, remote: .origin))
    }

    // A sidebar refresh must not queue a tmux attachment behind Git. Read each checkout
    // once, even when several sessions share it or use different linked worktrees.
    nonisolated func sessionBranches(_ sessions: [WorkspaceSession], in catalog: WorkspaceCatalog) async
        -> (labels: [UUID: String], locations: [UUID: SessionCheckoutInventory])
    {
        let groups = Dictionary(grouping: sessions) { session -> LocalRepository? in
            if session.worktreeID != nil { return catalog.workspace(for: session)?.repository }
            guard let repo = catalog.repository(for: session.task) else { return nil }
            return repo.path == session.directory.path ? repo : nil
        }
        var labels: [UUID: String] = [:]
        var locations: [UUID: SessionCheckoutInventory] = [:]
        let review = ReviewGit(store: store, git: git)
        for (repo, group) in groups {
            guard !Task.isCancelled else { break }
            guard let repo, (try? store.checkLocation(of: repo)) != nil,
                (try? git.repository(at: repo.url, expecting: repo)) != nil,
                let trees = try? git.trees(in: repo)
            else { continue }
            let safe = (try? review.checkRepositoryStorage(repo)) != nil
            let verified = trees.prefix(128).compactMap { tree -> (GitClient.Tree, LinkedReviewCheckout?)? in
                guard safe, !tree.prunable else { return nil }
                if tree.path == repo.path { return (tree, nil) }
                guard let (identity, _) = try? review.linkedIdentity(at: tree.path, repository: repo) else {
                    return nil
                }
                return (tree, identity)
            }
            for session in group {
                let path = session.directory.path
                guard let tree = trees.first(where: { $0.path == path && !$0.prunable }) else { continue }
                if let saved = catalog.workspace(for: session), (try? DirectoryID(path)) != saved.directory { continue }
                labels[session.id] = tree.branch ?? "Detached HEAD"
                let repositoryTask = WorkspaceTask(repository: repo)
                let candidates = verified.compactMap { entry, identity -> SessionCheckoutLocation? in
                    guard let prefixes = LocationPrefixes(entry.path) else { return nil }
                    let checkout: ReviewCheckout
                    if let saved = catalog.worktrees.first(where: { $0.path == entry.path }) {
                        guard saved.repository == repo, saved.directory == identity?.directory,
                            saved.admin == identity?.admin
                        else { return nil }
                        checkout = ReviewCheckout(task: saved.task, repository: repo, managed: saved)
                    } else if let identity {
                        let task =
                            session.task.repositoryID == nil ? session.task.scoped(to: repositoryTask) : session.task
                        guard task.belongs(to: repo), (try? review.allowsExternalCheckout(at: entry.path)) == true
                        else { return nil }
                        checkout = ReviewCheckout(task: task, repository: repo, managed: nil, linked: identity)
                    } else {
                        checkout = ReviewCheckout(task: repositoryTask, repository: repo, managed: nil)
                    }
                    return SessionCheckoutLocation(
                        checkout: checkout, branch: entry.branch ?? "Detached HEAD", prefixes: prefixes)
                }
                if let launch = candidates.first(where: { $0.id == path }) {
                    locations[session.id] = SessionCheckoutInventory(launch: launch, checkouts: candidates)
                }
            }
        }
        return (labels, locations)
    }

    func fetchOrigin(in repository: LocalRepository, expecting originID: Data) throws {
        try store.locked { _ in
            try store.checkLocation(of: repository)
            _ = try git.repository(at: repository.url, expecting: repository)
            try git.fetch(in: repository, expecting: originID)
        }
    }

    private func resolve(_ base: LocalBranch, in checkout: RepositorySnapshot, fetching origin: Data?) throws
        -> (RepositorySnapshot, LocalBranch)
    {
        guard try checkout.fetchOrigin(for: base, latest: origin != nil) == origin else { throw WorkspaceError.changed }
        guard let origin else { return (checkout, base) }
        try git.fetch(in: checkout.repository, expecting: origin, branch: base.name)
        let fresh = try snapshot(checkout.repository)
        guard fresh.originID == origin, let tip = fresh.originBranches.first(where: { $0.name == base.name }),
            base.remote != nil || fresh.branches.contains(base)
        else { throw WorkspaceError.changed }
        return (fresh, tip)
    }

    func switchBranch(_ change: BranchChange) throws {
        guard change.newName == nil else { throw WorkspaceError.changed }
        _ = try store.locked { _ in try prepare(change) }
    }

    // Called under the workspace lock, either explicitly or as part of Start after tool preflight.
    func prepare(_ change: BranchChange) throws -> LocalBranch {
        let repo = change.repository
        return try CheckoutReservation.withExclusiveAccess(repo.path, identity: repo.directory) {
            try prepare(change, in: repo)
        }
    }

    private func prepare(_ change: BranchChange, in repo: LocalRepository) throws -> LocalBranch {
        let initial = try snapshot(repo)
        guard try initial.change(to: change.base, latest: change.fetchOrigin != nil, newName: change.newName) == change
        else { throw WorkspaceError.changed }
        let (fresh, start) = try resolve(change.base, in: initial, fetching: change.fetchOrigin)
        guard fresh.current == change.current else { throw WorkspaceError.changed }
        if try git.operationInProgress(at: repo.path + "/.git") {
            throw WorkspaceError("A Git operation is in progress. Finish it before switching branches.")
        }
        if change.newName == nil || start != change.current {
            guard try git.changes(at: repo.path).subtracting(["Ignored"]).isEmpty else {
                throw WorkspaceError("Commit or stash local changes and untracked files first, or use a worktree.")
            }
        }
        let expected = LocalBranch(name: change.branch, tip: start.tip)
        do {
            if let name = change.newName {
                guard try fresh.branch(for: name, worktree: false) == change.branch else {
                    throw WorkspaceError.changed
                }
                try git.newBranch(change.branch, from: start, in: repo)
            } else {
                try switchBranch(to: change.base, at: start, in: fresh)
            }
        } catch let error as WorkspaceError where error == .uncertain {
            throw WorkspaceError(
                "Could not switch or update \(change.branch). Check for conflicting files and refresh.")
        }
        guard try snapshot(repo).current == expected else {
            throw WorkspaceError("Could not verify \(change.branch). Inspect the checkout before retrying.")
        }
        return expected
    }

    private func switchBranch(to target: LocalBranch, at start: LocalBranch, in checkout: RepositorySnapshot) throws {
        let repo = checkout.repository
        guard checkout.otherCheckout(of: target) == nil else { throw WorkspaceError.changed }
        if target.remote != nil {
            guard !checkout.branches.contains(where: { $0.name == target.name }) else { throw WorkspaceError.changed }
            try git.switchBranch(to: start, in: repo)
            return
        }
        // Check ancestry before leaving the user's current branch.
        if target.tip != start.tip, try !git.isAncestor(target.tip, of: start.tip, in: repo) {
            throw WorkspaceError("Cannot fast-forward \(target.name). It has local commits not on \(start.label).")
        }
        if target != checkout.current { try git.switchBranch(to: target, in: repo) }
        if target.tip != start.tip {
            guard try snapshot(repo).current == target else { throw WorkspaceError.changed }
            try git.fastForward(to: start.tip, in: repo)
        }
    }

    func preview(
        task: WorkspaceTask, at url: URL, expecting saved: LocalRepository? = nil, name: String? = nil
    ) throws -> WorkspacePreview {
        let repository = try git.repository(at: url, expecting: saved)
        let result = try snapshot(repository).preview(task: task, name: name ?? task.suggestedName())
        try store.checkDestination(result, reserve: false)
        return result
    }

    func create(_ preview: WorkspacePreview, from base: LocalBranch) throws -> WorkspaceCatalog {
        let repository = preview.repository
        try store.checkLocation(of: repository)
        guard preview.task.belongs(to: repository), preview.bases.contains(base), GitName.valid(preview.name),
            preview.path == repository.destination(for: preview.name)
        else { throw WorkspaceError.changed }
        return try store.update { catalog in
            if let saved = catalog.workspace(for: preview.task, in: repository) {
                guard preview.fetchOrigin == nil, saved.path == preview.path, saved.base == base,
                    saved.branch == preview.branch, try status(of: saved).problem == nil
                else { throw WorkspaceError.changed }
                return
            }
            guard !catalog.worktrees.contains(where: { $0.path == preview.path }) else { throw WorkspaceError.changed }
            let (checkout, start) = try resolve(base, in: snapshot(repository), fetching: preview.fetchOrigin)
            let fresh = try checkout.preview(task: preview.task, name: preview.name)
            guard fresh.bases.contains(start), fresh.branch == preview.branch, fresh.path == preview.path else {
                throw WorkspaceError.changed
            }
            try store.checkDestination(fresh, reserve: true)
            do {
                let directory = try DirectoryID(fresh.path)
                try git.add(fresh, from: start)
                let admin = try git.adminDirectory(at: fresh.path, in: repository)
                let tree = ManagedWorktree(
                    id: UUID(), task: fresh.task, repository: repository, base: start, branch: fresh.branch,
                    path: fresh.path, directory: directory, admin: try DirectoryID(admin))
                let state = try status(of: tree)
                guard state.tip == start.tip, state.problem == nil else { throw WorkspaceError.changed }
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
        guard try store.load().workspace(for: tree.task, in: tree.repository) == tree else {
            throw WorkspaceError.changed
        }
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
        let bases = tree.base.remote == nil ? branches : try git.branches(in: repository, remote: .origin)
        let base = bases.first { $0.name == tree.base.name }
        var problem: String?
        if entry.branch != tree.branch || !branches.contains(LocalBranch(name: tree.branch, tip: entry.tip))
            || registrations.filter({ $0.branch == tree.branch }).count != 1
        {
            problem = "Expected the original branch \(tree.branch). Check the linked checkout."
        } else if entry.locked {
            problem = "This worktree is locked in Git."
        } else if try git.operationInProgress(at: admin) {
            problem = "A Git operation is in progress. Finish it manually."
        } else if let base {
            if base.tip != tree.base.tip, try !git.isAncestor(tree.base.tip, of: base.tip, in: repository) {
                problem = "The base \(base.label) no longer contains the selected starting commit."
            }
        } else {
            problem = "The base \(tree.base.label) is missing or no longer a branch."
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
        return try CheckoutReservation.withExclusiveAccess(tree.path, identity: tree.directory) {
            try store.update { catalog in
                guard catalog.workspace(for: tree.task, in: tree.repository) == tree else {
                    throw WorkspaceError.changed
                }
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
    }

    func forget(_ tree: ManagedWorktree) throws -> WorkspaceCatalog {
        try store.update { catalog in
            guard catalog.workspace(for: tree.task, in: tree.repository) == tree else { throw WorkspaceError.changed }
            catalog.worktrees.removeAll { $0.id == tree.id }
        }
    }
}
