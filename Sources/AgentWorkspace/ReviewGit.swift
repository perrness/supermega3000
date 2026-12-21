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

struct ReviewBranchRequest: Hashable, Sendable {
    let ref: Data
    var includeWorkingTree = false

    var name: String { String(decoding: ref, as: UTF8.self) }
}

struct ReviewBranch: Equatable, Sendable {
    let request: ReviewBranchRequest
    let baseTip: String
    let mergeBase: String
    let head: String

    var includeWorkingTree: Bool { request.includeWorkingTree }

    var explanation: String {
        includeWorkingTree
            ? "Merge base to working tree, including non-ignored untracked files. Each path shows its net change."
            : "Merge base to HEAD, including commits on this branch."
    }
}

struct ReviewSnapshot: Sendable {
    let target: ReviewTarget
    let files: [ReviewFile]
    let digest: String
    let date = Date()
    var branch: ReviewBranch?
    var diskFingerprint: [String]?
    var workingPaths: Set<Data>?

    var complete: Bool { !files.contains { $0.problem != nil } }
    var flowRevision: String { branch?.mergeBase ?? target.head }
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
            "objects", "objects/info", "objects/pack", "refs", "refs/heads", "refs/remotes", "refs/tags",
            "info", "HEAD", "index", "packed-refs",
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

    private let flags = ["--no-ext-diff", "--no-textconv", "-O/dev/null", "--ita-invisible-in-index"]
    private let indexArgs = ["ls-files", "--stage", "-v", "-z", "--"]
    private let otherArgs = ["ls-files", "--others", "--exclude-standard", "-z", "--"]
    private var intentArgs: [String] {
        ["diff-files"] + flags
            + ["--no-renames", "--ignore-submodules=all", "--name-only", "--diff-filter=A", "-z", "--"]
    }
    // This fixed attribute pathspec has no checkout paths or user input.
    private let attributeArgs = [
        "--no-literal-pathspecs", "ls-files", "-z", "--format=%(eolattr)%x09%(path)", "--",
        ":(attr:!working-tree-encoding)", ":(attr:-working-tree-encoding)", ":(exclude,attr:ident)",
    ]

    func baseRefs(_ checkout: ReviewCheckout) throws -> [Data] {
        let target = try inspect(checkout)
        return try refs(in: target.checkout.path).map(\.name)
    }

    private func refs(in path: String, matching ref: String? = nil) throws -> [(name: Data, tip: String)] {
        let output = try git.reviewData(
            ["for-each-ref", "--format=%(refname)%00%(objectname)%00%(objecttype)%00%(*objecttype)", "--"]
                + (ref.map { [$0] } ?? ["refs/heads", "refs/remotes", "refs/tags"]), in: path)
        guard output.isEmpty || output.last == 10 else { throw WorkspaceError.uncertain }
        let rows = output.split(separator: 10)
        guard rows.count <= 16_384 else { throw WorkspaceError("Too many local base refs (limit 16,384).") }
        return try rows.compactMap { row in
            let fields = row.split(separator: 0, omittingEmptySubsequences: false)
            guard fields.count == 4, let name = String(data: fields[0], encoding: .utf8),
                ["refs/heads/", "refs/remotes/", "refs/tags/"].contains(where: name.hasPrefix)
            else { throw WorkspaceError.uncertain }
            guard fields[2] == Data("commit".utf8) || fields[3] == Data("commit".utf8) else { return nil }
            return (fields[0], try objectID(fields[1]))
        }
    }

    private func objectID(_ bytes: Data) throws -> String {
        let id = String(decoding: bytes, as: UTF8.self)
        guard id.wholeMatch(of: /[0-9a-f]{40}(?:[0-9a-f]{24})?/) != nil else { throw WorkspaceError.uncertain }
        return id
    }

