import Foundation

enum PullRequestScope: String, CaseIterable, Identifiable, Sendable {
    case personal, accessible

    var id: Self { self }
    var title: String {
        switch self {
        case .personal: "My repositories"
        case .accessible: "All accessible repositories"
        }
    }
}

enum PullRequestFilter: String, CaseIterable, Identifiable, Sendable {
    case open = "Open"
    case history = "History"

    var id: Self { self }

    func query(in scope: PullRequestScope) -> String {
        let owner = scope == .personal ? " user:@me" : ""
        let state = self == .open ? "open" : "closed"
        return "is:pr author:@me\(owner) is:\(state) sort:updated-desc"
    }
}

struct PullRequestViewer: Decodable, Equatable, Sendable {
    let id: String
    let login: String

    var valid: Bool {
        GitHubPullRequestClient.validID(id) && login.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9_\-]{0,38}/) != nil
    }
}

struct GitHubPullRequest: Identifiable, Sendable {
    enum Signal: Hashable, Sendable { case comments, review, head, checks }

    enum State: String, Decodable, Sendable {
        case open = "OPEN"
        case closed = "CLOSED"
        case merged = "MERGED"
    }

    let id: String
    let number: UInt64
    let title: String
    let state: State
    let isDraft: Bool
    let repository: GitHubRepository
    let headRepository: GitHubRepository?
    let headRef: String
    let updatedAt: Date
    let comments: Int?
    let reviewDecision: String?
    let checkState: String?
    var unavailableSignals: Set<Signal> = []
    var checkCommit: String? = nil

    var url: URL {
        URL(string: "https://github.com/\(repository.slug)/pull/\(number)")!
    }
}

struct PullRequestPage: Sendable {
    let viewer: PullRequestViewer
    let rows: [GitHubPullRequest]
    let nextCursor: String?
    var exceedsSearchLimit = false
}

struct PullRequestLookup: Sendable {
    let viewer: PullRequestViewer
    let rows: [GitHubPullRequest]
}

enum PullRequestError: LocalizedError {
    case missingTool, request, invalid, accountChanged

    var errorDescription: String? {
        switch self {
        case .missingTool: "Install GitHub CLI (gh) and run gh auth login to see your pull requests."
        case .request: "Couldn’t load pull requests. Check your connection and run gh auth status, then retry."
        case .invalid: "GitHub returned incomplete or unsupported pull request data. Try again."
        case .accountChanged: "The GitHub account changed. Refresh to load its pull requests."
        }
    }
}

