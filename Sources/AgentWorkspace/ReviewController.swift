import AppKit
import Observation

struct ReviewComparison: Identifiable {
    let checkout: ReviewCheckout
    var snapshot: ReviewSnapshot?
    var checked: Date?
    var problem: String?
    var branchRequest: ReviewBranchRequest?

    var id: String { checkout.path }
}

@MainActor
@Observable
final class ReviewController {
    private let git: ReviewGit
    private let pasteboard: NSPasteboard?

    private(set) var context: ReviewContext?
    private(set) var visit = UUID()
    private(set) var busy = false
    private(set) var comparisons: [ReviewComparison] = []
    var browser = ReviewFileBrowser()
    var error: String?

    var snapshot: ReviewSnapshot? { comparisons.first?.snapshot }
    var stale: String? { comparisons.first?.problem }
    var primaryCheckout: ReviewCheckout? { comparisons.first?.checkout }
    var usingSessionWorktree: Bool { primaryCheckout != nil && primaryCheckout != context?.checkout }
    var excludedRepositoryPaths: Set<String> {
        var paths = Set(comparisons.map(\.id))
        if let launch = context?.checkout { paths.insert(launch.path) }
        return paths
    }

    func canRemoveRepository(_ path: String) -> Bool {
        comparisons.dropFirst().contains { $0.id == path }
    }

    var selectedComparison: ReviewComparison? {
        guard let root = browser.root else { return comparisons.first }
        return comparisons.first { $0.id == root }
    }

    var selectedLineTotals: ReviewFileBrowser.LineTotals? {
        guard let comparison = selectedComparison, comparison.problem == nil, let snapshot = comparison.snapshot
        else { return nil }
        return browser.lineTotals(for: snapshot.files)
    }

    @ObservationIgnored private var additions: [ReviewContext: [ReviewCheckout]] = [:]
    @ObservationIgnored private var savedViewed: [ReviewContext: [ViewedScope: ViewedFiles]] = [:]
    @ObservationIgnored private var checkRequest: UUID?

    private struct ViewedScope: Hashable {
        let checkout: ReviewCheckout
        let request: ReviewBranchRequest?
    }

    // Keep only change metadata between visits. A fresh snapshot gets new file IDs.
    private struct ViewedFiles {
        let target: ReviewTarget
        let branch: ReviewBranch?
        let files: [ReviewFile.Key: ReviewFile]

        func matchingIDs(in snapshot: ReviewSnapshot) -> Set<UUID> {
            guard branch == snapshot.branch, target.sameBranch(as: snapshot.target.branch),
                target.branch != nil || target.head == snapshot.target.head
            else { return [] }
            return Set(
                snapshot.files.compactMap { file in
                    files[file.key]?.matches(file) == true ? file.id : nil
                })
        }
    }

    init(git: ReviewGit = ReviewGit(), pasteboard: NSPasteboard? = nil) {
        self.git = git
        self.pasteboard = pasteboard
    }

    func label(for checkout: ReviewCheckout) -> String {
        let duplicate = comparisons.contains { $0.id != checkout.path && $0.checkout.name == checkout.name }
        return ReviewFile.display(duplicate ? checkout.path : checkout.name)
    }

    func leave() {
        for comparison in comparisons { rememberViewed(comparison) }
        visit = UUID()
        checkRequest = nil
        context = nil
        busy = false
        comparisons = []
        browser = ReviewFileBrowser()
        error = nil
    }

    private func rememberViewed(_ comparison: ReviewComparison) {
        guard let context, comparison.problem == nil, let snapshot = comparison.snapshot
        else { return }
        var marked: [ReviewFile.Key: ReviewFile] = [:]
        for file in snapshot.files where file.problem == nil && browser.viewed.contains(file.id) {
            marked[file.key] = file
        }
        let scope = ViewedScope(checkout: comparison.checkout, request: comparison.branchRequest)
        savedViewed[context, default: [:]][scope] = marked.isEmpty
            ? nil : ViewedFiles(target: snapshot.target, branch: snapshot.branch, files: marked)
    }

    func open(
        _ context: ReviewContext,
        initialCheckout: (@MainActor (_ isCurrent: () -> Bool) async -> SessionCheckoutLocation?)? = nil
    ) async {
        guard !Task.isCancelled else { return }
        leave()
        self.context = context
        guard let checkout = context.checkout else { return }
        comparisons = ([checkout] + (additions[context] ?? [])).map { ReviewComparison(checkout: $0) }
        let token = visit
        busy = true
        defer { if token == visit { busy = false } }
        if context.sessionID != nil, let initialCheckout {
            let suggestion = await initialCheckout { token == self.visit }
            guard token == visit, !Task.isCancelled else { return }
            if let suggestion {
                busy = false
                await chooseSessionCheckout(suggestion, visit: token)
                guard token == visit, !Task.isCancelled else { return }
                busy = true
            }
        }
        await readComparisons(visit: token)
    }