    private func branch(_ request: ReviewBranchRequest, at target: ReviewTarget) throws -> ReviewBranch {
        guard !target.unborn else { throw WorkspaceError("Branch Review requires a commit at HEAD.") }
        guard Data(request.name.utf8) == request.ref, !request.ref.contains(0),
            ["refs/heads/", "refs/remotes/", "refs/tags/"].contains(where: request.name.hasPrefix),
            let tip = try refs(in: target.checkout.path, matching: request.name)
                .first(where: { $0.name == request.ref })?.tip
        else {
            throw WorkspaceError(
                "Base ref \(ReviewFile.display(request.name)) is unavailable locally. Choose another base.")
        }
        let path = target.checkout.path
        let commit = try git.reviewData(["rev-parse", "--verify", "--end-of-options", tip + "^{commit}"], in: path)
        let baseTip = try objectID(commit.dropLast())
        let base = try git.reviewData(["merge-base", baseTip, target.head], in: path, allowingOne: true)
        guard !base.isEmpty else { throw WorkspaceError("The base ref and HEAD have no local common ancestor.") }
        return ReviewBranch(request: request, baseTip: tip, mergeBase: try objectID(base.dropLast()), head: target.head)
    }

    func read(
        _ checkout: ReviewCheckout, branch request: ReviewBranchRequest? = nil, reusing previous: ReviewSnapshot? = nil,
        includeWorkingPaths: Bool = false
    ) throws -> ReviewSnapshot {
        let current = try inspect(checkout)
        let path = current.checkout.path
        let branch = try request.map { try self.branch($0, at: current) }
        let raw = flags + ["--raw", "--numstat", "-z", "--no-abbrev", "--ignore-submodules=none"]
        let renames = ["--find-renames", "-l256"]
        if let branch, !branch.includeWorkingTree {
            let changes = try git.reviewData(
                ["diff"] + raw + renames + [branch.mergeBase, current.head, "--"], in: path)
            var files = try ReviewFile.changes(changes, group: .committed)
            for index in files.indices { files[index].branch = branch }
            try verify(current, branch: branch)
            return try snapshot(
                current, branch: branch, files: files, parts: [WorkflowText.hash(changes)], previous: previous)
        }

        let index = try git.reviewData(indexArgs, in: path)
        let attributes = try git.reviewData(attributeArgs, in: path)
        // With no explicit revision, diff --cached also handles the first commit on an unborn branch.
        let revision = branch.map { ["--no-renames", $0.mergeBase] } ?? renames
        let staged = try git.reviewData(["diff", "--cached"] + raw + revision + ["--"], in: path)
        let intent = try git.reviewData(intentArgs, in: path)
        let others = try git.reviewData(otherArgs, in: path)

        var files = try ReviewFile.changes(staged, group: .staged)
        let capturing = branch == nil ? Set<Data>() : Set(files.map { Data($0.name.utf8) })
        let disk = try ReviewDisk.scan(
            path: path, index: index, attributes: ReviewLineEndings.attributes(attributes), intent: intent,
            others: others,
            files: &files, capturing: capturing, includeWorkingPaths: includeWorkingPaths,
            hashLength: branch.map { $0.head.count },
            indexBytes: branch.map { _ in { blob in try self.blob(blob, at: path, limit: 16 * 1024 * 1024) } })
        try verify(current, branch: branch)
        guard try git.reviewData(indexArgs, in: path) == index,
            try git.reviewData(attributeArgs, in: path) == attributes
        else { throw WorkspaceError.changed }

        if let branch {
            guard try git.reviewData(intentArgs, in: path) == intent,
                try git.reviewData(otherArgs, in: path) == others
            else { throw WorkspaceError.changed }
            files = try workingChanges(files, captured: disk.captured, branch: branch)
        }
        let fingerprint = [index, attributes, intent, others].map(WorkflowText.hash)
        return try snapshot(
            current, branch: branch, files: files, parts: fingerprint + [WorkflowText.hash(staged), disk.digest],
            diskFingerprint: branch == nil ? nil : fingerprint,
            workingPaths: includeWorkingPaths ? disk.workingPaths : nil, previous: previous)
    }

    private func verify(_ expected: ReviewTarget, branch: ReviewBranch?) throws {
        let current = try inspect(expected.checkout)
        guard current.head == expected.head, current.sameBranch(as: expected.branch) else {
            throw WorkspaceError.changed
        }
        if let branch {
            guard try self.branch(branch.request, at: current) == branch else { throw WorkspaceError.changed }
        }
    }

