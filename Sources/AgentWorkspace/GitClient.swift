import CryptoKit
import Foundation

struct GitClient: Sendable {
    let executable: URL

    init(executable: URL = URL(fileURLWithPath: "/usr/bin/git")) {
        self.executable = executable
    }

    private func run(
        _ arguments: [String], in path: String, allowingOne: Bool = false, ignoreSystemAttributes: Bool = false
    ) throws -> CommandOutput {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = executable
        var environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0", "GIT_ALLOW_PROTOCOL": "", "GIT_NO_LAZY_FETCH": "1",
            "GIT_LFS_SKIP_SMUDGE": "1",
        ]
        if ignoreSystemAttributes { environment["GIT_ATTR_NOSYSTEM"] = "1" }
        let fetching = arguments.first == "fetch"
        if fetching {
            environment["GIT_ALLOW_PROTOCOL"] = "https:ssh:file"
            environment["GIT_ASKPASS"] = "/usr/bin/false"
            environment["GIT_SSH_COMMAND"] = "/usr/bin/ssh -o BatchMode=yes"
            environment["SSH_AUTH_SOCK"] = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"]
        }
        process.environment = environment
        process.arguments =
            [
                "--no-pager", "--no-optional-locks", "--no-replace-objects",
                "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false",
                "-c", "submodule.recurse=false", "-c", "maintenance.auto=false", "-c", "gc.auto=0", "-C", path,
            ] + (fetching ? ["-c", "credential.helper=", "-c", "credential.helper=osxkeychain"] : []) + arguments
        let result: CommandOutput
        do {
            let timeout: TimeInterval = fetching ? 60 : (arguments.first == "worktree" ? 30 : 10)
            result = try CommandOutput(process, timeout: timeout)
        } catch CommandOutput.Failure.timeout {
            throw WorkspaceError("Git timed out. Inspect the repository before retrying.")
        } catch is CommandOutput.Failure {
            throw WorkspaceError.uncertain
        } catch {
            throw WorkspaceError("Cannot run Git. Check your Command Line Tools. Existing sessions can still resume.")
        }
        // A warning (e.g. an unreadable directory) can accompany a successful but incomplete status.
        guard result.stderr.isEmpty, result.status == 0 || (allowingOne && result.status == 1) else {
            throw WorkspaceError.uncertain
        }
        return result
    }

    private func text(_ arguments: [String], in path: String) throws -> String {
        guard let value = String(data: try run(arguments, in: path).stdout, encoding: .utf8) else {
            throw WorkspaceError.uncertain
        }
        return value
    }

    func reviewData(_ arguments: [String], in path: String, allowingOne: Bool = false) throws -> Data {
        let options = [
            "--no-lazy-fetch", "--literal-pathspecs", "-c", "diff.autoRefreshIndex=false",
            "-c", "core.attributesFile=/dev/null", "-c", "core.excludesFile=/dev/null",
        ]
        do {
            return try run(options + arguments, in: path, allowingOne: allowingOne, ignoreSystemAttributes: true).stdout
        } catch let error as WorkspaceError where error == .uncertain {
            throw WorkspaceError(
                "Incomplete Git read. Check local objects, permissions, Git support for --no-lazy-fetch and the 16 MiB output limit."
            )
        }
    }

    func isIgnored(_ relativePath: String, in checkout: String) throws -> Bool {
        // "./" makes a leading colon part of the path. check-ignore uses its own pathspec rules.
        try run(
            ["check-ignore", "--quiet", "--no-index", "--", "./" + relativePath],
            in: checkout, allowingOne: true
        ).status == 0
    }

    func repository(at url: URL, expecting saved: LocalRepository? = nil) throws -> LocalRepository {
        guard url.isFileURL else { throw WorkspaceError.stale }
        let path = try physicalPath(url.path)
        guard !path.contains(where: \.isNewline), let repository = try? LocalRepository(path: path) else {
            if saved != nil { throw WorkspaceError.stale }
            throw WorkspaceError("Choose the root of a trusted main checkout with its own .git directory.")
        }
        if let saved, saved != repository { throw WorkspaceError.stale }
        let worktrees = path + "/.git/worktrees"
        if try fileInfo(worktrees) != nil { _ = try DirectoryID(worktrees) }
        guard try adminDirectory(at: path, in: repository) == path + "/.git" else {
            throw WorkspaceError.stale
        }
        return repository
    }

    func adminDirectory(at path: String, in repository: LocalRepository) throws -> String {
        let paths = try text(
            ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir", "--absolute-git-dir"],
            in: path
        ).components(separatedBy: "\n")
        guard paths.count == 4, paths[3].isEmpty, paths[0] == path, paths[1] == repository.path + "/.git"
        else { throw WorkspaceError.stale }
        // Config-based hooks are independent of core.hooksPath. Filters can run even on status.
        let extensions = try run(
            ["config", "--name-only", "--get-regexp", #"^(hook\..*\.command|filter\..*\.(clean|smudge|process))$"#],
            in: path, allowingOne: true)
        guard extensions.status == 1 else {
            throw WorkspaceError("This checkout uses command hooks or external filters that the app cannot run safely.")
        }
        return paths[2]
    }

    private func objectID(_ value: String) -> Bool {
        value.wholeMatch(of: /[0-9a-f]{40}(?:[0-9a-f]{24})?/) != nil
    }

    func branches(in repository: LocalRepository, remote: LocalBranch.Remote? = nil) throws -> [LocalBranch] {
        let prefix = remote == nil ? "refs/heads/" : "refs/remotes/origin/"
        let rows = try text(
            ["for-each-ref", "--format=%(refname)%00%(objectname)%00%(objecttype)%00%(symref)", prefix],
            in: repository.path)
        let branches: [LocalBranch] = try rows.split(separator: "\n").compactMap { row in
            let fields = row.components(separatedBy: "\0")
            guard fields.count == 4, fields[0].hasPrefix(prefix), objectID(fields[1]) else {
                throw WorkspaceError.uncertain
            }
            let name = String(fields[0].dropFirst(prefix.count))
            guard fields[2] == "commit", fields[3].isEmpty, !name.hasPrefix("-"), name != "HEAD" else { return nil }
            return LocalBranch(name: name, tip: fields[1], remote: remote)
        }
        guard Set(branches.map(\.name)).count == branches.count else { throw WorkspaceError.uncertain }
        return branches
    }

    struct Tree: Sendable {
        let path: String
        let tip: String
        let branch: String?
        let locked: Bool
        let prunable: Bool
    }

    func trees(in repository: LocalRepository) throws -> [Tree] {
        let output = try text(["worktree", "list", "--porcelain", "-z"], in: repository.path)
        guard output.hasSuffix("\0\0") else { throw WorkspaceError.uncertain }
        let trees = try output.dropLast(2).components(separatedBy: "\0\0").map { record in
            let fields = record.components(separatedBy: "\0")
            guard fields.count >= 3, fields[0].hasPrefix("worktree /"), fields[1].hasPrefix("HEAD "),
                fields[2] == "detached" || fields[2].hasPrefix("branch refs/heads/")
            else { throw WorkspaceError.uncertain }
            let tip = String(fields[1].dropFirst(5))
            let flags = fields.dropFirst(3).map { $0.prefix { $0 != " " } }
            guard objectID(tip), flags.allSatisfy({ $0 == "locked" || $0 == "prunable" }) else {
                throw WorkspaceError.uncertain
            }
            return Tree(
                path: String(fields[0].dropFirst("worktree ".count)), tip: tip,
                branch: fields[2] == "detached" ? nil : String(fields[2].dropFirst("branch refs/heads/".count)),
                locked: flags.contains("locked"), prunable: flags.contains("prunable"))
        }
        guard trees.first?.path == repository.path else { throw WorkspaceError.stale }
        return trees
    }

    func add(_ preview: WorkspacePreview, from base: LocalBranch) throws {
        let path = preview.repository.path
        for name in [base.name, preview.branch] {
            _ = try run(["check-ref-format", "refs/heads/" + name], in: path)
        }
        guard objectID(base.tip), preview.bases.contains(base) else { throw WorkspaceError.changed }
        _ = try run(
            ["worktree", "add", "-q", "--no-track", "-b", preview.branch, "--", preview.path, base.tip], in: path)
    }

    func newBranch(_ name: String, from base: LocalBranch, in repository: LocalRepository) throws {
        guard objectID(base.tip) else { throw WorkspaceError.changed }
        _ = try run(["check-ref-format", "refs/heads/" + name], in: repository.path)
        _ = try run(["switch", "-q", "--no-overwrite-ignore", "--no-track", "-c", name, base.tip], in: repository.path)
    }

    func switchBranch(to branch: LocalBranch, in repository: LocalRepository) throws {
        let args =
            branch.remote == nil
            ? ["--no-guess", "--", branch.name]
            : ["--track", "-c", branch.name, "refs/remotes/origin/" + branch.name]
        _ = try run(["switch", "-q", "--no-overwrite-ignore"] + args, in: repository.path)
    }

    func fastForward(to tip: String, in repository: LocalRepository) throws {
        guard objectID(tip) else { throw WorkspaceError.changed }
        _ = try run(
            ["merge", "-q", "--ff-only", "--no-autostash", "--no-overwrite-ignore", "--no-squash", "--no-edit", tip],
            in: repository.path)
    }

    private func originURL(in repository: LocalRepository) throws -> String? {
        try repository.verify()
        let result = try run(
            ["config", "--local", "--no-includes", "-z", "--get-all", "remote.origin.url"],
            in: repository.path, allowingOne: true)
        guard result.status == 0, result.stdout.last == 0,
            let url = String(data: result.stdout.dropLast(), encoding: .utf8), !url.isEmpty, !url.utf8.contains(0),
            !url.contains(where: \.isNewline)
        else { return nil }
        return url
    }

    func githubRepository(in repository: LocalRepository) throws -> GitHubRepository? {
        guard let url = try originURL(in: repository) else { return nil }
        return GitHubRepository(remote: url)
    }

    // Bind pending actions to the configured origin without keeping its URL in the UI or catalog.
    func originID(in repository: LocalRepository) throws -> Data? {
        try originURL(in: repository).map(originDigest)
    }

    private func originDigest(_ url: String) -> Data {
        Data(SHA256.hash(data: Data(url.utf8)))
    }

    func fetch(in repository: LocalRepository, expecting originID: Data, branch: String? = nil) throws {
        try repository.verify()
        let destination = try text(["remote", "get-url", "--all", "origin"], in: repository.path)
        guard destination.last == "\n", originDigest(String(destination.dropLast())) == originID else {
            throw WorkspaceError("The origin changed or uses a URL rewrite. Check the remote and refresh.")
        }
        let customCommands = #"^(core\.alternaterefscommand|remote\.origin\.(uploadpack|vcs))$"#
        let commands = try run(
            ["config", "--name-only", "--get-regexp", customCommands], in: repository.path, allowingOne: true)
        guard commands.status == 1 else {
            throw WorkspaceError("This origin uses a custom Git command. Fetch manually and refresh.")
        }
        if let branch {
            _ = try run(["check-ref-format", "refs/heads/" + branch], in: repository.path)
        }
        // An explicit refmap keeps custom fetch destinations out of local branches. A named fetch
        // must fail if the branch disappeared upstream, even if we still have a tracking ref.
        let name = branch ?? "*"
        do {
            _ = try run(
                [
                    "fetch", "-q", "--atomic", "--no-tags", "--no-prune", "--no-recurse-submodules",
                    "--no-write-fetch-head", "--refmap=", "origin", "refs/heads/\(name):refs/remotes/origin/\(name)",
                ], in: repository.path)
        } catch let error as WorkspaceError where error == .uncertain {
            let target = branch.map { "origin/\($0)" } ?? "origin"
            throw WorkspaceError("Could not fetch \(target). Check the remote, branch name, network and Git access.")
        }
        guard try self.originID(in: repository) == originID else { throw WorkspaceError.changed }
    }

    func operationInProgress(at admin: String) throws -> Bool {
        let operations = [
            "index.lock", "HEAD.lock", "MERGE_HEAD", "REVERT_HEAD", "CHERRY_PICK_HEAD", "BISECT_LOG",
            "rebase-apply", "rebase-merge", "sequencer",
        ]
        return try operations.contains { try fileInfo(admin + "/" + $0) != nil }
    }

    func changes(at path: String) throws -> Set<String> {
        let output = try run(
            [
                "status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all", "--ignored=matching",
                "--ignore-submodules=none",
            ], in: path
        ).stdout
        guard output.isEmpty || output.last == 0 else { throw WorkspaceError.uncertain }
        var changes = Set<String>()
        for item in output.split(separator: 0) {
            guard item.count > 3, item[item.startIndex + 2] == 32 else { throw WorkspaceError.uncertain }
            if item.starts(with: "??".utf8) {
                changes.insert("Untracked")
            } else if item.starts(with: "!!".utf8) {
                changes.insert("Ignored")
            } else {
                if item.first != 32 { changes.insert("Staged") }
                if item[item.startIndex + 1] != 32 { changes.insert("Unstaged") }
            }
        }
        guard output.isEmpty || !changes.isEmpty else { throw WorkspaceError.uncertain }
        return changes
    }

    func verifyContents(at path: String) throws {
        let entries = try run(["ls-files", "-v", "--stage", "-z"], in: path).stdout
        var expected: Set<String> = [path + "/.git"]
        for entry in entries.split(separator: 0) {
            // Lowercase means assume-unchanged, S means skip-worktree, 160000 is a gitlink.
            guard entry.starts(with: "H ".utf8), !entry.starts(with: "H 160000 ".utf8),
                let tab = entry.firstIndex(of: 9), let file = String(data: entry[(tab + 1)...], encoding: .utf8)
            else {
                throw WorkspaceError("Hidden index changes, conflicts or submodules prevent safe removal.")
            }
            var name = file[...]
            while expected.insert(path + "/" + name).inserted, let slash = name.lastIndex(of: "/") {
                name = name[..<slash]
            }
        }

        // Even status --ignored can omit a nested .git inside a tracked directory.
        // Only the index, its parent directories and the linked .git file may disappear.
        var readable = true
        guard
            let items = FileManager.default.enumerator(
                at: URL(fileURLWithPath: path, isDirectory: true), includingPropertiesForKeys: [],
                errorHandler: { _, _ in
                    readable = false
                    return false
                })
        else { throw WorkspaceError.uncertain }
        for case let item as URL in items {
            guard expected.remove(item.path) != nil else {
                throw WorkspaceError("A file or directory outside the Git index would be lost. Check the worktree.")
            }
        }
        guard readable, expected.isEmpty else { throw WorkspaceError.uncertain }
    }

    func isAncestor(_ tip: String, of base: String, in repository: LocalRepository) throws -> Bool {
        guard objectID(tip), objectID(base) else { throw WorkspaceError.uncertain }
        return try run(["merge-base", "--is-ancestor", tip, base], in: repository.path, allowingOne: true).status == 0
    }

    func remove(_ tree: ManagedWorktree) throws {
        _ = try run(["worktree", "remove", "--", tree.path], in: tree.repository.path)
    }
}