struct GitHubPullRequestClient: Sendable {
    static let pageSize = 50
    static let maxPages = 20
    let environment: [String: String]

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.environment = environment
    }

    private static let fields = """
        id number title state isDraft
        author { ... on User { id } }
        repository { nameWithOwner owner { id } }
        headRepository { nameWithOwner }
        headRefName updatedAt totalCommentsCount reviewDecision
        commits(last: 1) { nodes { commit { oid statusCheckRollup { state } } } }
        """
    private typealias Signal = GitHubPullRequest.Signal

    private struct Repository: Decodable {
        let nameWithOwner: String
        let owner: Identity?
    }

    private struct Identity: Decodable {
        let id: String?
    }

    private struct Commits: Decodable {
        struct Node: Decodable {
            struct Commit: Decodable {
                struct Rollup: Decodable { let state: String? }
                let oid: String?
                let statusCheckRollup: Rollup?
            }
            let commit: Commit?
        }
        let nodes: [Node?]?
    }

    // GitHub search and node lookup can return null or a different node type.
    private struct Row: Decodable {
        let id: String?
        let number: UInt64?
        let title: String?
        let state: GitHubPullRequest.State?
        let isDraft: Bool?
        let author: Identity?
        let repository: Repository?
        let headRepository: Repository?
        let headRefName: String?
        let updatedAt: Date?
        let totalCommentsCount: Int?
        let reviewDecision: String?
        let commits: Commits?

        func verified(
            for viewer: PullRequestViewer, in scope: PullRequestScope, suppressing signals: Set<Signal> = []
        ) -> GitHubPullRequest? {
            guard author?.id == viewer.id, let repository,
                scope == .accessible || repository.owner?.id == viewer.id,
                let id, GitHubPullRequestClient.validID(id),
                let slug = GitHubRepository(slug: repository.nameWithOwner),
                let number, number > 0, let title, !title.isEmpty,
                let state, let isDraft, let headRefName, !headRefName.isEmpty, let updatedAt
            else { return nil }
            let commit = commits?.nodes.flatMap { nodes in nodes.count == 1 ? nodes[0]?.commit : nil }
            return GitHubPullRequest(
                id: id, number: number, title: title, state: state, isDraft: isDraft,
                repository: slug,
                headRepository: signals.contains(.head)
                    ? nil
                    : headRepository.flatMap { GitHubRepository(slug: $0.nameWithOwner) },
                headRef: headRefName, updatedAt: updatedAt,
                comments: signals.contains(.comments) ? nil : totalCommentsCount.flatMap { $0 >= 0 ? $0 : nil },
                reviewDecision: signals.contains(.review) ? nil : reviewDecision,
                checkState: signals.contains(.checks)
                    ? nil
                    : commit?.statusCheckRollup?.state,
                unavailableSignals: signals,
                checkCommit: signals.contains(.checks)
                    ? nil
                    : commit?.oid.flatMap {
                        $0.wholeMatch(of: /[a-fA-F0-9]{40}/) != nil ? $0.lowercased() : nil
                    })
        }
    }

    private struct ResultData: Decodable {
        struct Search: Decodable {
            struct PageInfo: Decodable {
                let hasNextPage: Bool
                let endCursor: String?
            }
            let issueCount: Int
            let pageInfo: PageInfo
            let nodes: [Row?]
        }
        let viewer: PullRequestViewer
        let search: Search?
        let nodes: [Row?]?
    }

    private struct Response: Decodable {
        struct Problem: Decodable {
            enum Effect {
                case unavailable
                case suppress(Signal)
            }

            enum Segment: Decodable, Equatable {
                case key(String), index(Int)

                init(from decoder: any Decoder) throws {
                    let value = try decoder.singleValueContainer()
                    if let key = try? value.decode(String.self) {
                        self = .key(key)
                    } else {
                        self = .index(try value.decode(Int.self))
                    }
                }
            }
            let path: [Segment]?

            func effect(below prefix: [Segment]) -> (Int, Effect)? {
                guard let path, path.starts(with: prefix), path.count > prefix.count,
                    case .index(let index) = path[prefix.count]
                else { return nil }
                switch Array(path.dropFirst(prefix.count + 1)) {
                case [.key("totalCommentsCount")]: return (index, .suppress(.comments))
                case [.key("reviewDecision")]: return (index, .suppress(.review))
                case [.key("headRepository")], [.key("headRepository"), .key("nameWithOwner")]:
                    return (index, .suppress(.head))
                case [.key("commits"), .key("nodes"), .index(0), .key("commit"), .key("oid")],
                    [.key("commits"), .key("nodes"), .index(0), .key("commit"), .key("statusCheckRollup")],
                    [
                        .key("commits"), .key("nodes"), .index(0), .key("commit"), .key("statusCheckRollup"),
                        .key("state"),
                    ]:
                    return (index, .suppress(.checks))
                case [], [.key("id")], [.key("number")], [.key("title")], [.key("state")], [.key("isDraft")],
                    [.key("headRefName")], [.key("updatedAt")], [.key("author")], [.key("author"), .key("id")],
                    [.key("repository")], [.key("repository"), .key("nameWithOwner")],
                    [.key("repository"), .key("owner")], [.key("repository"), .key("owner"), .key("id")]:
                    return (index, .unavailable)
                default: return nil
                }
            }
        }
        let data: ResultData
        let errors: [Problem]?
    }

    static func validID(_ id: String) -> Bool {
        id.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9_+=\/\-]{0,255}/) != nil
    }

    private static func validCursor(_ cursor: String) -> Bool {
        cursor.wholeMatch(of: /[a-zA-Z0-9_+=\/\-]{1,1024}/) != nil
    }

    @concurrent func list(
        _ scope: PullRequestScope, _ filter: PullRequestFilter, _ cursor: String?
    ) async throws -> PullRequestPage {
        if let cursor, !Self.validCursor(cursor) { throw PullRequestError.invalid }
        let query = """
            query($filter: String!, $cursor: String) {
              viewer { id login }
              search(type: ISSUE, query: $filter, first: \(Self.pageSize), after: $cursor) {
                issueCount
                pageInfo { hasNextPage endCursor }
                nodes { ... on PullRequest { \(Self.fields) } }
              }
            }
            """
        var fields = ["filter=\(filter.query(in: scope))"]
        if let cursor { fields.append("cursor=\(cursor)") }
        let response = try run(query, fields: fields, allowPartial: true)
        let data = response.data
        guard let search = data.search, search.nodes.count <= Self.pageSize, search.issueCount >= 0 else {
            throw PullRequestError.invalid
        }
        var nextCursor: String?
        if search.pageInfo.hasNextPage {
            guard let next = search.pageInfo.endCursor, Self.validCursor(next), next != cursor,
                !search.nodes.isEmpty
            else { throw PullRequestError.invalid }
            nextCursor = next
        }
        // Keep verified PRs when an optional signal failed, including rows where gh
        // returned a value alongside an error. Errors elsewhere invalidate the page.
        var suppressed: [Int: Set<Signal>] = [:]
        for problem in response.errors ?? [] {
            guard let (index, effect) = problem.effect(below: [.key("search"), .key("nodes")]),
                case .suppress(let signal) = effect, search.nodes.indices.contains(index),
                let id = search.nodes[index]?.id, Self.validID(id)
            else { throw PullRequestError.request }
            suppressed[index, default: []].insert(signal)
        }
        let rows = search.nodes.enumerated().compactMap { index, row in
            row?.verified(for: data.viewer, in: scope, suppressing: suppressed[index] ?? [])
        }
        .filter { ($0.state == .open) == (filter == .open) }
        return PullRequestPage(
            viewer: data.viewer, rows: rows, nextCursor: nextCursor,
            exceedsSearchLimit: search.issueCount > Self.pageSize * Self.maxPages)
    }

    @concurrent func lookup(
        _ scope: PullRequestScope, _ ids: [String], _ expectedViewerID: String
    ) async throws -> PullRequestLookup {
        guard !ids.isEmpty, ids.count <= Self.pageSize, ids.allSatisfy(Self.validID) else {
            throw PullRequestError.invalid
        }
        let query = """
            query($ids: [ID!]!) {
              viewer { id login }
              nodes(ids: $ids) { ... on PullRequest { \(Self.fields) } }
            }
            """
        // Verify the active gh account before sending locally stored IDs.
        let viewer = try run("query { viewer { id login } }", fields: []).data.viewer
        guard viewer.id == expectedViewerID else { throw PullRequestError.accountChanged }
        let response = try run(query, fields: ids.map { "ids[]=\($0)" }, allowPartial: true)
        let data = response.data
        guard data.viewer.id == expectedViewerID else { throw PullRequestError.accountChanged }
        guard let nodes = data.nodes, nodes.count == ids.count else { throw PullRequestError.invalid }
        var suppressed: [Int: Set<Signal>] = [:]
        var unavailable: Set<Int> = []
        for problem in response.errors ?? [] {
            guard let (index, effect) = problem.effect(below: [.key("nodes")]), nodes.indices.contains(index)
            else { throw PullRequestError.request }
            switch effect {
            case .suppress(let signal): suppressed[index, default: []].insert(signal)
            case .unavailable: unavailable.insert(index)
            }
        }
        let rows = nodes.enumerated().compactMap { index, node -> GitHubPullRequest? in
            guard !unavailable.contains(index), node?.id == ids[index] else { return nil }
            return node?.verified(for: data.viewer, in: scope, suppressing: suppressed[index] ?? [])
        }
        return PullRequestLookup(viewer: data.viewer, rows: rows)
    }

    private func run(_ query: String, fields: [String], allowPartial: Bool = false) throws -> Response {
        try Task.checkCancellation()
        // Finder omits Homebrew. Ignore relative entries that could resolve in a checkout.
        let path = ((environment["PATH"] ?? "") + ":/opt/homebrew/bin:/usr/local/bin")
            .split(separator: ":").filter { $0.first == "/" }.joined(separator: ":")
        guard let executable = TerminalLaunch.find("gh", in: path) else { throw PullRequestError.missingTool }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        var env = environment
        env["GH_HOST"] = "github.com"
        env["GH_REPO"] = nil
        env["GH_FORCE_TTY"] = nil
        env["GH_DEBUG"] = nil
        env["GH_PROMPT_DISABLED"] = "1"
        env["GH_NO_UPDATE_NOTIFIER"] = "1"
        env["GH_NO_EXTENSION_UPDATE_NOTIFIER"] = "1"
        process.environment = env
        process.arguments =
            ["api", "graphql", "--hostname", "github.com", "-f", "query=\(query)"]
            + fields.flatMap { ["-f", $0] }

        guard let output = try? CommandOutput(process, timeout: 20, limit: 1024 * 1024) else {
            throw PullRequestError.request
        }
        try Task.checkCancellation()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // gh exits 1 for GraphQL errors with partial data. Each caller still
        // verifies the data it needs before exposing any records.
        guard let response = try? decoder.decode(Response.self, from: output.stdout),
            response.data.viewer.valid,
            output.status == 0 || (output.status == 1 && allowPartial && response.errors?.isEmpty == false),
            allowPartial || response.errors?.isEmpty != false
        else { throw output.status == 0 ? PullRequestError.invalid : PullRequestError.request }
        return response
    }
}