    private func snapshot(
        _ target: ReviewTarget, branch: ReviewBranch?, files: [ReviewFile], parts: [String],
        diskFingerprint: [String]? = nil, workingPaths: Set<Data>? = nil, previous: ReviewSnapshot?
    ) throws -> ReviewSnapshot {
        var files = files
        if let previous, previous.target.checkout == target.checkout, previous.branch == branch,
            previous.target.sameBranch(as: target.branch), previous.target.head == target.head
        {
            let known = Dictionary(grouping: previous.files, by: \.key)
            for index in files.indices {
                if let prior = known[files[index].key]?.first, prior.matches(files[index]) { files[index] = prior }
            }
        }
        var identity = [target.branch ?? "", target.head]
        if let branch {
            identity += [branch.request.name, branch.baseTip, branch.mergeBase, String(branch.includeWorkingTree)]
        }
        return ReviewSnapshot(
            target: target, files: files, digest: try WorkflowText.hash(WorkflowText.encode(identity + parts)),
            branch: branch, diskFingerprint: diskFingerprint, workingPaths: workingPaths)
    }

    private func workingChanges(
        _ files: [ReviewFile], captured: [Data: ReviewBlob], branch: ReviewBranch
    ) throws -> [ReviewFile] {
        var net: [Data: ReviewFile] = [:]
        for file in files {
            try Task.checkCancellation()
            let key = Data(file.name.utf8)
            let staged = net[key]
            let before = staged == nil || file.group == .staged ? file.before : staged?.before
            let group: ReviewFile.Group =
                file.problem != nil ? .omitted : (file.group == .untracked && before == nil ? .untracked : .workingTree)
            if file.problem == nil, before == file.after {
                net[key] = nil
                continue
            }
            let change: String
            if file.problem != nil || group == .untracked {
                change = file.change
            } else if before == nil {
                change = "Added"
            } else if file.after == nil {
                change = "Deleted"
            } else {
                change =
                    before?.mode == file.after?.mode || (before?.isRegular == true && file.after?.isRegular == true)
                    ? "Modified" : "Type changed"
            }
            let disk =
                file.disk
                ?? captured[key].map { onDisk in
                    ReviewFile.DiskSide(version: onDisk, normalizeCRLF: onDisk.oid != file.after?.oid)
                }
            net[key] = ReviewFile(
                group: group, change: change, name: file.name, before: before, after: file.after, problem: file.problem,
                stats: file.before == before ? file.stats : nil, branch: branch, disk: disk)
        }
        // Pair only unambiguous exact renames. Edited moves remain a deletion and an addition.
        let deleted = Dictionary(grouping: net.values.filter { $0.problem == nil && $0.after == nil }) {
            $0.before?.oid
        }
        let added = Dictionary(grouping: net.values.filter { $0.problem == nil && $0.before == nil }) { $0.after?.oid }
        for (oid, sources) in deleted where sources.count == 1 {
            guard let destinations = added[oid], destinations.count == 1 else { continue }
            let old = sources[0], new = destinations[0]
            var disk = new.disk
            disk?.verifyRenameSource = old.disk != nil
            guard old.before?.mode == new.after?.mode || (old.before?.isRegular == true && new.after?.isRegular == true)
            else { continue }
            net[Data(old.name.utf8)] = nil
            net[Data(new.name.utf8)] = ReviewFile(
                group: .workingTree, change: "Renamed", name: new.name, oldName: old.name,
                before: old.before, after: new.after, stats: .init(added: 0, removed: 0), branch: branch, disk: disk)
        }
        return net.sorted { $0.key.lexicographicallyPrecedes($1.key) }.map(\.value)
    }