    func chooseSessionCheckout(_ choice: SessionCheckoutLocation?, visit token: UUID) async {
        guard let context, context.sessionID != nil, let original = context.checkout,
            let oldPrimary = primaryCheckout, !Task.isCancelled
        else { return }
        let checkout = choice?.checkout ?? original
        guard checkout != oldPrimary, checkout.repository == original.repository,
            choice == nil || checkout.path != original.path,
            begin(token)
        else { return }
        defer { if token == visit { busy = false } }
        let read = Task.detached(priority: .utility) { [git] in try git.read(checkout) }
        let result = await withTaskCancellationHandler { await read.result } onCancel: { read.cancel() }
        guard token == visit, !Task.isCancelled else { return }
        switch result {
        case .failure(let failure):
            error = failure.localizedDescription
        case .success(let snapshot):
            if let choice, !snapshot.target.sameBranch(as: choice.branch == "Detached HEAD" ? nil : choice.branch) {
                error = "The worktree changed branches. Choose it again once its activity updates."
                return
            }
            let extras = (additions[context] ?? []).filter { $0.path != checkout.path && $0.path != original.path }
            let retained = extras.map { extra in
                comparisons.first { $0.checkout == extra } ?? ReviewComparison(checkout: extra)
            }
            for comparison in comparisons where !extras.contains(comparison.checkout) {
                rememberViewed(comparison)
            }
            visit = UUID()
            checkRequest = nil
            let scope = ViewedScope(checkout: checkout, request: nil)
            let saved = savedViewed[context]?.removeValue(forKey: scope)
            let marks = browser.viewed.union(saved?.matchingIDs(in: snapshot) ?? [])
            comparisons = [ReviewComparison(checkout: checkout, snapshot: snapshot, checked: snapshot.date)] + retained
            browser = ReviewFileBrowser()
            updateBrowser(restoring: marks)
            let selectedVisit = visit
            defer { if selectedVisit == visit { busy = false } }
            if comparisons.dropFirst().contains(where: { $0.snapshot == nil }) {
                await readComparisons(visit: selectedVisit, startingAt: 1)
            }
        }
    }

    private func begin(_ token: UUID) -> Bool {
        guard visit == token, !busy, !comparisons.isEmpty else { return false }
        busy = true
        checkRequest = nil
        error = nil
        return true
    }

    func baseRefs(for checkout: ReviewCheckout) async throws -> [Data] {
        let read = Task.detached(priority: .utility) { [git] in try git.baseRefs(checkout) }
        return try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
    }

    func chooseComparison(_ request: ReviewBranchRequest?, at checkout: ReviewCheckout, visit: UUID) async {
        guard !Task.isCancelled, let index = comparisons.firstIndex(where: { $0.checkout == checkout }),
            comparisons[index].branchRequest != request, begin(visit)
        else { return }
        defer { if self.visit == visit { busy = false } }
        rememberViewed(comparisons[index])
        comparisons[index] = ReviewComparison(checkout: checkout, branchRequest: request)
        browser.clearFilters()
        updateBrowser()
        await readComparisons(visit: visit, startingAt: index, onlyOne: true)
        if !Task.isCancelled, self.visit == visit, let first = browser.matches.first(where: { $0.root == checkout.path }) {
            browser.jump(to: first.file.id)
        }
    }

    func refresh(visit: UUID) async {
        guard begin(visit) else { return }
        defer { if visit == self.visit { busy = false } }
        await readComparisons(visit: visit)
    }

    func checkForChanges(visit: UUID) async {
        guard !busy, self.visit == visit, !comparisons.isEmpty else { return }
        await readComparisons(visit: visit)
    }

    func addRepositories(_ urls: [URL], visit: UUID) async {
        guard let context, !urls.isEmpty, begin(visit) else { return }
        defer { if visit == self.visit { busy = false } }
        var included = excludedRepositoryPaths
        var chosen: [ReviewComparison] = []
        var problems: [String] = []
        for url in urls {
            do {
                let checkout = try await Task.detached { [git] in try git.checkout(at: url) }.value
                if included.insert(checkout.path).inserted { chosen.append(ReviewComparison(checkout: checkout)) }
            } catch {
                problems.append("\(ReviewFile.display(url.lastPathComponent)): \(error.localizedDescription)")
            }
            guard self.visit == visit, !Task.isCancelled else { return }
        }
        if !problems.isEmpty { error = problems.joined(separator: "\n") }
        guard !chosen.isEmpty else { return }
        let start = comparisons.count
        comparisons.append(contentsOf: chosen)
        additions[context, default: []].append(contentsOf: chosen.map(\.checkout))
        browser.clearFilters()
        let selection = browser.selection
        await readComparisons(visit: visit, startingAt: start)
        guard self.visit == visit, !browser.filtering, browser.selection == selection else { return }
        let added = Set(chosen.map(\.id))
        if let first = browser.matches.first(where: { added.contains($0.root) }) {
            browser.jump(to: first.file.id)
        }
    }

    func removeRepository(_ path: String, visit: UUID) {
        guard self.visit == visit, !busy, let context,
            let index = comparisons.indices.dropFirst().first(where: { comparisons[$0].id == path })
        else { return }
        checkRequest = nil
        let removed = comparisons.remove(at: index)
        savedViewed[context] = savedViewed[context]?.filter { $0.key.checkout != removed.checkout }
        additions[context]?.removeAll { $0.path == path }
        updateBrowser()
    }

