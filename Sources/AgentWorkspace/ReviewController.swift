import AppKit
import Observation

struct ReviewComparison: Identifiable {
    let checkout: ReviewCheckout
    var snapshot: ReviewSnapshot?
    var checked: Date?
    var problem: String?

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
    @ObservationIgnored private var savedViewed: [ReviewContext: [ReviewCheckout: ViewedFiles]] = [:]
    @ObservationIgnored private var checkRequest: UUID?

    // Keep only change metadata between visits. A fresh snapshot gets new file IDs.
    private struct ViewedFiles {
        let target: ReviewTarget
        let files: [ReviewFile.Key: ReviewFile]

        func matchingIDs(in snapshot: ReviewSnapshot) -> Set<UUID> {
            guard target.sameBranch(as: snapshot.target.branch),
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
        guard let context, comparison.problem == nil, let snapshot = comparison.snapshot, !browser.viewed.isEmpty
        else { return }
        var marked: [ReviewFile.Key: ReviewFile] = [:]
        for file in snapshot.files where file.problem == nil && browser.viewed.contains(file.id) {
            marked[file.key] = file
        }
        guard !marked.isEmpty else { return }
        savedViewed[context, default: [:]][comparison.checkout] = ViewedFiles(target: snapshot.target, files: marked)
    }

    func open(_ context: ReviewContext) async {
        guard !Task.isCancelled else { return }
        leave()
        self.context = context
        guard let checkout = context.checkout else { return }
        comparisons = ([checkout] + (additions[context] ?? [])).map { ReviewComparison(checkout: $0) }
        await refresh(visit: visit)
    }

    private func begin(_ token: UUID) -> Bool {
        guard visit == token, !busy, !comparisons.isEmpty else { return false }
        busy = true
        checkRequest = nil
        error = nil
        return true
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
        var included = Set(comparisons.map(\.id))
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
        additions[context] = comparisons.dropFirst().map(\.checkout)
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
            let index = comparisons.firstIndex(where: { $0.id == path }), index > 0
        else { return }
        checkRequest = nil
        let removed = comparisons.remove(at: index)
        savedViewed[context]?[removed.checkout] = nil
        additions[context] = comparisons.count == 1 ? nil : comparisons.dropFirst().map(\.checkout)
        updateBrowser()
    }

    private func updateBrowser(restoring marks: Set<UUID> = []) {
        browser.load(comparisons.map { ($0.id, $0.problem == nil ? $0.snapshot?.files ?? [] : []) }, restoring: marks)
    }

    // Polls never block interaction. A user refresh, changed repository list or new visit supersedes them.
    private func readComparisons(visit token: UUID, startingAt start: Int = 0) async {
        let request = UUID()
        checkRequest = request
        for index in start..<comparisons.count {
            let comparison = comparisons[index]
            let read = Task.detached(priority: .utility) { [git] in
                try git.read(comparison.checkout, reusing: comparison.snapshot)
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
                    let saved = context.flatMap { savedViewed[$0]?.removeValue(forKey: comparison.checkout) }
                    comparisons[index] = ReviewComparison(
                        checkout: comparison.checkout, snapshot: snapshot, checked: snapshot.date)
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
            if comparisons.count > 1 {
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