    // Validate comparison inputs around a batch. Read only blobs and paths from this snapshot.
    func patches(_ ids: Set<UUID>, in snapshot: ReviewSnapshot, statsOnly: Bool = false) throws -> [UUID: ReviewPatch] {
        let target = snapshot.target
        let path = target.checkout.path
        func validate() throws {
            try verify(target, branch: snapshot.branch)
            if let fingerprint = snapshot.diskFingerprint {
                let observed = try [indexArgs, attributeArgs, intentArgs, otherArgs]
                    .map { WorkflowText.hash(try git.reviewData($0, in: path)) }
                guard observed == fingerprint else { throw WorkspaceError.changed }
            }
        }
        try validate()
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
        if snapshot.branch != nil { try validate() }
        return result
    }

    private func blob(_ version: ReviewBlob?, at path: String, limit: Int = ReviewPatch.limit) throws -> Data {
        guard let version else { return Data() }
        let size = try git.reviewData(["cat-file", "-s", version.oid], in: path)
        guard let count = Int(String(decoding: size.dropLast(), as: UTF8.self)), count <= limit else {
            throw ReviewPatch.tooLarge
        }
        let data = try git.reviewData(["cat-file", "blob", version.oid], in: path)
        guard data.count == count else { throw WorkspaceError.changed }
        return data
    }

    private func patch(_ file: ReviewFile, at path: String, statsOnly: Bool) throws -> ReviewPatch {
        if let reason = file.problem ?? file.special { return ReviewPatch(message: reason) }
        let bytes = try fileBytes(file, at: path)
        return try ReviewPatch(bytes.before, bytes.after, statsOnly: statsOnly)
    }

    private func fileBytes(_ file: ReviewFile, at path: String) throws -> (before: Data, after: Data, disk: Data?) {
        let before = try blob(file.before, at: path)
        let after: Data
        var diskBytes: Data?
        if let expected = file.disk, let branch = file.branch {
            let disk = try ReviewDisk.read(
                file.name, under: path, limit: ReviewPatch.limit, hashLength: branch.head.count)
            guard disk.version == expected.version else { throw WorkspaceError.changed }
            if expected.verifyRenameSource, let old = file.oldName {
                guard try ReviewDisk.read(old, under: path, limit: ReviewPatch.limit).version == nil else {
                    throw WorkspaceError.changed
                }
            }
            diskBytes = disk.bytes
            after = expected.normalizeCRLF ? ReviewLineEndings.text.workingBytes(disk.bytes) : disk.bytes
        } else if file.group == .unstaged || file.group == .untracked {
            let disk = try ReviewDisk.read(
                file.name, under: path, limit: ReviewPatch.limit, hashLength: file.before?.oid.count ?? 64)
            guard disk.version == file.after else { throw WorkspaceError.changed }
            diskBytes = disk.bytes
            after = before == disk.bytes ? disk.bytes : file.lineEndings.workingBytes(disk.bytes, index: before)
        } else {
            after = try blob(file.after, at: path)
        }
        return (before, after, diskBytes)
    }

    func source(_ file: ReviewFile, in snapshot: ReviewSnapshot) throws -> ReviewSource {
        if let problem = file.problem ?? file.special { throw WorkspaceError(problem) }
        let bytes = try checkedBytes(file, in: snapshot, requireComplete: false)
        return try ReviewSource(file: file, before: bytes.before, after: bytes.after, disk: bytes.disk)
    }

