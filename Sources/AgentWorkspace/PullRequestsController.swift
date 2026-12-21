import Foundation
import Observation

struct PullRequestCheckout: Sendable {
    let repository: GitHubRepository
    let target: ReviewTarget

    @concurrent static func inspect(
        _ checkout: ReviewCheckout, review: ReviewGit = ReviewGit()
    ) async -> PullRequestCheckout? {
        guard !Task.isCancelled, let origin = try? review.git.githubRepository(in: checkout.repository),
            let target = try? review.inspect(checkout), target.branch != nil, !target.unborn,
            (try? review.git.githubRepository(in: checkout.repository)) == origin
        else { return nil }
        return PullRequestCheckout(repository: origin, target: target)
    }

    func matches(_ request: GitHubPullRequest) -> Bool {
        guard request.state == .open, target.branch != nil, !target.unborn, let head = request.headRepository else {
            return false
        }
        return target.sameBranch(as: request.headRef)
            && repository.slug.lowercased() == head.slug.lowercased()
    }
}

@MainActor
@Observable
final class PullRequestsController {
    struct CheckSnapshot: Identifiable {
        let id: String
        let number: UInt64
        let account: PullRequestViewer
        let scope: PullRequestScope
        let session: UUID
        let baseRepository: GitHubRepository
        let headRepository: GitHubRepository
        let commit: String
        let status: String
        let observed: Date
    }

    struct Link: Identifiable {
        let id: String
        let request: GitHubPullRequest?
    }

    struct Summary: Equatable {
        let open: Int
        let merged: Int
        let closed: Int
        let unavailable: Int

        var allMerged: Bool { merged > 0 && open + closed + unavailable == 0 }
    }

    private static let scopeKey = "pullRequests.scope"
    private let defaults: UserDefaults
    private let list: @Sendable (PullRequestScope, PullRequestFilter, String?) async throws -> PullRequestPage
    private let lookup: @Sendable (PullRequestScope, [String], String) async throws -> PullRequestLookup
    private let now: @MainActor () -> Date
    @ObservationIgnored private var feedChecks: [String: (request: GitHubPullRequest, observed: Date)] = [:]
    private var feedToken: UUID?
    private var linkToken: UUID?
    @ObservationIgnored private var linkTask: Task<PullRequestLookup, any Error>?
    private var cursors: Set<String> = []
    private var cursor: String?
    private var pageCount = 0
    private var linkedIDs: [String] = []
    private var linkRecords: [String: GitHubPullRequest] = [:]
    private var checkout: PullRequestCheckout?
    private var checkAccount: PullRequestViewer?
    private var checkCache: [CheckSnapshot] = []

    private(set) var visible = false
    private(set) var sessionID: UUID?
    private(set) var scope: PullRequestScope
    private(set) var filter = PullRequestFilter.open
    private(set) var viewer: PullRequestViewer?
    private(set) var rows: [GitHubPullRequest] = []
    private(set) var error: PullRequestError?
    private(set) var linkError = false
    private(set) var capped = false
    private(set) var checkoutRefresh = UUID()

    init(
        defaults: UserDefaults = .standard,
        list: @escaping @Sendable (PullRequestScope, PullRequestFilter, String?) async throws -> PullRequestPage =
            GitHubPullRequestClient().list,
        lookup: @escaping @Sendable (PullRequestScope, [String], String) async throws -> PullRequestLookup =
            GitHubPullRequestClient().lookup,
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.defaults = defaults
        self.list = list
        self.lookup = lookup
        self.now = now
        scope = PullRequestScope(rawValue: defaults.string(forKey: Self.scopeKey) ?? "") ?? .personal
    }

    var loading: Bool { feedToken != nil }
    var loadingLinks: Bool { linkToken != nil }
    var canLoadMore: Bool { cursor != nil && !loading }
    var unlinked: [GitHubPullRequest] {
        let linked = Set(linkedIDs)
        return rows.filter { !linked.contains($0.id) }
    }

    var links: [Link] { linkedIDs.map { Link(id: $0, request: linkRecords[$0]) } }

    var summary: Summary? {
        guard !linkedIDs.isEmpty else { return nil }
        let states = linkedIDs.compactMap { linkRecords[$0]?.state }
        return Summary(
            open: states.count(where: { $0 == .open }), merged: states.count(where: { $0 == .merged }),
            closed: states.count(where: { $0 == .closed }), unavailable: linkedIDs.count - states.count)
    }

