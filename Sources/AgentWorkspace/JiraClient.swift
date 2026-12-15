import Foundation

enum JiraError: Error, Equatable {
    case invalidSite, invalidLogin, keychain, unauthorized, forbidden, notFound
    case rateLimited(Int?)
    case network, service, redirect, invalidResponse

    var message: String {
        switch self {
        case .invalidSite: "Enter your Jira Cloud site, such as team.atlassian.net, without a path."
        case .invalidLogin: "Enter your Atlassian email and scoped API token."
        case .keychain: "Cannot access the Jira connection in Keychain. Unlock your login keychain and retry."
        case .unauthorized: "Jira access expired or was rejected. Reconnect with a valid scoped API token."
        case .forbidden: "Jira denied access. Check your Jira permissions and token scopes."
        case .notFound: "Jira could not find this site or issue, or you cannot view it."
        case .rateLimited(let seconds):
            if let seconds {
                "Jira rate limit reached. Retry in \(seconds) seconds."
            } else {
                "Jira rate limit reached. Wait before retrying."
            }
        case .network: "Cannot reach Jira. Check your network and retry."
        case .service: "Jira is unavailable. Try again later."
        case .redirect: "Jira redirected the request. Check the site address."
        case .invalidResponse: "Jira returned an unexpected response. Check the site and retry."
        }
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

actor JiraClient {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    private let transport: Transport

    init(transport: @escaping Transport = { try await JiraClient.session.data(for: $0) }) {
        self.transport = transport
    }

    func authenticate(site: String, email: String, token: String, criteriaField: String) async throws -> JiraAccount {
        struct Tenant: Decodable { let cloudId: UUID }
        var host = site.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("https://") { host.removeFirst(8) }
        if host.hasSuffix("/") { host.removeLast() }
        guard JiraAccount.isValidSite(host),
            let url = URL(string: "https://\(host)/_edge/tenant_info")
        else { throw JiraError.invalidSite }
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard email.wholeMatch(of: /[^\s:@]+@[^\s:@]+/) != nil, !token.isEmpty,
            !token.contains(where: \.isWhitespace)
        else { throw JiraError.invalidLogin }

        let tenant: Tenant = try await read(URLRequest(url: url))
        let access = JiraAccount.Access(cloudID: tenant.cloudId, email: email, token: token)
        let user = try await currentUser(access)
        let field = criteriaField.trimmingCharacters(in: .whitespacesAndNewlines)
        return JiraAccount(
            site: host, accountID: user, access: access,
            criteriaField: field.isEmpty ? "Acceptance Criteria" : field)
    }

    private func currentUser(_ access: JiraAccount.Access) async throws -> String {
        struct User: Decodable {
            let accountId: String
            let active: Bool?
        }
        let user: User = try await get("myself", access)
        guard user.active != false, !user.accountId.isEmpty, user.accountId != "unknown"
        else { throw JiraError.unauthorized }
        return user.accountId
    }

    func assignments(_ account: JiraAccount, verifyUser: Bool = true) async throws -> JiraAssignments {
        struct Page: Decodable {
            struct Row: Decodable {
                struct Fields: Decodable {
                    struct Status: Decodable {
                        struct Category: Decodable { let key: String? }
                        let name: String?
                        let statusCategory: Category?

                        var completed: Bool {
                            if let key = statusCategory?.key { return key.lowercased() == "done" }
                            return ["done", "closed", "resolved", "canceled", "cancelled"].contains(
                                name?.lowercased() ?? "")
                        }
                    }
                    let summary: String?
                    let status: Status?
                    let project: JiraProject.Reference?
                    let components: [JiraProject.Reference]

                    init(from decoder: Decoder) throws {
                        enum Key: CodingKey { case summary, status, project, components }
                        let fields = try decoder.container(keyedBy: Key.self)
                        summary = try fields.decodeIfPresent(String.self, forKey: .summary)
                        status = try fields.decodeIfPresent(Status.self, forKey: .status)
                        // Bad mapping data must not hide the issue or guess a project default.
                        let values =
                            try? fields.decodeIfPresent([JiraProject.Reference].self, forKey: .components) ?? []
                        project = values == nil ? nil : try? fields.decode(JiraProject.Reference.self, forKey: .project)
                        var seen = Set<UInt64>()
                        components = (values ?? []).filter { seen.insert($0.id).inserted }
                    }
                }
                let id: String
                let key: String?
                let fields: Fields?
            }
            let issues: [Row]
            let nextPageToken: String?
            let isLast: Bool?
        }

        let access = account.access
        if verifyUser, try await currentUser(access) != account.accountID { throw JiraError.unauthorized }
        var issues: [JiraIssue] = []
        var seen = Set<UInt64>()
        var tokens = Set<String>()
        var next: String?
        repeat {
            var query = [
                URLQueryItem(
                    name: "jql",
                    value: "assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC, key ASC"),
                URLQueryItem(name: "fields", value: "key,summary,status,project,components"),
                URLQueryItem(name: "maxResults", value: "100"),
            ]
            if let next { query.append(URLQueryItem(name: "nextPageToken", value: next)) }
            let page: Page = try await get("search/jql", access, query)
            for row in page.issues {
                guard row.fields?.status?.completed != true else { continue }
                guard let number = UInt64(row.id), number > 0, String(number) == row.id
                else { throw JiraError.invalidResponse }
                guard seen.insert(number).inserted else { continue }
                issues.append(
                    JiraIssue(
                        id: WorkspaceTask(cloudID: access.cloudID, issueID: number), number: number,
                        key: row.key ?? "Unknown key", summary: row.fields?.summary ?? "No summary",
                        status: row.fields?.status?.name ?? "Unknown status",
                        project: row.fields?.project.map {
                            JiraProject(cloudID: access.cloudID, project: $0, components: row.fields?.components ?? [])
                        }))
            }
            if page.isLast == true { break }
            next = page.nextPageToken
            if let next {
                guard !next.isEmpty, tokens.insert(next).inserted else { throw JiraError.invalidResponse }
            } else if page.isLast == false {
                throw JiraError.invalidResponse
            }
        } while next != nil

        let mapping = issues.isEmpty ? .unmapped : try await criteriaField(account)
        return JiraAssignments(issues: issues, criteria: mapping)
    }

    private func criteriaField(_ account: JiraAccount) async throws -> CriteriaField {
        struct Field: Decodable {
            let id: String
            let name: String
            let custom: Bool?
        }
        let fields: [Field]
        do {
            fields = try await get("field", account.access)
        } catch JiraError.forbidden, JiraError.notFound, JiraError.invalidResponse {
            return .unavailable
        }
        let fieldID = /customfield_[0-9]+/
        let byID = account.criteriaField.wholeMatch(of: fieldID) != nil
        let matches = fields.filter { field in
            guard field.custom == true, field.id.wholeMatch(of: fieldID) != nil else { return false }
            if byID { return field.id == account.criteriaField }
            return field.name.caseInsensitiveCompare(account.criteriaField) == .orderedSame
        }
        guard let field = matches.first else { return .unmapped }
        return matches.count == 1 ? .mapped(field.id) : .ambiguous
    }

    func details(_ number: UInt64, account: JiraAccount, criteria: CriteriaField) async throws -> JiraDetails {
        struct Issue: Decodable {
            let id: String
            let fields: [String: JiraText]?
        }
        var fields = ["description"]
        if case .mapped(let id) = criteria { fields.append(id) }
        let issue: Issue = try await get(
            "issue/\(number)", account.access,
            [
                URLQueryItem(name: "fields", value: fields.joined(separator: ",")),
                URLQueryItem(name: "updateHistory", value: "false"),
            ])
        guard issue.id == String(number) else { throw JiraError.invalidResponse }
        var value: JiraText?
        if case .mapped(let id) = criteria { value = issue.fields?[id] }
        return JiraDetails(description: issue.fields?["description"], criteria: value)
    }

    func comments(_ number: UInt64, account: JiraAccount, start: Int) async throws -> JiraCommentPage {
        struct Page: Decodable {
            let startAt: Int
            let total: Int
            let comments: [JiraComment]
        }
        let page: Page = try await get(
            "issue/\(number)/comment", account.access,
            [
                URLQueryItem(name: "startAt", value: String(start)), URLQueryItem(name: "maxResults", value: "20"),
                URLQueryItem(name: "orderBy", value: "-created"),
            ])
        guard page.startAt == start, page.total >= 0, !page.comments.isEmpty || start >= page.total
        else { throw JiraError.invalidResponse }
        let end = start + page.comments.count
        return JiraCommentPage(comments: page.comments, nextStart: end < page.total ? end : nil)
    }

    private func get<T: Decodable>(
        _ path: String, _ access: JiraAccount.Access, _ query: [URLQueryItem] = []
    ) async throws -> T {
        var url = URLComponents()
        url.scheme = "https"
        url.host = "api.atlassian.com"
        url.path = "/ex/jira/\(access.cloudID.uuidString.lowercased())/rest/api/3/" + path
        if !query.isEmpty {
            url.queryItems = query
            // Preserve literal pluses in opaque pagination tokens on form-style servers.
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let destination = url.url else { throw JiraError.invalidResponse }
        var request = URLRequest(url: destination)
        let credential = Data("\(access.email):\(access.token)".utf8).base64EncodedString()
        request.setValue("Basic \(credential)", forHTTPHeaderField: "Authorization")
        return try await read(request)
    }

    private func read<T: Decodable>(_ request: URLRequest) async throws -> T {
        var request = request
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        try Task.checkCancellation()
        let result: (Data, URLResponse)
        do {
            result = try await transport(request)
        } catch {
            throw JiraError.network
        }
        try Task.checkCancellation()
        guard let response = result.1 as? HTTPURLResponse else { throw JiraError.invalidResponse }
        switch response.statusCode {
        case 200:
            guard let value = try? JSONDecoder().decode(T.self, from: result.0) else { throw JiraError.invalidResponse }
            return value
        case 300..<400: throw JiraError.redirect
        case 401: throw JiraError.unauthorized
        case 403: throw JiraError.forbidden
        case 404: throw JiraError.notFound
        case 429:
            let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
            throw JiraError.rateLimited(seconds)
        case 500..<600: throw JiraError.service
        default: throw JiraError.invalidResponse
        }
    }
}