    func guideComplexity(
        in snapshot: ReviewSnapshot, stats: [UUID: ReviewFile.Stats], budget: inout ReviewComplexity.Budget
    ) throws -> ReviewComplexity.Checkout {
        try verify(snapshot.target, branch: snapshot.branch)
        let path = snapshot.target.checkout.path
        let filesByGroup = Dictionary(grouping: snapshot.files, by: \.group)
        var groups: [ReviewComplexity.Group] = []
        for key in ReviewFile.Group.allCases {
            guard let files = filesByGroup[key] else { continue }
            var group = ReviewComplexity.Group(id: key)
            var declarations: [ReviewComplexity.Changes] = []
            for file in files {
                try Task.checkCancellation()
                let old = file.oldName ?? file.name
                if ReviewComplexity.isManifest(old) || ReviewComplexity.isManifest(file.name) {
                    group.manifests.append(file.key)
                }
                let text = file.problem == nil && file.special == nil
                let supported =
                    (file.before == nil || ReviewMethodParser.supports(old))
                    && (file.after == nil || ReviewMethodParser.supports(file.name))
                    && (file.before != nil || file.after != nil)
                let sameMode =
                    file.before == nil || file.after == nil
                    || (old as NSString).pathExtension.lowercased()
                        == (file.name as NSString).pathExtension.lowercased()
                let inventory = text && supported && sameMode
                var lineStats = file.problem == nil ? stats[file.id] ?? file.stats : nil
                if file.problem == nil, lineStats == nil, let before = file.before, before.oid == file.after?.oid {
                    lineStats = ReviewFile.Stats(added: 0, removed: 0)
                }
                var analyzed = false
                if text && budget.available && (inventory || lineStats == nil) {
                    budget.files -= 1
                    do {
                        let bytes = try fileBytes(file, at: path)
                        let size = bytes.before.count + bytes.after.count
                        if size <= budget.bytes {
                            budget.bytes -= size
                            if lineStats == nil {
                                lineStats = try ReviewPatch(bytes.before, bytes.after, statsOnly: true).stats
                            }
                            if inventory {
                                // Use comparison bytes, including the same CRLF normalization as the patch.
                                let left =
                                    try file.before.map { _ in try ReviewMethodParser.inventory(bytes.before, path: old)
                                    } ?? []
                                let right =
                                    bytes.before == bytes.after && file.before != nil && file.after != nil
                                    ? left
                                    : try file.after.map { _ in
                                        try ReviewMethodParser.inventory(bytes.after, path: file.name)
                                    } ?? []
                                declarations.append(.init(before: left, after: right))
                                analyzed = true
                            }
                        } else {
                            budget.bytes = 0
                        }
                    } catch let error as WorkspaceError where error == .changed || error == .stale {
                        throw error
                    } catch {
                        try Task.checkCancellation()
                        // Keep independently verified line totals when syntax is unavailable.
                    }
                }
                if let lineStats {
                    group.lines = .init(
                        added: group.lines.added + lineStats.added,
                        removed: group.lines.removed + lineStats.removed)
                } else {
                    group.linesUnavailable += 1
                }
                if analyzed { group.declarationsAnalyzed += 1 } else { group.declarationsUnavailable += 1 }
            }
            ReviewComplexity.count(declarations, in: &group)
            groups.append(group)
        }
        _ = try guideAnchors([:], in: snapshot)
        return ReviewComplexity.Checkout(id: path, groups: groups)
    }

    func guideAnchors(_ anchors: [UUID: [ReviewGuide.Anchor]], in snapshot: ReviewSnapshot)
        throws -> Set<ReviewGuide.Anchor>
    {
        if !anchors.isEmpty { try verify(snapshot.target, branch: snapshot.branch) }
        var verified = Set<ReviewGuide.Anchor>()
        for file in snapshot.files {
            guard let candidates = anchors[file.id], file.problem == nil, file.special == nil else { continue }
            try Task.checkCancellation()
            do {
                let bytes = try fileBytes(file, at: snapshot.target.checkout.path)
                let before = try ReviewPatch.lines(bytes.before).count
                let after = try ReviewPatch.lines(bytes.disk ?? bytes.after).count
                try ReviewPatch.checkLineCount(before + after)
                verified.formUnion(
                    candidates.filter {
                        $0.verified(
                            before: file.before == nil ? nil : before,
                            after: file.after == nil ? nil : after)
                    })
            } catch let error as WorkspaceError where error == .changed || error == .stale {
                throw WorkspaceError("Couldn’t verify the requested comparison. Refresh and regenerate the guide.")
            } catch {
                try Task.checkCancellation()
                // Non-text and oversized changes still have a file entry.
            }
        }
        let current = try? read(snapshot.target.checkout, branch: snapshot.branch?.request)
        try Task.checkCancellation()
        guard current?.digest == snapshot.digest else {
            throw WorkspaceError("Couldn’t verify the requested comparison. Refresh and regenerate the guide.")
        }
        return verified
    }