    private var linkKey: String? {
        guard let viewer, let sessionID else { return nil }
        return "pullRequests.links.\(scope.rawValue).\(viewer.id).\(sessionID.uuidString)"
    }

    func activate() async {
        guard !visible, !Task.isCancelled else { return }
        visible = true
        await refresh()
    }

    func deactivate() {
        visible = false
        resetFeed()
        checkout = nil
    }

    func setScope(_ scope: PullRequestScope) async {
        guard scope != self.scope, !Task.isCancelled else { return }
        self.scope = scope
        defaults.set(scope.rawValue, forKey: Self.scopeKey)
        await refresh()
    }

    func setFilter(_ filter: PullRequestFilter) async {
        guard filter != self.filter, !Task.isCancelled else { return }
        self.filter = filter
        await refresh()
    }

    func selectSession(_ id: UUID?) async {
        guard id != sessionID, !Task.isCancelled else { return }
        sessionID = id
        checkout = nil
        readLinks()
        await resolveLinks()
    }

    func updateCheckout(_ checkout: PullRequestCheckout?, session: UUID) {
        guard visible, sessionID == session, !Task.isCancelled else { return }
        self.checkout = checkout
        cacheFeedChecks(feedChecks.values.compactMap { checkout?.matches($0.request) == true ? $0.request.id : nil })
    }

    func suggests(_ request: GitHubPullRequest) -> Bool {
        sessionID != nil && !linkedIDs.contains(request.id) && checkout?.matches(request) == true
    }

    func link(_ id: String, to session: UUID) {
        guard visible, sessionID == session, let key = linkKey, !linkedIDs.contains(id),
            let row = rows.first(where: { $0.id == id })
        else { return }
        linkedIDs.append(id)
        linkRecords[id] = row
        cacheFeedChecks([id])
        defaults.set(linkedIDs, forKey: key)
    }

    func unlink(_ id: String, from session: UUID) {
        guard visible, sessionID == session, let key = linkKey, linkedIDs.contains(id) else { return }
        linkedIDs.removeAll { $0 == id }
        linkRecords[id] = nil
        checkCache.removeAll { $0.session == session && $0.id == id }
        if linkedIDs.isEmpty {
            defaults.removeObject(forKey: key)
            cancelLinkLookup()
            linkError = false
        } else {
            defaults.set(linkedIDs, forKey: key)
        }
    }

    func refresh() async {
        guard visible, !Task.isCancelled else { return }
        resetFeed()
        checkout = nil
        checkoutRefresh = UUID()
        await loadPage(after: nil)
    }

    func loadMore() async {
        guard visible, !loading, pageCount < GitHubPullRequestClient.maxPages, let cursor else { return }
        await loadPage(after: cursor)
    }

    private func loadPage(after cursor: String?) async {
        guard !Task.isCancelled else { return }
        let token = UUID()
        feedToken = token
        defer { if feedToken == token { feedToken = nil } }

        do {
            let page = try await list(scope, filter, cursor)
            guard feedToken == token, !Task.isCancelled else { return }
            if let viewer, viewer.id != page.viewer.id {
                throw PullRequestError.accountChanged
            }
            guard page.viewer.valid, page.nextCursor.map({ !cursors.contains($0) && $0 != cursor }) ?? true else {
                throw PullRequestError.invalid
            }
            let observed = now()
            for row in page.rows { feedChecks[row.id] = (row, observed) }
            let firstPage = viewer == nil
            if checkAccount?.id != page.viewer.id { checkCache.removeAll() }
            checkAccount = page.viewer
            viewer = page.viewer
            var known = Set(rows.map(\.id))
            rows.append(contentsOf: page.rows.filter { known.insert($0.id).inserted })
            rows.sort { $0.updatedAt > $1.updatedAt }
            pageCount += 1
            capped =
                (pageCount >= GitHubPullRequestClient.maxPages && page.nextCursor != nil)
                || (page.nextCursor == nil && page.exceedsSearchLimit)
            self.cursor = capped ? nil : page.nextCursor
            if let cursor = page.nextCursor { cursors.insert(cursor) }
            if firstPage { readLinks() }
            for row in page.rows where linkedIDs.contains(row.id) { linkRecords[row.id] = row }
            cacheChecks(page.rows.filter { linkedIDs.contains($0.id) || checkout?.matches($0) == true }, at: observed)
            feedToken = nil
            await resolveLinks()
        } catch {
            guard feedToken == token, !Task.isCancelled else { return }
            if error as? PullRequestError == .accountChanged { clearCheckAccount() }
            resetFeed()
            checkout = nil
            self.error = error as? PullRequestError ?? .request
        }
    }

