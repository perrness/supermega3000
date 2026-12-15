import Foundation

struct GitClient: Sendable {
    let executable: URL

    init(executable: URL = URL(fileURLWithPath: "/usr/bin/git")) {
        self.executable = executable
    }

    private func run(_ arguments: [String], in path: String, allowingOne: Bool = false) throws -> CommandOutput {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = executable
        process.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0", "GIT_ALLOW_PROTOCOL": "", "GIT_NO_LAZY_FETCH": "1",
            "GIT_LFS_SKIP_SMUDGE": "1",
        ]
        process.arguments =
            [
                "--no-pager", "--no-optional-locks", "--no-replace-objects",
                "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false",
                "-c", "submodule.recurse=false", "-c", "maintenance.auto=false", "-c", "gc.auto=0", "-C", path,
            ] + arguments
        let result: CommandOutput
        do {
            result = try CommandOutput(process, timeout: arguments.first == "worktree" ? 30 : 10)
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
            return try run(options + arguments, in: path, allowingOne: allowingOne).stdout
        } catch let error as WorkspaceError where error == .uncertain {
            throw WorkspaceError(
                "Incomplete Git read. Check local objects, permissions, Git support for --no-lazy-fetch and the 16 MiB output limit."
            )
        }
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

    func branches(in repository: LocalRepository) throws -> [LocalBranch] {
        let rows = try text(
            ["for-each-ref", "--format=%(refname)%00%(objectname)%00%(objecttype)%00%(symref)", "refs/heads/"],
            in: repository.path)
        let branches: [LocalBranch] = try rows.split(separator: "\n").compactMap { row in
            let fields = row.components(separatedBy: "\0")
            guard fields.count == 4, fields[0].hasPrefix("refs/heads/"), objectID(fields[1]) else {
                throw WorkspaceError.uncertain
            }
            let name = String(fields[0].dropFirst("refs/heads/".count))
            guard fields[2] == "commit", fields[3].isEmpty, !name.hasPrefix("-"), name != "HEAD" else { return nil }
            return LocalBranch(name: name, tip: fields[1])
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

    func newBranch(_ name: String, in repository: LocalRepository) throws {
        _ = try run(["check-ref-format", "refs/heads/" + name], in: repository.path)
        // Always branch from the current HEAD. Never check out another commit or discard local edits.
        _ = try run(["switch", "-q", "--no-track", "-c", name], in: repository.path)
    }

    func githubRepository(in repository: LocalRepository) throws -> GitHubRepository? {
        try repository.verify()
        let result = try run(
            ["config", "--local", "--no-includes", "-z", "--get-all", "remote.origin.url"],
            in: repository.path, allowingOne: true)
        guard result.status == 0, result.stdout.last == 0,
            let url = String(data: result.stdout.dropLast(), encoding: .utf8), !url.utf8.contains(0)
        else { return nil }
        return GitHubRepository(remote: url)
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
