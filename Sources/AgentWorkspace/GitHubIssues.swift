import Foundation
import Observation

struct GitHubRepository: Hashable, Sendable {
    let slug: String

    // Read only standard github.com origins. Never give a remote URL, host or credentials to gh.
    init?(remote: String) {
        let prefixes = ["https://github.com/", "git@github.com:", "ssh://git@github.com/", "git://github.com/"]
        guard let prefix = prefixes.first(where: { remote.lowercased().hasPrefix($0) }) else { return nil }
        var path = remote.dropFirst(prefix.count)
        if path.last == "/" { path = path.dropLast() }
        if path.hasSuffix(".git") { path = path.dropLast(4) }
        self.init(slug: String(path))
    }

    init?(slug: String) {
        guard slug.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9_\-]{0,38}\/[a-zA-Z0-9._\-]{1,100}/) != nil,
            !slug.hasSuffix("/."), !slug.hasSuffix("/..")
        else { return nil }
        self.slug = slug
    }
}

struct GitHubIssue: Identifiable, Sendable {
    let id: WorkspaceTask
    let repository: GitHubRepository
    let number: UInt64
    let title: String
    let body: String

    init(repository: GitHubRepository, number: UInt64, title: String, body: String) {
        self.repository = repository
        self.number = number
        self.title = title
        self.body = body
        id = WorkspaceTask(github: repository, number: number)
    }

    var key: String { "#\(number)" }
    var url: URL? { URL(string: "https://github.com/\(repository.slug)/issues/\(number)") }
}

struct GitHubPage: Sendable {
    let remote: GitHubRepository
    let issues: [GitHubIssue]
    let more: Bool
}

enum GitHubIssueError: LocalizedError {
    case origin, missingTool, request, invalid, repository

    var errorDescription: String? {
        switch self {
        case .origin: "No supported github.com origin in this checkout."
        case .missingTool: "Install GitHub CLI (gh) and sign in with gh auth login to load issues."
        case .request: "Couldn’t load GitHub issues. Check your connection, repo access and gh auth status."
        case .invalid: "GitHub CLI returned incomplete or unsupported issue data."
        case .repository: "Couldn’t verify this checkout. Choose the repository again."
        }
    }
}

struct GitHubIssueClient: Sendable {
    let git: GitClient
    let environment: [String: String]

    init(git: GitClient = GitClient(), environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.git = git
        self.environment = environment
    }

    private struct Row: Decodable {
        let number: UInt64
        let title: String
        let body: String?
    }

    func load(
        _ repository: LocalRepository, limit: Int, expecting expected: GitHubRepository? = nil
    ) async throws -> GitHubPage {
        let remote = try git.githubRepository(in: repository)
        guard let remote else { throw GitHubIssueError.origin }
        guard expected == nil || expected == remote else { throw GitHubIssueError.repository }
        // Finder doesn't normally have Homebrew on PATH.
        let path = (environment["PATH"] ?? "") + ":/opt/homebrew/bin:/usr/local/bin"
        guard let executable = TerminalLaunch.find("gh", in: path) else { throw GitHubIssueError.missingTool }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        var env = environment
        env["GH_HOST"] = "github.com"
        env["GH_REPO"] = nil
        env["GH_PROMPT_DISABLED"] = "1"
        env["GH_NO_UPDATE_NOTIFIER"] = "1"
        env["GH_NO_EXTENSION_UPDATE_NOTIFIER"] = "1"
        process.environment = env
        process.arguments = [
            "issue", "list", "--repo", "github.com/" + remote.slug, "--state", "open",
            "--limit", String(limit + 1), "--json", "number,title,body",
        ]
        try Task.checkCancellation()
        guard let output = try? CommandOutput(process, timeout: 20), output.status == 0 else {
            throw GitHubIssueError.request
        }
        try Task.checkCancellation()
        guard try git.githubRepository(in: repository) == remote else { throw GitHubIssueError.repository }
        guard let rows = try? JSONDecoder().decode([Row].self, from: output.stdout),
            rows.count <= limit + 1, Set(rows.map(\.number)).count == rows.count,
            rows.allSatisfy({ $0.number > 0 && !$0.title.isEmpty })
        else { throw GitHubIssueError.invalid }
        let issues = rows.prefix(limit).map {
            GitHubIssue(repository: remote, number: $0.number, title: $0.title, body: $0.body ?? "")
        }
        return GitHubPage(remote: remote, issues: issues, more: rows.count > limit)
    }
}