    private func updateBrowser(restoring marks: Set<UUID> = []) {
        browser.load(comparisons.map { ($0.id, $0.problem == nil ? $0.snapshot?.files ?? [] : []) }, restoring: marks)
    }

    // Polls never block interaction. A user refresh, changed repository list or new visit supersedes them.
    private func readComparisons(visit token: UUID, startingAt start: Int = 0, onlyOne: Bool = false) async {
        let request = UUID()
        checkRequest = request
        let end = onlyOne ? start + 1 : comparisons.count
        for index in start..<end {
            let comparison = comparisons[index]
            let read = Task.detached(priority: .utility) { [git] in
                try git.read(comparison.checkout, branch: comparison.branchRequest, reusing: comparison.snapshot)
            }
            let result = await withTaskCancellationHandler {
                await read.result
            } onCancel: {
                read.cancel()
            }
            guard visit == token, checkRequest == request, !Task.isCancelled else { return }
            switch result {
            case .success(let snapshot):
                if comparisons[index].problem == nil, comparison.snapshot?.digest == snapshot.digest {
                    comparisons[index].checked = snapshot.date
                } else {
                    // A commit renews every file ID, even for unrelated working tree edits.
                    if comparison.snapshot?.target.head != snapshot.target.head { rememberViewed(comparison) }
                    let scope = ViewedScope(checkout: comparison.checkout, request: comparison.branchRequest)
                    let saved = context.flatMap { savedViewed[$0]?.removeValue(forKey: scope) }
                    comparisons[index] = ReviewComparison(
                        checkout: comparison.checkout, snapshot: snapshot, checked: snapshot.date,
                        branchRequest: comparison.branchRequest)
                    updateBrowser(restoring: saved?.matchingIDs(in: snapshot) ?? [])
                }
            case .failure(let error):
                invalidate(error.localizedDescription, at: index)
            }
        }
    }

    private func invalidate(_ reason: String, at index: Int) {
        guard comparisons[index].problem != reason else { return }
        rememberViewed(comparisons[index])
        comparisons[index].problem = reason
        updateBrowser()
    }

    // Give previews priority, then count hidden and offscreen changes without rendering them.
    private var nextBatch: (root: String, ids: Set<UUID>, statsOnly: Bool)? {
        if let batch = browser.nextBatch { return (batch.root, batch.ids, false) }
        guard case .pending(let ids) = selectedLineTotals, let root = selectedComparison?.id else { return nil }
        return (root, ids, true)
    }

    func loadPreviews(visit: UUID, request: UUID) async {
        while !Task.isCancelled, self.visit == visit, browser.loadRequest == request,
            let batch = nextBatch,
            let index = comparisons.firstIndex(where: { $0.id == batch.root }),
            let snapshot = comparisons[index].snapshot
        {
            let read = Task.detached { [git] in
                try git.patches(batch.ids, in: snapshot, statsOnly: batch.statsOnly)
            }
            let result = await withTaskCancellationHandler {
                await read.result
            } onCancel: {
                read.cancel()
            }
            guard !Task.isCancelled, self.visit == visit, browser.loadRequest == request else { return }
            switch result {
            case .success(let previews): browser.apply(previews, statsOnly: batch.statsOnly)
            case .failure(let error):
                invalidate(error.localizedDescription, at: index)
                return
            }
        }
    }

    func selectionText(_ rows: IndexSet, in diff: ReviewDiff, visit: UUID, includeCode: Bool) -> String? {
        guard self.visit == visit, browser.diff.id == diff.id, !rows.isEmpty else { return nil }
        var parts = [String]()
        for section in diff.sections where rows.intersects(integersIn: section.lines) {
            guard let comparison = comparisons.first(where: { $0.id == section.root }),
                comparison.problem == nil, let snapshot = comparison.snapshot,
                var text = section.excerpt(rows, includeCode: includeCode)
            else { return nil }
            if usingSessionWorktree {
                let branch = ReviewFile.display(snapshot.target.branch ?? "Detached HEAD")
                let path = ReviewFile.display(snapshot.target.checkout.path)
                text = includeCode ? "Checkout: \(path) (\(branch))\n" + text : "\(path) (\(branch)) / " + text
            } else if comparisons.count > 1 {
                let branch = ReviewFile.display(snapshot.target.branch ?? "Detached HEAD")
                let repository = label(for: comparison.checkout)
                text = includeCode ? "Repository: \(repository) (\(branch))\n" + text : "\(repository) (\(branch)) / " + text
            }
            parts.append(text)
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: includeCode ? "\n\n" : ", ")
    }

    func copyLines(_ rows: IndexSet, in diff: ReviewDiff, visit: UUID) -> Bool {
        guard let text = selectionText(rows, in: diff, visit: visit, includeCode: true) else { return false }
        let board = pasteboard ?? .general
        board.clearContents()
        guard board.setString(text, forType: .string) else {
            error = "Could not copy the selected lines."
            return false
        }
        return true
    }
}
