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

    func load(_ repository: LocalRepository, limit: Int) async throws -> GitHubPage {
        let remote = try git.githubRepository(in: repository)
        guard let remote else { throw GitHubIssueError.origin }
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
    private let fetch: @Sendable (LocalRepository, Int) async throws -> GitHubPage
    private var request: UUID?
    private(set) var repository: LocalRepository?
    private(set) var page: GitHubPage?
    private(set) var error: GitHubIssueError?
    var query = ""

    init(fetch: @escaping @Sendable (LocalRepository, Int) async throws -> GitHubPage = GitHubIssueClient().load) {
        self.fetch = fetch
    }

    var loading: Bool { request != nil }

    var visible: [GitHubIssue] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return page?.issues.filter {
            text.isEmpty || $0.title.localizedStandardContains(text) || $0.key.contains(text)
        } ?? []
    }

    func refresh(_ repository: LocalRepository?, more: Bool = false) async {
        guard !Task.isCancelled else { return }
        let token = UUID()
        request = token
        let changing = self.repository != repository
        self.repository = repository
        if changing { query = "" }
        if !more || changing { page = nil }
        error = nil
        defer { if request == token { request = nil } }
        guard let repository else { return }
        do {
            let result = try await fetch(repository, (page?.issues.count ?? 0) + 50)
            guard request == token, !Task.isCancelled else { return }
            page = result
        } catch {
            guard request == token, !Task.isCancelled else { return }
            page = nil
            self.error = error as? GitHubIssueError ?? .repository
        }
    }
}