@MainActor
@Observable
final class GitHubIssues {
    private struct Entry {
        let remote: GitHubRepository?
        var request: UUID?
        var page: GitHubPage?
        var error: GitHubIssueError?
    }

    private let validate: @Sendable (LocalRepository) throws -> GitHubRepository?
    private let fetch: @Sendable (LocalRepository, Int, GitHubRepository) async throws -> GitHubPage
    private var entries: [LocalRepository: Entry] = [:]
    private var validating: Set<LocalRepository> = []
    private var selectionID = UUID()
    private var selectionReady = false
    private(set) var repository: LocalRepository?
    var query = ""

    init(
        validate: @escaping @Sendable (LocalRepository) throws -> GitHubRepository? = GitClient().githubRepository,
        fetch: @escaping @Sendable (LocalRepository, Int, GitHubRepository) async throws -> GitHubPage = {
            try await GitHubIssueClient().load($0, limit: $1, expecting: $2)
        }
    ) {
        self.validate = validate
        self.fetch = fetch
    }

    private var current: Entry? {
        guard selectionReady, let repository else { return nil }
        return entries[repository]
    }

    var page: GitHubPage? { current?.page }
    var error: GitHubIssueError? { current?.error }
    var loading: Bool {
        guard let repository else { return false }
        return validating.contains(repository) || current?.request != nil
    }

    var visible: [GitHubIssue] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return page?.issues.filter {
            text.isEmpty || $0.title.localizedStandardContains(text) || $0.key.contains(text)
        } ?? []
    }

    func select(_ repository: LocalRepository?) {
        guard self.repository != repository else { return }
        self.repository = repository
        selectionID = UUID()
        query = ""
        selectionReady = false
        if let repository { checkOrigin(repository) }
    }

    func refresh(_ repository: LocalRepository, more: Bool = false) {
        guard self.repository == repository, !loading, !more || page?.more == true else { return }
        checkOrigin(repository, manually: true, more: more)
    }

    // Origin checks and requests belong to the checkout and can finish in the background.
    private func checkOrigin(_ repository: LocalRepository, manually: Bool = false, more: Bool = false) {
        guard validating.insert(repository).inserted else { return }
        if manually && !more { selectionReady = false }
        let checkedSelection = selectionID
        Task {
            let result = await Self.origin(in: repository, validate: validate)
            validating.remove(repository)
            if self.repository == repository && checkedSelection != selectionID {
                // A revisit can occur while an older origin check is still pending.
                checkOrigin(repository, manually: manually, more: more)
                return
            }
            switch result {
            case .failure(let error):
                entries[repository] = Entry(remote: nil, error: error)
            case .success(let remote):
                let previous = entries[repository]
                if manually || previous?.remote != remote {
                    let kept = more && previous?.remote == remote ? previous?.page : nil
                    load(repository, remote: remote, keeping: kept)
                }
            }
            if self.repository == repository { selectionReady = true }
        }
    }

    private nonisolated static func origin(
        in repository: LocalRepository, validate: @Sendable @escaping (LocalRepository) throws -> GitHubRepository?
    ) async -> Result<GitHubRepository, GitHubIssueError> {
        await Task.detached {
            do {
                guard let remote = try validate(repository) else { return .failure(.origin) }
                return .success(remote)
            } catch {
                return .failure(.repository)
            }
        }.value
    }

    private func load(_ repository: LocalRepository, remote: GitHubRepository, keeping page: GitHubPage?) {
        let token = UUID()
        entries[repository] = Entry(remote: remote, request: token, page: page)
        let limit = (page?.issues.count ?? 0) + 50
        Task {
            let result = await Task.detached { [fetch] () -> Result<GitHubPage, GitHubIssueError> in
                do {
                    let page = try await fetch(repository, limit, remote)
                    guard page.remote == remote else { return .failure(.repository) }
                    return .success(page)
                } catch {
                    return .failure(error as? GitHubIssueError ?? .repository)
                }
            }.value
            guard entries[repository]?.request == token else { return }
            switch result {
            case .success(let page):
                entries[repository] = Entry(remote: remote, page: page)
            case .failure(let error):
                entries[repository] = Entry(remote: remote, error: error)
            }
        }
    }
}