    func guideTrackedAnchors(_ anchors: Set<ReviewGuide.TrackedAnchor>, in snapshot: ReviewSnapshot)
        throws -> Set<ReviewGuide.TrackedAnchor>
    {
        guard !anchors.isEmpty else { return [] }
        try verify(snapshot.target, branch: snapshot.branch)
        return try Set(
            anchors.filter { anchor in
                try Task.checkCancellation()
                let source = try? trackedLines(anchor, in: snapshot)
                try Task.checkCancellation()
                return source != nil
            })
    }

    func guideTrackedSource(_ anchor: ReviewGuide.TrackedAnchor, in snapshot: ReviewSnapshot) throws -> ReviewDiff {
        try verify(snapshot.target, branch: snapshot.branch)
        let lines = try trackedLines(anchor, in: snapshot)
        _ = try guideAnchors([:], in: snapshot)
        let file = ReviewFile(group: .committed, change: "Unchanged", name: anchor.path)
        return ReviewDiff(
            root: anchor.checkout, file: file,
            source: ReviewSource.unchangedDisplay(lines), reference: "Commit " + anchor.revision)
    }

    // Look up the immutable tree entry. Never resolve the supplied path on disk.
    private func trackedLines(_ anchor: ReviewGuide.TrackedAnchor, in snapshot: ReviewSnapshot)
        throws -> [Data]
    {
        let root = snapshot.target.checkout.path
        let path = Data(anchor.path.utf8)
        let unavailable = WorkspaceError("Unchanged source could not be verified for this comparison.")
        guard snapshot.complete, root.utf8.elementsEqual(anchor.checkout.utf8), !snapshot.target.unborn,
            anchor.revision == snapshot.flowRevision, anchor.start > 0, anchor.end >= anchor.start,
            !path.contains(0),
            anchor.path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
            !snapshot.files.contains(where: { $0.key.path == path || $0.oldName.map { Data($0.utf8) } == path })
        else { throw unavailable }
        let listing = try git.reviewData(
            ["ls-tree", "-z", "--full-tree", anchor.revision, "--", anchor.path], in: root)
        let entries = try ReviewFile.records(listing)
        guard entries.count == 1, let entry = entries.first, let tab = entry.firstIndex(of: 9),
            entry[(tab + 1)...].elementsEqual(path)
        else { throw unavailable }
        let fields = String(decoding: entry[..<tab], as: UTF8.self).split(separator: " ")
        guard fields.count == 3, fields[1] == "blob",
            let version = try ReviewBlob.parse(mode: fields[0], oid: fields[2]),
            version.isRegular
        else { throw unavailable }
        let bytes = try blob(version, at: root)
        guard ReviewDisk.blobID(bytes, hashLength: version.oid.count) == version.oid else { throw unavailable }
        let lines = try ReviewPatch.lines(bytes)
        try ReviewPatch.checkLineCount(lines.count)
        guard anchor.end <= lines.count else { throw unavailable }
        return lines
    }

    func checkpoint(_ file: ReviewFile, in snapshot: ReviewSnapshot, scope: ReviewCheckpoint.Scope) throws
        -> ReviewCheckpoint
    {
        let bytes = try checkedBytes(file, in: snapshot)
        let savedDisk = bytes.disk.flatMap { data -> Data? in
            guard file.after != nil, data.count <= ReviewCheckpointStore.diskLimit,
                let text = String(data: data, encoding: .utf8),
                (try? WorkflowText.check(
                    text, limit: ReviewCheckpointStore.diskLimit, field: "Working file", allowEmpty: true)) != nil
            else { return nil }
            return data
        }
        return ReviewCheckpoint(
            scope: scope, key: file.key, revision: .init(file), viewedAt: Date(), diskBytes: savedDisk)
    }

