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
    private var feedToken: UUID?
    private var linkToken: UUID?
    @ObservationIgnored private var linkTask: Task<PullRequestLookup, any Error>?
    private var cursors: Set<String> = []
    private var cursor: String?
    private var pageCount = 0
    private var linkedIDs: [String] = []
    private var linkRecords: [String: GitHubPullRequest] = [:]
    private var checkout: PullRequestCheckout?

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
            GitHubPullRequestClient().lookup
    ) {
        self.defaults = defaults
        self.list = list
        self.lookup = lookup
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
        defaults.set(linkedIDs, forKey: key)
    }

    func unlink(_ id: String, from session: UUID) {
        guard visible, sessionID == session, let key = linkKey, linkedIDs.contains(id) else { return }
        linkedIDs.removeAll { $0 == id }
        linkRecords[id] = nil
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
            let firstPage = viewer == nil
            viewer = page.viewer
            var known = Set(rows.map(\.id))
            rows.append(contentsOf: page.rows.filter { known.insert($0.id).inserted })
            rows.sort { $0.updatedAt > $1.updatedAt }
            pageCount += 1
            capped = (pageCount >= GitHubPullRequestClient.maxPages && page.nextCursor != nil)
                || (page.nextCursor == nil && page.exceedsSearchLimit)
            self.cursor = capped ? nil : page.nextCursor
            if let cursor = page.nextCursor { cursors.insert(cursor) }
            if firstPage { readLinks() }
            for row in page.rows where linkedIDs.contains(row.id) { linkRecords[row.id] = row }
            feedToken = nil
            await resolveLinks()
        } catch {
            guard feedToken == token, !Task.isCancelled else { return }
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
                for row in response.rows where currentIDs.contains(row.id) && ids.contains(row.id) {
                    linkRecords[row.id] = row
                }
            } catch {
                guard linkToken == token, !Task.isCancelled else { return }
                if error as? PullRequestError == .accountChanged {
                    resetFeed()
                    checkout = nil
                    self.error = .accountChanged
                    return
                }
                linkError = true
            }
        }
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
    }

    private func resetFeed() {
        feedToken = nil
        viewer = nil
        rows = []
        cursors = []
        cursor = nil
        pageCount = 0
        capped = false
        error = nil
        readLinks()
    }
}