    func resolveLinks() async {
        guard visible, let expectedViewer = viewer, !Task.isCancelled else { return }
        cancelLinkLookup()
        let token = UUID()
        linkToken = token
        linkError = false
        defer { if linkToken == token { cancelLinkLookup() } }

        let missing = linkedIDs.filter { linkRecords[$0] == nil }
        for start in stride(from: 0, to: missing.count, by: GitHubPullRequestClient.pageSize) {
            let ids = Array(missing[start..<min(start + GitHubPullRequestClient.pageSize, missing.count)])
            let task = Task { [lookup, scope] in try await lookup(scope, ids, expectedViewer.id) }
            linkTask = task
            do {
                let response = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
                guard linkToken == token, !Task.isCancelled else { return }
                guard response.viewer.id == expectedViewer.id else { throw PullRequestError.accountChanged }
                let currentIDs = Set(linkedIDs)
                let verified = response.rows.filter { currentIDs.contains($0.id) && ids.contains($0.id) }
                cacheChecks(verified, at: now())
                for row in verified {
                    linkRecords[row.id] = row
                }
            } catch {
                guard linkToken == token, !Task.isCancelled else { return }
                if error as? PullRequestError == .accountChanged {
                    clearCheckAccount()
                    resetFeed()
                    checkout = nil
                    self.error = .accountChanged
                    return
                }
                linkError = true
            }
        }
    }

    func checks(session: UUID, repository: GitHubRepository, revision: String) -> [CheckSnapshot] {
        guard let checkAccount, session == sessionID else { return [] }
        return checkCache.filter {
            $0.account.id == checkAccount.id && $0.scope == scope && $0.session == session
                && $0.headRepository.slug.lowercased() == repository.slug.lowercased()
                && $0.commit == revision.lowercased()
        }
    }

    private func cacheFeedChecks(_ ids: [String]) {
        for id in ids {
            guard let record = feedChecks[id] else { continue }
            cacheChecks([record.request], at: record.observed)
        }
    }

    private func cacheChecks(_ requests: [GitHubPullRequest], at observed: Date) {
        guard let viewer, let sessionID else { return }
        for request in requests {
            let sameRequest: (CheckSnapshot) -> Bool = {
                $0.id == request.id && $0.session == sessionID && $0.scope == self.scope && $0.account.id == viewer.id
            }
            if checkCache.contains(where: { sameRequest($0) && $0.observed > observed }) { continue }
            checkCache.removeAll(where: sameRequest)
            guard let commit = request.checkCommit, let status = request.checkState,
                ["EXPECTED", "ERROR", "FAILURE", "PENDING", "SUCCESS"].contains(status),
                let headRepository = request.headRepository
            else { continue }
            checkCache.append(
                .init(
                    id: request.id, number: request.number, account: viewer, scope: scope,
                    session: sessionID, baseRepository: request.repository, headRepository: headRepository,
                    commit: commit, status: status, observed: observed))
        }
        if checkCache.count > 64 { checkCache.removeFirst(checkCache.count - 64) }
    }

    private func clearCheckAccount() {
        checkAccount = nil
        checkCache.removeAll()
    }

    private func cancelLinkLookup() {
        linkTask?.cancel()
        linkTask = nil
        linkToken = nil
    }

    private func readLinks() {
        cancelLinkLookup()
        linkError = false
        linkedIDs = []
        linkRecords = [:]
        guard let linkKey else { return }
        var known = Set<String>()
        linkedIDs = (defaults.stringArray(forKey: linkKey) ?? []).filter {
            GitHubPullRequestClient.validID($0) && known.insert($0).inserted
        }
        let linked = Set(linkedIDs)
        for row in rows where linked.contains(row.id) { linkRecords[row.id] = row }
        cacheFeedChecks(linkedIDs)
    }

    private func resetFeed() {
        feedToken = nil
        viewer = nil
        rows = []
        feedChecks = [:]
        cursors = []
        cursor = nil
        pageCount = 0
        capped = false
        error = nil
        readLinks()
    }
}