    private func checkedBytes(_ file: ReviewFile, in snapshot: ReviewSnapshot, requireComplete: Bool = true)
        throws -> (before: Data, after: Data, disk: Data?)
    {
        guard (!requireComplete || snapshot.complete), file.problem == nil, file.special == nil else {
            throw WorkspaceError("The comparison is incomplete. Refresh and review the available changes.")
        }
        try verify(snapshot.target, branch: snapshot.branch)
        let bytes = try fileBytes(file, at: snapshot.target.checkout.path)
        if requireComplete { _ = try ReviewPatch(bytes.before, bytes.after, statsOnly: true) }
        let current = try read(snapshot.target.checkout, branch: snapshot.branch?.request)
        guard (!requireComplete || current.complete), current.target.head == snapshot.target.head,
            current.target.sameBranch(as: snapshot.target.branch), current.branch == snapshot.branch,
            current.files.contains(where: { $0.matches(file) })
        else { throw WorkspaceError.changed }
        return bytes
    }

    func changes(since checkpoint: ReviewCheckpoint, to file: ReviewFile, in snapshot: ReviewSnapshot)
        throws -> ReviewCheckpointDifference
    {
        let bytes = try checkedBytes(file, in: snapshot)
        let path = snapshot.target.checkout.path
        let revision = checkpoint.revision
        let oldUsesDisk =
            revision.disk != nil || checkpoint.key.group == .unstaged || checkpoint.key.group == .untracked
        let oldAfter = revision.disk?.version ?? revision.after
        let currentAfter = file.disk?.version ?? file.after
        let beforePatch = try? ReviewPatch(
            revision.before?.oid == file.before?.oid ? bytes.before : blob(revision.before, at: path), bytes.before)
        let afterPatch = try? { () throws -> ReviewPatch in
            let oldRaw: Data
            if oldAfter == nil {
                oldRaw = Data()
            } else if oldAfter?.oid == currentAfter?.oid {
                oldRaw = bytes.disk ?? bytes.after
            } else if oldUsesDisk, let oldAfter {
                guard let saved = checkpoint.diskBytes,
                    ReviewDisk.blobID(saved, hashLength: oldAfter.oid.count) == oldAfter.oid
                else { throw WorkspaceError.stale }
                oldRaw = saved
            } else {
                oldRaw = try blob(oldAfter, at: path)
            }
            let oldEffective: Data
            if let disk = revision.disk {
                oldEffective = disk.normalizeCRLF ? ReviewLineEndings.text.workingBytes(oldRaw) : oldRaw
            } else if oldUsesDisk, revision.before?.oid != oldAfter?.oid,
                revision.lineEndings.workingBytes(oldRaw) != oldRaw
            {
                let index = revision.lineEndings == .automatic ? try blob(revision.before, at: path) : nil
                oldEffective = revision.lineEndings.workingBytes(oldRaw, index: index)
            } else {
                oldEffective = oldRaw
            }
            return try ReviewPatch(oldEffective, bytes.after)
        }()
        func lineEndings(_ revision: ReviewCheckpoint.Revision, usesDisk: Bool) -> String {
            if let disk = revision.disk {
                return disk.normalizeCRLF ? "CRLF normalized to LF" : "Preserve disk bytes"
            }
            guard usesDisk else { return "Git blob bytes" }
            switch revision.lineEndings {
            case .raw: return "Preserve disk bytes"
            case .text: return "Normalize CRLF to LF"
            case .automatic: return "Normalize CRLF to LF for text files"
            }
        }
        return .init(
            viewedAt: checkpoint.viewedAt,
            sides: [
                .init(
                    title: "Before side · " + file.beforeReference,
                    previousPath: revision.oldPath ?? checkpoint.key.path,
                    currentPath: file.oldName.map { Data($0.utf8) } ?? file.key.path,
                    previous: revision.before, current: file.before, patch: beforePatch),
                .init(
                    title: "After side · " + file.afterReference,
                    previousPath: checkpoint.key.path, currentPath: file.key.path, previous: oldAfter,
                    current: currentAfter,
                    viewedLineEndings: lineEndings(revision, usesDisk: oldUsesDisk),
                    currentLineEndings: lineEndings(.init(file), usesDisk: bytes.disk != nil), patch: afterPatch),
            ])
    }
}
