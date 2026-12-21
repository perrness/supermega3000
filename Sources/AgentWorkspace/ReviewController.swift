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
    @ObservationIgnored private var checkRequest: UUID?
    @ObservationIgnored private var markRequest: UUID?
    private(set) var marking: UUID?
    private(set) var checkpoints: [UUID: ReviewCheckpoint] = [:]
    private let checkpointStore: ReviewCheckpointStore
    private(set) var guideRequest: ReviewGuideRequest?
    private(set) var guide: ReviewGuide?
    var guideIssue: ReviewRequirements.Issue = .none
    private(set) var requirementDecisions: [String: ReviewRequirements.Decision] = [:]

    private var requirementEvidence: [String: (ReviewRequirementEvidence.Key, ReviewRequirementEvidence.Record)] = [:]

    init(git: ReviewGit = ReviewGit(), pasteboard: NSPasteboard? = nil) {
        self.git = git
        checkpointStore = ReviewCheckpointStore(workspace: git.store)
        self.pasteboard = pasteboard
    }

    func label(for checkout: ReviewCheckout) -> String {
        let duplicate = comparisons.contains { $0.id != checkout.path && $0.checkout.name == checkout.name }
        return ReviewFile.display(duplicate ? checkout.path : checkout.name)
    }

    func leave() {
        visit = UUID()
        checkRequest = nil
        markRequest = nil
        marking = nil
        checkpoints = [:]
        guideRequest = nil
        guide = nil
        requirementDecisions = [:]
        requirementEvidence = [:]
        context = nil
        busy = false
        comparisons = []
        browser = ReviewFileBrowser()
        error = nil
    }

    func open(
        _ context: ReviewContext,
        selectedCheckoutContext: ReviewContext? = nil,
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
        if context.sessionID != nil, context != selectedCheckoutContext, let initialCheckout {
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
        let result = await withTaskCancellationHandler {
            await read.result
        } onCancel: {
            read.cancel()
        }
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
            visit = UUID()
            checkRequest = nil
            markRequest = nil
            marking = nil
            comparisons = [ReviewComparison(checkout: checkout, snapshot: snapshot, checked: snapshot.date)] + retained
            browser = ReviewFileBrowser()
            updateBrowser()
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
        return try await withTaskCancellationHandler {
            try await read.value
        } onCancel: {
            read.cancel()
        }
    }

    func chooseComparison(_ request: ReviewBranchRequest?, at checkout: ReviewCheckout, visit: UUID) async {
        guard !Task.isCancelled, let index = comparisons.firstIndex(where: { $0.checkout == checkout }),
            comparisons[index].branchRequest != request, begin(visit)
        else { return }
        defer { if self.visit == visit { busy = false } }
        comparisons[index] = ReviewComparison(checkout: checkout, branchRequest: request)
        browser.clearFilters()
        updateBrowser()
        await readComparisons(visit: visit, startingAt: index, onlyOne: true)
        if !Task.isCancelled, self.visit == visit,
            let first = browser.matches.first(where: { $0.root == checkout.path })
        {
            browser.jump(to: first.file.id)
        }
    }

    func refresh(visit: UUID) async {
        guard begin(visit) else { return }
        defer { if visit == self.visit { busy = false } }
        await readComparisons(visit: visit)
        if visit == self.visit, !Task.isCancelled { updateBrowser(onlyMarks: true) }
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
        comparisons.remove(at: index)
        additions[context]?.removeAll { $0.path == path }
        updateBrowser()
    }

    private func updateBrowser(onlyMarks: Bool = false) {
        var records: [ReviewCheckpoint] = []
        do {
            if context != nil { records = try checkpointStore.load() }
        } catch {
            self.error = error.localizedDescription
        }
        var viewed = Set<UUID>()
        var changed: [UUID: ReviewCheckpoint] = [:]
        for comparison in comparisons {
            guard let context, comparison.problem == nil, let snapshot = comparison.snapshot else { continue }
            let scope = ReviewCheckpoint.Scope(context, snapshot)
            var relevant: [ReviewFile.Key: ReviewCheckpoint] = [:]
            for record in records where record.scope == scope && relevant[record.key] == nil {
                relevant[record.key] = record
            }
            for file in snapshot.files where file.problem == nil {
                guard let record = relevant[file.key] else { continue }
                if record.matches(file) {
                    viewed.insert(file.id)
                } else {
                    changed[file.id] = record
                }
            }
        }
        if onlyMarks, checkpoints == changed, browser.viewed == viewed { return }
        checkpoints = changed
        browser.load(
            comparisons.map { ($0.id, $0.problem == nil ? $0.snapshot?.files ?? [] : []) },
            restoring: viewed, changed: Set(changed.keys), replacingMarks: true)
    }

    private func currentFile(_ id: UUID) -> (ReviewSnapshot, ReviewFile)? {
        for comparison in comparisons where comparison.problem == nil {
            if let snapshot = comparison.snapshot, let file = snapshot.files.first(where: { $0.id == id }) {
                return (snapshot, file)
            }
        }
        return nil
    }

    func canMarkViewed(_ id: UUID) -> Bool {
        guard !busy, marking == nil, let (snapshot, file) = currentFile(id) else { return false }
        return snapshot.complete && file.special == nil && browser.previews[id]?.hasStats != false
    }

    func setViewed(_ value: Bool, for id: UUID, visit: UUID) async {
        guard self.visit == visit, !busy, marking == nil, let context,
            let (snapshot, file) = currentFile(id)
        else { return }
        let scope = ReviewCheckpoint.Scope(context, snapshot)
        if !value {
            do {
                try checkpointStore.save(nil, scope: scope, key: file.key)
                updateBrowser()
            } catch {
                self.error = error.localizedDescription
            }
            return
        }
        guard !browser.viewed.contains(id), canMarkViewed(id) else { return }
        let request = UUID()
        markRequest = request
        marking = id
        defer {
            if markRequest == request {
                marking = nil
                markRequest = nil
            }
        }
        let read = Task.detached { [git] in try git.checkpoint(file, in: snapshot, scope: scope) }
        let result = await withTaskCancellationHandler {
            await read.result
        } onCancel: {
            read.cancel()
        }
        guard !Task.isCancelled, self.visit == visit, markRequest == request,
            currentFile(id)?.0.complete == true
        else { return }
        do {
            try checkpointStore.save(try result.get(), scope: scope, key: file.key)
            updateBrowser()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func markViewedAndAdvance(_ id: UUID, visit: UUID) async {
        guard self.visit == visit, browser.selection == id else { return }
        let navigation = browser.navigation
        if !browser.viewed.contains(id) { await setViewed(true, for: id, visit: visit) }
        guard self.visit == visit, browser.selection == id, browser.viewed.contains(id),
            browser.navigation == navigation
        else { return }
        browser.advanceUnviewed()
    }

    func clearCheckpoints() {
        markRequest = nil
        marking = nil
        do {
            try checkpointStore.clear()
            error = nil
            updateBrowser()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func changesSinceViewed(_ id: UUID, visit: UUID) async throws -> ReviewCheckpointDifference {
        guard self.visit == visit, let checkpoint = checkpoints[id], let (snapshot, file) = currentFile(id)
        else { throw CancellationError() }
        let read = Task.detached { [git] in try git.changes(since: checkpoint, to: file, in: snapshot) }
        let result = await withTaskCancellationHandler {
            await read.result
        } onCancel: {
            read.cancel()
        }
        guard !Task.isCancelled, self.visit == visit, checkpoints[id] == checkpoint,
            currentFile(id) != nil
        else { throw CancellationError() }
        return try result.get()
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
                    comparisons[index] = ReviewComparison(
                        checkout: comparison.checkout, snapshot: snapshot, checked: snapshot.date,
                        branchRequest: comparison.branchRequest)
                    updateBrowser()
                }
            case .failure(let error):
                invalidate(error.localizedDescription, at: index)
            }
        }
    }

    private func invalidate(_ reason: String, at index: Int) {
        guard comparisons[index].problem != reason else { return }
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

    var guideScope: ReviewGuideRequest.Scope? {
        guard let context, !busy else { return nil }
        return ReviewGuideRequest.Scope(task: context.task, comparisons: comparisons)
    }

    var canRequestGuide: Bool {
        guideScope != nil && comparisons.contains { $0.snapshot?.files.isEmpty == false }
    }

    func prepareGuide(
        task: ReviewPrompt.TaskContext? = nil, chat: ReviewChat? = nil,
        requirements: ReviewRequirements? = nil
    ) -> ReviewGuideDraft? {
        guard canRequestGuide, let scope = guideScope else { return nil }
        let request = ReviewGuideRequest(scope: scope, comparisons: comparisons, task: task, requirements: requirements)
        guard isCurrentGuideRequest(request) else { return nil }
        return ReviewGuideDraft(request: request, visit: visit, chat: chat, previous: guideRequest?.id)
    }

    func activateGuide(_ draft: ReviewGuideDraft) -> Bool {
        guard draft.isCurrent(in: self) else { return false }
        guideRequest = draft.request
        requirementEvidence = requirementEvidence.filter { _, value in
            value.0.scope == draft.request.scope && value.0.requirements == draft.request.requirements
        }
        requirementDecisions = [:]
        return true
    }

    func isCurrentGuideRequest(_ request: ReviewGuideRequest) -> Bool {
        request.scope == guideScope && hasCurrentRequirements(request)
    }

    func hasCurrentRequirements(_ request: ReviewGuideRequest) -> Bool {
        guard let requirements = request.requirements, case .issue(let task) = requirements.origin else { return true }
        return request.scope.task.source == task && guideIssue == .ready(requirements)
    }

    func isCurrentRequirementsMapping(_ request: ReviewGuideRequest) -> Bool {
        request.id == guideRequest?.id && isCurrentGuideRequest(request)
    }

    func requirementEvidenceKey(criterion: String, request: UUID) -> ReviewRequirementEvidence.Key? {
        guard let guide, guide.request.id == request, isCurrentRequirementsMapping(guide.request),
            guide.requirements.contains(where: { $0.id == criterion }), let input = guide.request.requirements
        else { return nil }
        return .init(scope: guide.request.scope, requirements: input, criterion: criterion)
    }

    func requirementRecord(criterion: String, request: UUID) -> ReviewRequirementEvidence.Record? {
        guard let (key, record) = requirementEvidence[criterion],
            key == requirementEvidenceKey(criterion: criterion, request: request)
        else { return nil }
        return record
    }

    @discardableResult
    func setRequirementRecord(_ record: ReviewRequirementEvidence.Record?, criterion: String, request: UUID) -> Bool {
        guard let key = requirementEvidenceKey(criterion: criterion, request: request) else { return false }
        if case .manual(let playtest) = record, let artifact = playtest.artifact {
            let retained = requirementEvidence.reduce(into: 0) { total, entry in
                if entry.key != criterion, case .manual(let saved) = entry.value.1 {
                    total += saved.artifact?.data.count ?? 0
                }
            }
            guard retained + artifact.data.count <= VerificationEvidenceFile.sizeLimit else { return false }
        }
        requirementEvidence[criterion] = record.map { (key, $0) }
        return true
    }

    func readRequirementInputs(request: UUID) async -> [ReviewCheckout: VerificationRun.Snapshot]? {
        guard let current = guide?.request, current.id == request, isCurrentRequirementsMapping(current) else {
            return nil
        }
        let visit = self.visit
        let comparisons = current.scope.comparisons.map {
            (checkout: $0.checkout, request: $0.request, digest: $0.digest)
        }
        let read = Task.detached(priority: .utility) { [git] in
            var inputs: [ReviewCheckout: VerificationRun.Snapshot] = [:]
            for entry in comparisons {
                guard !Task.isCancelled,
                    let local = try? git.read(entry.checkout),
                    let compared = entry.request == nil ? local : try? git.read(entry.checkout, branch: entry.request),
                    compared.digest == entry.digest, local.target.head == compared.target.head
                else { return nil as [ReviewCheckout: VerificationRun.Snapshot]? }
                inputs[entry.checkout] = VerificationRun.Snapshot(local)
            }
            return inputs
        }
        let inputs = await withTaskCancellationHandler {
            await read.value
        } onCancel: {
            read.cancel()
        }
        guard !Task.isCancelled, self.visit == visit, guide?.request.id == request,
            isCurrentRequirementsMapping(current)
        else { return nil }
        return inputs
    }

    func resolveRequirement(
        _ link: ReviewRequirementEvidence.Link, run: VerificationRun?,
        inputs: [ReviewCheckout: VerificationRun.Snapshot]?
    ) -> ReviewRequirementEvidence.Resolution {
        let checkout = link.plan.checkout
        guard let comparison = comparisons.first(where: { $0.checkout == checkout }) else {
            return .init(status: .stale, detail: "The linked checkout is outside this comparison.")
        }
        return ReviewRequirementEvidence.resolve(
            link, run: run, checkout: checkout, current: inputs?[checkout],
            revision: comparison.snapshot?.target.head, headOnly: comparison.branchRequest?.includeWorkingTree == false)
    }

    func revalidateRequirementInvestigation(
        _ link: ReviewRequirementEvidence.Link,
        expected: ReviewRequirementEvidence.Resolution, request: UUID
    ) async -> Bool {
        guard let inputs = await readRequirementInputs(request: request) else { return false }
        let fresh = resolveRequirement(link, run: expected.run, inputs: inputs)
        return fresh.status == expected.status && fresh.test?.id == expected.test?.id
    }

    func decideRequirement(_ decision: ReviewRequirements.Decision?, criterion: String, request: UUID) {
        guard let guide, guide.request.id == request, isCurrentRequirementsMapping(guide.request),
            guide.requirements.contains(where: { $0.id == criterion })
        else { return }
        requirementDecisions[criterion] = decision
    }

    func measureGuideComplexity(_ request: UUID) async throws -> [ReviewComplexity.Checkout] {
        let token = visit
        guard let guide, guide.request.id == request, guide.request.scope == guideScope else {
            throw WorkspaceError.changed
        }
        let snapshots = comparisons.compactMap(\.snapshot)
        let stats = Dictionary(
            uniqueKeysWithValues: snapshots.flatMap(\.files).compactMap { file in
                browser.stats(for: file).map { (file.id, $0) }
            })
        let read = Task.detached(priority: .utility) { [git] in
            var budget = ReviewComplexity.Budget()
            return try snapshots.map { try git.guideComplexity(in: $0, stats: stats, budget: &budget) }
        }
        let result = try await withTaskCancellationHandler {
            try await read.value
        } onCancel: {
            read.cancel()
        }
        try Task.checkCancellation()
        guard token == visit, self.guide?.request.id == request, guide.request.scope == guideScope else {
            throw WorkspaceError.changed
        }
        return result
    }

    func importGuide(_ text: String) async throws {
        guard let request = guideRequest, isCurrentGuideRequest(request) else {
            throw WorkspaceError("The task, criteria or comparison changed. Regenerate the guide.")
        }
        let result = try ReviewGuide.decode(text, request: request.id)
        let token = visit
        let candidate = ReviewGuide(request: request, result: result, verified: [])
        let flowSources = Set((result.flows ?? []).flatMap(\.nodes).compactMap(candidate.flowAnchor))
        let requirementSources = Set(
            candidate.requirements.flatMap { $0.implementation + $0.tests }
                .compactMap(candidate.requirementAnchor))
        let offered = Dictionary(uniqueKeysWithValues: request.changes.map { ($0.id, $0) })
        var checks: [String: [UUID: [ReviewGuide.Anchor]]] = [:]
        for entry in candidate.groups {
            let members = Dictionary(uniqueKeysWithValues: entry.changes.map { ($0.id, $0) })
            for (id, anchors) in Dictionary(grouping: entry.anchors, by: \.change) {
                guard let change = members[id], let (_, file) = guideFile(change) else { continue }
                let valid = anchors.filter { $0.start > 0 && $0.end >= $0.start }
                if !valid.isEmpty { checks[change.root, default: [:]][file.id] = valid }
            }
        }
        var trackedChecks: [Data: Set<ReviewGuide.TrackedAnchor>] = [:]
        let complexitySources = Set(
            (result.complexity ?? []).flatMap(\.anchors)
                .filter { request.offered.contains($0.change) })
        for source in flowSources.union(requirementSources).union(
            complexitySources.map(ReviewGuide.SourceAnchor.change))
        {
            switch source {
            case .tracked(let anchor):
                trackedChecks[Data(anchor.checkout.utf8), default: []].insert(anchor)
            case .change(let anchor):
                guard let change = offered[anchor.change], let (_, file) = guideFile(change),
                    anchor.start > 0, anchor.end >= anchor.start
                else { continue }
                checks[change.root, default: [:]][file.id, default: []].append(anchor)
            }
        }
        let snapshots = comparisons.compactMap(\.snapshot)
        let read = Task.detached(priority: .utility) { [git, checks, snapshots, trackedChecks] in
            var verified = Set<ReviewGuide.Anchor>()
            var tracked = Set<ReviewGuide.SourceAnchor>()
            for snapshot in snapshots {
                try Task.checkCancellation()
                let path = snapshot.target.checkout.path
                let anchors = checks[path] ?? [:]
                tracked.formUnion(
                    try git.guideTrackedAnchors(trackedChecks[Data(path.utf8)] ?? [], in: snapshot)
                        .map(ReviewGuide.SourceAnchor.tracked))
                verified.formUnion(try git.guideAnchors(anchors, in: snapshot))
            }
            return (verified, tracked)
        }
        let (verified, tracked) = try await withTaskCancellationHandler {
            try await read.value
        } onCancel: {
            read.cancel()
        }
        try Task.checkCancellation()
        guard token == visit, request.id == guideRequest?.id, isCurrentGuideRequest(request) else {
            throw WorkspaceError("The task, criteria or comparison changed. Regenerate the guide.")
        }
        let available = tracked.union(verified.map(ReviewGuide.SourceAnchor.change))
        guide = ReviewGuide(
            request: request, result: result, verified: verified,
            flowSources: available.intersection(flowSources),
            requirementSources: available.intersection(requirementSources),
            complexitySources: verified.intersection(complexitySources))
        requirementDecisions = [:]
    }

    private func guideFile(_ change: ReviewGuideRequest.Change) -> (ReviewSnapshot, ReviewFile)? {
        guard let comparison = comparisons.first(where: { $0.id == change.root }), comparison.problem == nil,
            let snapshot = comparison.snapshot, let file = snapshot.files.first(where: { $0.key == change.key })
        else { return nil }
        return (snapshot, file)
    }

    func openGuideChange(_ id: String) -> Bool {
        guard let guide, guide.request.scope == guideScope,
            let change = guide.request.changes.first(where: { $0.id == id }),
            let (_, file) = guideFile(change)
        else { return false }
        if !browser.matches.contains(where: { $0.file.id == file.id }) { browser.clearFilters() }
        browser.jump(to: file.id)
        return browser.selection == file.id
    }

    struct GuideLanding: Equatable {
        let navigation: UUID
        let file: UUID
        let side: ReviewSource.Side
        let line: Int
    }

    func openGuideAnchor(_ anchor: ReviewGuide.Anchor, criterion: String? = nil) -> GuideLanding? {
        if let criterion {
            guard let guide, isCurrentRequirementsMapping(guide.request),
                guide.hasRequirementSource(.change(anchor), criterion: criterion)
            else { return nil }
            return openGuideChangedSource(anchor)
        }
        guard let guide,
            guide.groups.contains(where: { $0.anchors.contains(anchor) && guide.isNavigable(anchor, in: $0) })
                || guide.flowSources.contains(.change(anchor)) || guide.complexitySources.contains(anchor)
        else { return nil }
        return openGuideChangedSource(anchor)
    }

    func openGuideChangedSource(_ anchor: ReviewGuide.Anchor) -> GuideLanding? {
        guard guide?.verified.contains(anchor) == true, openGuideChange(anchor.change), let file = browser.selection
        else { return nil }
        return GuideLanding(navigation: browser.navigation, file: file, side: anchor.side.source, line: anchor.start)
    }

    func isCurrentTrackedGuideSource(_ anchor: ReviewGuide.TrackedAnchor, request: UUID, criterion: String? = nil)
        -> Bool
    {
        guard let guide, guide.request.id == request, guide.request.scope == guideScope else { return false }
        if let criterion {
            return isCurrentRequirementsMapping(guide.request)
                && guide.hasRequirementSource(.tracked(anchor), criterion: criterion)
        }
        return guide.flowSources.contains(.tracked(anchor))
    }

    func trackedGuideSource(_ anchor: ReviewGuide.TrackedAnchor, request: UUID, criterion: String? = nil) async throws
        -> ReviewDiff
    {
        let token = visit
        guard isCurrentTrackedGuideSource(anchor, request: request, criterion: criterion),
            let snapshot = comparisons.first(where: { $0.id.utf8.elementsEqual(anchor.checkout.utf8) })?.snapshot
        else { throw WorkspaceError.changed }
        let read = Task.detached(priority: .utility) { [git] in try git.guideTrackedSource(anchor, in: snapshot) }
        let source = try await withTaskCancellationHandler {
            try await read.value
        } onCancel: {
            read.cancel()
        }
        try Task.checkCancellation()
        guard token == visit, isCurrentTrackedGuideSource(anchor, request: request, criterion: criterion) else {
            throw WorkspaceError.changed
        }
        return source
    }

    func copyTrackedGuideLines(
        _ rows: IndexSet, in diff: ReviewDiff, anchor: ReviewGuide.TrackedAnchor, request: UUID,
        criterion: String? = nil
    ) -> Bool {
        guard isCurrentTrackedGuideSource(anchor, request: request, criterion: criterion),
            let section = diff.sections.first,
            let text = section.excerpt(rows, includeCode: true)
        else { return false }
        let checkout = ReviewFile.display(anchor.checkout)
        return copy("Checkout: \(checkout)\n" + text, failure: "Could not copy the selected lines.")
    }

    struct SourceRequest: Equatable {
        let visit: UUID
        let file: UUID
    }

    var sourceRequest: SourceRequest? {
        guard let id = browser.selection, currentFile(id) != nil else { return nil }
        return SourceRequest(visit: visit, file: id)
    }

    func source(_ request: SourceRequest) async throws -> ReviewSource {
        guard request == sourceRequest, let (snapshot, file) = currentFile(request.file)
        else { throw WorkspaceError.changed }
        let read = Task.detached { [git] in try git.source(file, in: snapshot) }
        let result = try await withTaskCancellationHandler {
            try await read.value
        } onCancel: {
            read.cancel()
        }
        try Task.checkCancellation()
        guard request == sourceRequest else { throw WorkspaceError.changed }
        return result
    }

    func isCurrentSelectionDocument(_ diff: ReviewDiff, visit: UUID, source: SourceRequest?) -> Bool {
        guard self.visit == visit else { return false }
        if diff.sourceSide != nil {
            guard let source else { return false }
            return source == sourceRequest && diff.sections.first?.file.id == source.file
        }
        return browser.diff.id == diff.id
    }

    func selectionPrompt(
        _ intent: ReviewIntent, rows: IndexSet, in diff: ReviewDiff, visit: UUID,
        source: SourceRequest?, task: ReviewPrompt.TaskContext?
    ) -> String? {
        guard isCurrentSelectionDocument(diff, visit: visit, source: source) else { return nil }
        let snapshots = Dictionary(
            uniqueKeysWithValues: comparisons.compactMap { comparison in
                comparison.problem == nil ? comparison.snapshot.map { (comparison.id, $0) } : nil
            })
        let includesTaskCheckout = diff.sections.contains {
            $0.root == primaryCheckout?.path && rows.intersects(integersIn: $0.lines)
        }
        return ReviewPrompt.make(
            intent, rows: rows, diff: diff, snapshots: snapshots,
            task: includesTaskCheckout && task?.task == context?.task.source ? task : nil)
    }

    func prevention(
        _ rows: IndexSet, in diff: ReviewDiff, visit: UUID, source: SourceRequest?
    ) -> ReviewPrevention? {
        guard let context,
            let selection = selectionPrompt(
                .preventRecurrence, rows: rows,
                in: diff, visit: visit, source: source, task: nil)
        else { return nil }
        let roots = Set(
            diff.sections.filter { section in
                rows.intersection(IndexSet(integersIn: section.lines)).contains { section.line(at: $0)?.isCode == true }
            }.map(\.root))
        let inputs = comparisons.compactMap { comparison -> ReviewPrevention.Comparison? in
            guard roots.contains(comparison.id), comparison.problem == nil, let snapshot = comparison.snapshot
            else { return nil }
            return .init(checkout: comparison.checkout, branch: comparison.branchRequest, digest: snapshot.digest)
        }
        guard !inputs.isEmpty, inputs.count == roots.count else { return nil }
        return ReviewPrevention(context: context, comparisons: inputs, selection: selection)
    }

    func isCurrentPrevention(_ request: ReviewPrevention, visit: UUID) -> Bool {
        self.visit == visit && context == request.context
            && request.comparisons.allSatisfy { input in
                comparisons.contains {
                    $0.checkout == input.checkout && $0.problem == nil
                        && $0.branchRequest == input.branch && $0.snapshot?.digest == input.digest
                }
            }
    }

    func verifyPrevention(_ request: ReviewPrevention, visit: UUID) async -> Bool {
        guard isCurrentPrevention(request, visit: visit) else { return false }
        let read = Task.detached(priority: .utility) { [git] in
            try request.comparisons.allSatisfy { input in
                try Task.checkCancellation()
                return try git.read(input.checkout, branch: input.branch).digest == input.digest
            }
        }
        let matches = await withTaskCancellationHandler {
            (try? await read.value) == true
        } onCancel: {
            read.cancel()
        }
        return matches && !Task.isCancelled && isCurrentPrevention(request, visit: visit)
    }

    func selectionText(
        _ rows: IndexSet, in diff: ReviewDiff, visit: UUID, includeCode: Bool, source: SourceRequest? = nil
    ) -> String? {
        guard !rows.isEmpty, isCurrentSelectionDocument(diff, visit: visit, source: source) else { return nil }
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
                text =
                    includeCode
                    ? "Repository: \(repository) (\(branch))\n" + text : "\(repository) (\(branch)) / " + text
            }
            parts.append(text)
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: includeCode ? "\n\n" : ", ")
    }

    func copyPrompt(_ text: String) -> Bool {
        guard ReviewPrompt.accepts(text) else { return false }
        return copy(text, failure: "Could not copy the prompt.")
    }

    func copyLines(_ rows: IndexSet, in diff: ReviewDiff, visit: UUID, source: SourceRequest? = nil) -> Bool {
        guard let text = selectionText(rows, in: diff, visit: visit, includeCode: true, source: source)
        else { return false }
        return copy(text, failure: "Could not copy the selected lines.")
    }

    private func copy(_ text: String, failure: String) -> Bool {
        let board = pasteboard ?? .general
        board.clearContents()
        guard board.setString(text, forType: .string) else {
            error = failure
            return false
        }
        return true
    }
}
