import Foundation
import Observation

@MainActor
@Observable
final class JiraController {
    enum Connection {
        case initial, restoring, disconnected, connecting, saving, connected, forgetting, restoreFailed, forgetFailed
    }

    private let client: JiraClient
    private let store: any JiraCredentialStore
    private var account: JiraAccount?
    private var pendingRemoval: String?
    private var selectedTask: WorkspaceTask = .explore
    private var assignments: JiraAssignments?
    @ObservationIgnored private var login: Task<Void, Never>?
    @ObservationIgnored private var search: Task<Void, Never>?
    @ObservationIgnored private var context: Task<Void, Never>?

    private(set) var connection: Connection = .initial
    private(set) var loginError: JiraError?
    private(set) var loading = false
    private(set) var listError: JiraError?
    private(set) var visibleIssues: [JiraIssue] = []
    private(set) var statuses: [String] = []
    var query = "" { didSet { filter() } }
    var status: String? { didSet { filter() } }

    private(set) var issue: JiraIssue?
    private(set) var details: JiraDetails?
    private(set) var detailError: JiraError?
    private(set) var comments: [JiraComment] = []
    private(set) var loadingComments = false
    private(set) var commentError: JiraError?
    private(set) var nextComment: Int?

    var showsAssignments: Bool { connection == .connected }

    var recoveryMessage: String? {
        switch connection {
        case .restoreFailed: JiraError.keychain.message
        case .forgetFailed: "The saved account could not be removed. Unlock Keychain and try again."
        default: nil
        }
    }

    func retryConnectionRecovery() async {
        switch connection {
        case .restoreFailed: await restore()
        case .forgetFailed: await disconnect()
        default: break
        }
    }

    var site: String? { account?.site }
    var issueLink: IssueLink? {
        guard let issue, let site else { return nil }
        return IssueLink(jira: issue, site: site)
    }
    var assignedIssues: [JiraIssue] { assignments?.issues ?? [] }
    var hasAssignments: Bool { !assignedIssues.isEmpty }
    var criteria: CriteriaField { assignments?.criteria ?? .unmapped }

    init(client: JiraClient = JiraClient(), store: any JiraCredentialStore = JiraKeychain()) {
        self.client = client
        self.store = store
    }

    func restore() async {
        guard connection == .initial || connection == .restoreFailed else { return }
        connection = .restoring
        do {
            account = try await store.load()
            connection = account == nil ? .disconnected : .connected
            refresh()
        } catch {
            connection = .restoreFailed
        }
    }

    func connect(site: String, email: String, token: String, criteriaField: String) {
        guard connection == .disconnected else { return }
        connection = .connecting
        loginError = nil
        login = Task {
            do {
                let saved = try await client.authenticate(
                    site: site, email: email, token: token, criteriaField: criteriaField)
                try Task.checkCancellation()
                connection = .saving
                try await store.save(saved)
                account = saved
                connection = .connected
                refresh(verifyUser: false)
            } catch {
                guard !Task.isCancelled else { return }
                loginError = error as? JiraError ?? .keychain
                connection = .disconnected
            }
        }
    }

    func cancelLogin() {
        guard connection == .connecting || connection == .disconnected else { return }
        login?.cancel()
        loginError = nil
        connection = .disconnected
    }

    func disconnect() async {
        guard connection == .connected || connection == .forgetFailed,
            let scope = account?.scope ?? pendingRemoval
        else { return }
        connection = .forgetting
        pendingRemoval = scope
        account = nil
        clearAssignments()
        query = ""
        status = nil
        do {
            try await store.remove(scope: scope)
            pendingRemoval = nil
            connection = .disconnected
        } catch {
            connection = .forgetFailed
        }
    }

    func refresh(verifyUser: Bool = true) {
        guard let account else { return }
        clearAssignments()
        loading = true
        search = Task {
            do {
                let result = try await client.assignments(account, verifyUser: verifyUser)
                try Task.checkCancellation()
                display(result)
            } catch {
                guard !Task.isCancelled else { return }
                listError = error as? JiraError ?? .invalidResponse
            }
            loading = false
        }
    }

    private func clearAssignments() {
        search?.cancel()
        assignments = nil
        statuses = []
        loading = false
        listError = nil
        filter()
    }

    private func display(_ result: JiraAssignments) {
        assignments = result
        statuses = Set(result.issues.map(\.status)).sorted()
        if let status, !statuses.contains(status) {
            self.status = nil
        } else {
            filter()
        }
    }

    private func lostAccess(_ error: JiraError, to issue: JiraIssue) {
        if error == .unauthorized {
            clearAssignments()
        } else if let assignments {
            let remaining = assignments.issues.filter { $0.id != issue.id }
            display(JiraAssignments(issues: remaining, criteria: assignments.criteria))
        }
        listError = error
    }

    private func filter() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        visibleIssues = assignments?.issues.filter { $0.matches(search: text, status: status) } ?? []
        select(selectedTask)
    }

    func select(_ task: WorkspaceTask) {
        selectedTask = task.source
        let current = visibleIssues.first { $0.id == selectedTask }
        guard current?.id != issue?.id else { return }
        context?.cancel()
        issue = current
        details = nil
        detailError = nil
        comments = []
        loadingComments = false
        commentError = nil
        nextComment = nil
        guard let current, let account, let criteria = assignments?.criteria else { return }
        context = Task {
            do {
                let result = try await client.details(current.number, account: account, criteria: criteria)
                try Task.checkCancellation()
                details = result
                nextComment = 0
                loadComments()
            } catch {
                guard !Task.isCancelled else { return }
                let failure = error as? JiraError ?? .invalidResponse
                if failure == .unauthorized || failure == .forbidden || failure == .notFound {
                    lostAccess(failure, to: current)
                } else {
                    detailError = failure
                }
            }
        }
    }

    func loadComments() {
        guard !loadingComments, let start = nextComment, let issue, let account else { return }
        loadingComments = true
        commentError = nil
        context = Task {
            do {
                let page = try await client.comments(issue.number, account: account, start: start)
                try Task.checkCancellation()
                var seen = Set(comments.map(\.id))
                comments += page.comments.filter { seen.insert($0.id).inserted }
                nextComment = page.nextStart
            } catch {
                guard !Task.isCancelled else { return }
                let failure = error as? JiraError ?? .invalidResponse
                if failure == .unauthorized || failure == .notFound {
                    lostAccess(failure, to: issue)
                    return
                }
                if failure == .forbidden {
                    comments = []
                    nextComment = 0
                }
                commentError = failure
            }
            loadingComments = false
        }
    }
}
