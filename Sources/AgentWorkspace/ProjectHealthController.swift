import Foundation
import Observation

@MainActor @Observable
final class ProjectHealthController {
    let git: ReviewGit
    private let clock: () -> Date
    private let didClearHistory: (ProjectHealthController) -> Void
    private var historyStore: ProjectHealthHistory { ProjectHealthHistory(workspace: git.store) }
    private(set) var history = ProjectHealthHistory.Record()
    typealias Comparison = (scope: ProjectHealthHistory.Scope, findings: [ProjectHealthHistory.Finding])

    struct ResolutionReview: Identifiable {
        let finding: ProjectHealthHistory.Finding
        var id: String { finding.id }
        let requestID: String
        let coverage: ProjectAudit.Coverage
    }

    private struct ImportedComparison {
        let fingerprint: String
        let comparison: Comparison
    }

    private(set) var comparison: Comparison?
    private var comparisonRequestID: String?
    private var importedComparisons: [String: ImportedComparison] = [:]
    private(set) var reminderDue = false
    private var sequence = UUID()
    private(set) var checkout: ReviewCheckout?
    private(set) var request: ProjectAuditRequest?
    private(set) var result: ProjectAuditResult?
    private(set) var dismissed: [String: String] = [:]
    let improvements = ProjectImprovementChecklist()
    private(set) var followUp: (request: ProjectAuditRequest, finding: String)?
    private(set) var followUpResult: ProjectAuditResult?
    private(set) var busy = false
    var message: String?
    var source: ProjectAuditSource?

    init(
        git: ReviewGit = ReviewGit(), clock: @escaping () -> Date = Date.init,
        didClearHistory: @escaping (ProjectHealthController) -> Void = { _ in }
    ) {
        self.git = git
        self.clock = clock
        self.didClearHistory = didClearHistory
    }

    var previousScope: ProjectHealthHistory.Scope? { checkout.flatMap { history.previous(in: $0) } }

    func refreshHistory(offerReminder: Bool = true) {
        guard let checkout else { return }
        do {
            let saved = try historyStore.load(checkout)
            let now = clock()
            if offerReminder, saved.cadence != nil, let next = saved.nextReminder, next <= now {
                (history, _) = try historyStore.update(checkout) { $0.remind(at: now) }
            } else {
                history = saved
            }
            reminderDue = history.reminderPending
        } catch {
            message = error.localizedDescription
        }
    }

    func monitorReminders(current: () -> Bool) async {
        while current(), !Task.isCancelled {
            refreshHistory()
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
        }
    }

    func setCadence(_ cadence: ProjectHealthHistory.Cadence?, current: () -> Bool) {
        let now = clock()
        if updateHistory(
            current: current,
            { record in
                record.cadence = cadence
                record.reminderPending = false
                record.nextReminder = cadence?.next(after: now)
            })
        {
            reminderDue = false
        }
    }

    func snooze(current: () -> Bool) {
        let tomorrow = clock().addingTimeInterval(86_400)
        if updateHistory(
            current: current,
            { record in
                if record.cadence != nil {
                    record.nextReminder = tomorrow
                    record.reminderPending = false
                }
            })
        {
            reminderDue = false
        }
    }

    func clearHistory(current: () -> Bool) {
        if updateHistory(
            current: current,
            { record in
                record.scopes = []
                record.importedRequests = []
                record.lastCheck = nil
            })
        {
            applyClearedHistory(history)
            didClearHistory(self)
        }
    }

    fileprivate func applyClearedHistory(_ record: ProjectHealthHistory.Record) {
        history = record
        reminderDue = record.reminderPending
        comparison = nil
        comparisonRequestID = nil
        importedComparisons = [:]
    }

    @discardableResult
    private func updateHistory(current: () -> Bool, _ change: (inout ProjectHealthHistory.Record) throws -> Void)
        -> Bool
    {
        guard current(), let checkout else { return false }
        do {
            (history, _) = try historyStore.update(checkout, change)
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    private func compare(_ result: ProjectAuditResult, request: ProjectAuditRequest, focusedOn target: String?) {
        let now = clock()
        comparisonRequestID = nil
        do {
            let version = result.report.version
            guard result.freshness == .verified else {
                let scope = history.scope(request, version: version, now: now)
                comparison = (scope, try scope.comparison(result, focusedOn: target, now: now))
                return
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let fingerprint = WorkflowText.hash(try encoder.encode(result.report))
            let (updated, rows) = try historyStore.update(request.checkout.checkout) {
                record -> [ProjectHealthHistory.Finding]? in
                guard record.accept(request) else { return nil }
                var scope = record.scope(request, version: version, now: now)
                let rows = try scope.comparison(result, focusedOn: target, now: now)
                scope.retain(rows, focusedOn: target, now: now)
                record.retain(scope)
                record.lastCheck = now
                record.reminderPending = false
                if let cadence = record.cadence { record.nextReminder = cadence.next(after: now) }
                return rows
            }
            history = updated
            let scope = history.scope(request, version: version, now: now)
            if let rows {
                let accepted = (scope: scope, findings: rows)
                comparison = accepted
                comparisonRequestID = request.id
                importedComparisons[request.id] = ImportedComparison(fingerprint: fingerprint, comparison: accepted)
            } else if let first = importedComparisons[request.id], fingerprint == first.fingerprint,
                first.comparison.scope.matches(scope)
            {
                let rows = first.comparison.findings.map { finding in
                    var finding = finding
                    if let saved = scope.findings.first(where: { $0.id == finding.id && $0.latest == finding.latest }) {
                        finding.checks = saved.checks
                    }
                    return finding
                }
                comparison = (first.comparison.scope, rows)
                comparisonRequestID = request.id
            } else {
                var unverified = result
                unverified.freshness = .unverified
                comparison = (scope, try scope.comparison(unverified, focusedOn: target, now: now))
                message =
                    "This request already has a saved comparison. Prepare a new recheck to compare the replacement report."
            }
            reminderDue = history.reminderPending
        } catch {
            unknownComparison(request, focusedOn: target)
            message = error.localizedDescription
        }
    }

    private func unknownComparison(_ request: ProjectAuditRequest, focusedOn target: String?) {
        let scope = history.scope(request, version: 1, now: clock())
        let findings = scope.findings.filter { target == nil || $0.id == target }.map { row in
            var row = row
            row.status = .unknown
            return row
        }
        comparison = (scope, findings)
        comparisonRequestID = nil
    }

    private func activeComparisonReport() -> (ProjectAuditRequest, ProjectAuditResult)? {
        guard let id = comparisonRequestID else { return nil }
        if let followUp, followUp.request.id == id, let followUpResult { return (followUp.request, followUpResult) }
        if let request, request.id == id, let result { return (request, result) }
        return nil
    }

    func resolutionReview(
        for finding: ProjectHealthHistory.Finding,
        in scope: ProjectHealthHistory.Scope
    ) -> ResolutionReview? {
        guard finding.status == .unknown, finding.resolution == nil, finding.latest.fingerprint != nil,
            let comparison, comparison.scope.matches(scope), comparison.scope.updated == scope.updated,
            history.scopes.contains(where: { saved in
                saved.matches(scope) && saved.updated == scope.updated
                    && saved.findings.contains {
                        $0.id == finding.id && $0.latest == finding.latest && $0.resolution == nil
                    }
            }),
            comparison.findings.contains(where: {
                $0.id == finding.id && $0.latest == finding.latest && $0.status == .unknown && $0.resolution == nil
            }), let (request, result) = activeComparisonReport(),
            let coverage = ProjectHealthHistory.Scope.resolutionCoverage(for: finding, in: result)
        else { return nil }
        return ResolutionReview(finding: finding, requestID: request.id, coverage: coverage)
    }

    func resolutionReviews(in comparison: Comparison) -> [ResolutionReview] {
        comparison.findings.compactMap { resolutionReview(for: $0, in: comparison.scope) }
    }

    func confirmResolutions(
        _ reviews: [ResolutionReview], in scope: ProjectHealthHistory.Scope, current: @escaping () -> Bool
    ) async -> Bool {
        let ids = Set(reviews.map(\.id))
        guard !ids.isEmpty, ids.count == reviews.count, let (request, result) = activeComparisonReport(),
            checkout == request.checkout.checkout
        else { return false }
        let reviewIsCurrent = {
            current() && self.checkout == request.checkout.checkout && self.comparisonRequestID == request.id
                && reviews.allSatisfy { review in
                    guard review.requestID == request.id,
                        let shown = self.resolutionReview(for: review.finding, in: scope)?.coverage
                    else { return false }
                    return shown.area == review.coverage.area && shown.status == review.coverage.status
                        && shown.summary == review.coverage.summary && shown.evidence == review.coverage.evidence
                }
        }
        let freshness = await perform(current: reviewIsCurrent) { git in
            Self.revalidate(request, result, git: git)
        } apply: {
            if request.id == followUp?.request.id {
                followUpResult?.freshness = $0
            } else {
                self.result?.freshness = $0
            }
        }
        guard freshness == .verified, reviewIsCurrent() else { return false }
        let now = clock()
        guard
            updateHistory(
                current: reviewIsCurrent,
                { record in
                    var retained = record.scope(request, version: result.report.version, now: now)
                    guard retained.matches(scope), retained.updated == scope.updated else { throw resolutionConflict() }
                    for review in reviews {
                        let finding = review.finding
                        guard
                            let index = retained.findings.firstIndex(where: {
                                $0.id == finding.id && $0.latest == finding.latest && $0.resolution == nil
                            })
                        else { throw resolutionConflict() }
                        retained.findings[index].status = .resolved
                        retained.findings[index].resolution = .init(
                            date: now, revision: result.report.revision, citations: review.coverage.evidence)
                    }
                    record.retain(retained)
                }), let comparison
        else { return false }
        let saved = history.scope(request, version: result.report.version, now: now)
        let resolutions = Dictionary(
            uniqueKeysWithValues: saved.findings.filter { ids.contains($0.id) }.map {
                ($0.id, $0)
            })
        let reviewed = (scope: saved, findings: comparison.findings.map { resolutions[$0.id] ?? $0 })
        self.comparison = reviewed
        if let first = importedComparisons[request.id] {
            importedComparisons[request.id] = ImportedComparison(fingerprint: first.fingerprint, comparison: reviewed)
        }
        return true
    }

    private func resolutionConflict() -> WorkspaceError {
        WorkspaceError("The earlier finding changed. Prepare a new recheck before confirming resolution.")
    }

    func prepareRecheck(_ scope: ProjectHealthHistory.Scope, current: () -> Bool) async -> ProjectAuditRequest? {
        guard let request = await prepare(scope.name, current: current) else { return nil }
        guard scope.matches(.init(request, now: clock())) else {
            message = "The earlier audit folder or checkout changed. Prepare a new audit for the current scope."
            return nil
        }
        return request
    }

    func linkCheck(
        _ candidate: ReviewRequirementEvidence.Case, journey: ProjectHealthJourney,
        run: VerificationRun, finding: ProjectHealthHistory.Finding, request: ProjectAuditRequest, current: () -> Bool
    ) async {
        guard checkout == request.checkout.checkout else { return }
        let reference = await perform(current: current) { git in
            guard
                try ProjectAuditCheckout.checkedScope(request.scope, in: request.checkout.checkout.path)
                    == request.checkout.scope
            else { throw WorkspaceError.changed }
            let snapshot = VerificationRun.Snapshot(try git.read(request.checkout.checkout))
            return ProjectHealthCheckEvidence.reference(
                journey: journey, candidate: candidate, run: run,
                checkout: request.checkout.checkout, snapshot: snapshot)
        } apply: { _ in
        }
        guard let reference = reference ?? nil else {
            if current() {
                message = message ?? "This exact test result could not be verified against the selected checkout."
            }
            return
        }
        let saved = updateHistory(current: current) { record in
            var scope = record.scope(request, version: 1, now: clock())
            guard let index = scope.findings.firstIndex(where: { $0.id == finding.id && $0.latest == finding.latest })
            else {
                throw WorkspaceError("The selected finding history changed. Reopen the comparison.")
            }
            var checks = scope.findings[index].checks
            checks.removeAll { $0.id == reference.id }
            checks.append(reference)
            scope.findings[index].checks = Array(checks.suffix(6))
            record.retain(scope)
        }
        guard saved, let displayed = comparison else { return }
        let scope = history.scope(request, version: 1, now: clock())
        guard displayed.scope.matches(scope),
            let index = displayed.findings.firstIndex(where: { $0.id == finding.id && $0.latest == finding.latest }),
            let retained = scope.findings.first(where: { $0.id == finding.id && $0.latest == finding.latest })
        else { return }
        comparison?.findings[index].checks = retained.checks
    }

    func deactivate() {
        sequence = UUID()
        busy = false
        source = nil
    }

    func select(_ checkout: ReviewCheckout?) {
        let sameCheckout = self.checkout.map(LibraryCheckout.init) == checkout.map(LibraryCheckout.init)
        self.checkout = checkout
        deactivate()
        if let checkout, sameCheckout {
            request = request?.rebound(to: checkout)
            if let followUp, let rebound = followUp.request.rebound(to: checkout) {
                self.followUp = (rebound, followUp.finding)
            }
            refreshHistory(offerReminder: false)
            return
        }
        request = nil
        result = nil
        dismissed = [:]
        improvements.reset()
        followUp = nil
        followUpResult = nil
        source = nil
        comparison = nil
        comparisonRequestID = nil
        importedComparisons = [:]
        history = .init()
        reminderDue = false
        message = nil
        refreshHistory(offerReminder: false)
    }

    func prepare(_ scope: String, current: () -> Bool) async -> ProjectAuditRequest? {
        guard let checkout else { return nil }
        let scope = scope.isEmpty ? "." : scope
        return await perform(current: current) { git in
            ProjectAuditRequest(
                scope: scope, checkout: try .read(checkout, scope: scope, git: git, includeWorkingPaths: true))
        } apply: { _ in
        }
    }

    @discardableResult
    func activate(_ draft: ProjectAuditRequest, focusedOn finding: String? = nil) -> Bool {
        guard checkout == draft.checkout.checkout else { return false }
        sequence = UUID()
        busy = false
        comparison = nil
        comparisonRequestID = nil
        let fullRequest = finding == nil ? draft.id : request?.id
        importedComparisons = importedComparisons.filter { id, _ in id == draft.id || id == fullRequest }
        if let finding {
            followUp = (draft, finding)
            followUpResult = nil
            return true
        }
        request = draft
        result = nil
        dismissed = [:]
        improvements.reset()
        followUp = nil
        followUpResult = nil
        source = nil
        return true
    }

    func importReport(_ bytes: Data, focused: Bool = false, current: () -> Bool) async -> Bool {
        if focused {
            guard let followUp else { return false }
            return await perform(
                current: current,
                onFailure: {
                    unknownComparison(followUp.request, focusedOn: followUp.finding)
                }
            ) { git in
                let report = try followUp.request.validate(bytes, git: git)
                guard report.report.findings.allSatisfy({ $0.id == followUp.finding }) else {
                    throw WorkspaceError("The focused report contains an unrelated finding.")
                }
                return report
            } apply: {
                followUpResult = $0
                compare($0, request: followUp.request, focusedOn: followUp.finding)
            } != nil
        }
        guard let request else { return false }
        return await perform(current: current, onFailure: { unknownComparison(request, focusedOn: nil) }) { git in
            let report = try request.validate(bytes, git: git)
            return (report, try ProjectHealthDecisions(workspace: git.store).load(request, report))
        } apply: { report, reasons in
            result = report
            dismissed = reasons
            improvements.retain(report.report.findings)
            for id in reasons.keys { improvements.exclude(id) }
            source = nil
            compare(report, request: request, focusedOn: nil)
        } != nil
    }

    @discardableResult
    func refresh(background: Bool = false, current: () -> Bool) async -> ProjectAuditRequest.Freshness? {
        let full = request.flatMap { request in result.map { (request, $0) } }
        let focused = followUp.flatMap { followUp in followUpResult.map { (followUp.request, $0) } }
        guard full != nil || focused != nil else { return nil }
        let freshness = await perform(background: background, current: current) { git in
            (full.map { Self.revalidate($0, $1, git: git) }, focused.map { Self.revalidate($0, $1, git: git) })
        } apply: { freshness, focusedFreshness in
            if let focusedFreshness { followUpResult?.freshness = focusedFreshness }
            if let freshness {
                self.result?.freshness = freshness
                if freshness != .verified { source = nil }
            }
            if freshness == .verified, let request = full?.0, let refreshed = self.result {
                do {
                    dismissed = try ProjectHealthDecisions(workspace: git.store).load(request, refreshed)
                    for id in dismissed.keys { improvements.exclude(id) }
                } catch {
                    dismissed = [:]
                    message = error.localizedDescription
                }
            }
        }
        return freshness?.0 ?? freshness?.1
    }

    func monitor(interval: Duration = .seconds(12), current: () -> Bool) async {
        while current(), !Task.isCancelled {
            await refresh(background: true, current: current)
            do {
                try await Task.sleep(for: interval)
            } catch {
                return
            }
        }
    }

    func checkPrompt(_ request: ProjectAuditRequest, finding: Bool, verified: Bool = false, current: () -> Bool) async
        -> Bool
    {
        guard checkout == request.checkout.checkout else { return false }
        if finding {
            guard self.request?.id == request.id else { return false }
            return await refresh(current: current) == .verified && current() && self.request?.id == request.id
        }
        return await perform(current: current) { git in
            let observed = try ProjectAuditCheckout.read(request.checkout.checkout, scope: request.scope, git: git)
            let freshness = request.freshness(in: observed)
            guard freshness != .stale, !verified || freshness == .verified else { throw WorkspaceError.changed }
            return true
        } apply: { _ in
        } == true
    }

    func isCurrentFinding(_ finding: ProjectAudit.Finding, request: ProjectAuditRequest) -> Bool {
        checkout == request.checkout.checkout && self.request?.id == request.id
            && result?.freshness == .verified && result?.report.findings.contains(finding) == true
            && dismissed[finding.id] == nil
    }

    func improvement(for finding: ProjectAudit.Finding) -> ProjectImprovement? {
        guard let request, isCurrentFinding(finding, request: request) else { return nil }
        return improvements.item(finding, request: request)
    }

    func isCurrentImprovement(_ item: ProjectImprovement) -> Bool {
        guard isCurrentFinding(item.finding, request: item.request) else { return false }
        return improvements.item(item.finding, request: item.request).notesRevision == item.notesRevision
    }

    func checkImprovement(_ item: ProjectImprovement, current: () -> Bool) async -> Bool {
        guard current(), isCurrentImprovement(item), let result else { return false }
        let fresh = await perform(current: { current() && self.isCurrentImprovement(item) }) { git in
            Self.revalidate(item.request, result, git: git)
        } apply: {
            self.result?.freshness = $0
        }
        return fresh == .verified && current() && isCurrentImprovement(item)
    }

    func open(_ citation: ProjectAudit.Evidence, current: () -> Bool) async {
        guard let request, let result else { return }
        _ = await perform(current: current) { git in
            let freshness = Self.revalidate(request, result, git: git)
            guard freshness == .verified else { return (freshness, nil as ProjectAuditSource?) }
            do {
                return (freshness, try result.source(citation, in: request.checkout.checkout))
            } catch {
                return (.stale, nil)
            }
        } apply: { freshness, source in
            self.result?.freshness = freshness
            self.source = source
        }
    }

    func decide(_ reason: String?, finding: ProjectAudit.Finding, current: () -> Bool) async {
        guard let request, let result else { return }
        // Write only after the asynchronous verification is still current on the main actor.
        guard
            let freshness = await perform(
                current: current,
                read: { git in
                    Self.revalidate(request, result, git: git)
                }, apply: { self.result?.freshness = $0 }), freshness == .verified, current(), let latest = self.result
        else { return }
        do {
            let decisions = ProjectHealthDecisions(workspace: git.store)
            try decisions.save(reason, finding: finding, request: request, result: latest)
            if reason != nil { improvements.exclude(finding.id) }
            dismissed = try decisions.load(request, latest)
        } catch {
            message = error.localizedDescription
        }
    }

    private func perform<Value: Sendable>(
        background: Bool = false, current: () -> Bool, onFailure: () -> Void = {},
        read: @escaping @Sendable (ReviewGit) throws -> Value,
        apply: (Value) -> Void
    ) async -> Value? {
        guard current(), !busy else { return nil }
        let token = UUID()
        sequence = token
        if !background {
            busy = true
            message = nil
        }
        defer { if sequence == token, !background { busy = false } }
        let git = git
        let task = Task.detached(priority: .utility) { try read(git) }
        do {
            let value = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            guard sequence == token, current(), !Task.isCancelled else { return nil }
            apply(value)
            return value
        } catch {
            if sequence == token, current(), !Task.isCancelled {
                onFailure()
                message = error.localizedDescription
            }
            return nil
        }
    }

    private nonisolated static func revalidate(
        _ request: ProjectAuditRequest, _ result: ProjectAuditResult,
        git: ReviewGit
    ) -> ProjectAuditRequest.Freshness {
        let root = request.checkout.checkout.path
        guard let scope = try? ProjectAuditCheckout.checkedScope(request.scope, in: root),
            scope == request.checkout.scope
        else { return .stale }
        do {
            let observed = try ProjectAuditCheckout.read(request.checkout.checkout, scope: request.scope, git: git)
            let freshness = request.freshness(in: observed)
            guard freshness == .verified else { return freshness }
            guard
                (try? ProjectAuditResult.verify(result.report.evidence, in: request.checkout.checkout))
                    == result.evidence
            else { return .stale }
            return result.report.revision == nil || !result.evidenceCovered ? .unverified : .verified
        } catch let error as WorkspaceError where error == .changed {
            return .stale
        } catch {
            return .unverified
        }
    }
}

@MainActor @Observable
final class ProjectHealthSessions {
    enum Scope: Hashable {
        case launch
        case session(UUID)
    }

    @MainActor @Observable final class Entry {
        let controller: ProjectHealthController
        let presentation = ProjectHealthPresentation()
        var isOpen = false

        init(controller: ProjectHealthController) {
            self.controller = controller
        }
    }

    private let git: ReviewGit
    private var entries: [LibraryCheckout: Entry] = [:]
    private var selectedScope: Scope?
    private(set) var active: Entry?
    private(set) var activation = UUID()

    init(git: ReviewGit = ReviewGit()) { self.git = git }

    func invalidate() {
        active?.controller.deactivate()
        activation = UUID()
    }

    func select(_ scope: Scope?, checkout: ReviewCheckout?) {
        invalidate()
        selectedScope = scope
        guard scope != nil, let checkout else {
            active = nil
            return
        }
        let key = LibraryCheckout(checkout)
        let entry =
            entries[key]
            ?? Entry(
                controller: ProjectHealthController(
                    git: git,
                    didClearHistory: { [weak self] source in self?.applyClearedHistory(from: source) }))
        entries[key] = entry
        entry.controller.select(checkout)
        active = entry
    }

    func retainSessions(_ ids: Set<UUID>) {
        if case .session(let id) = selectedScope, !ids.contains(id) {
            invalidate()
            active = nil
            selectedScope = nil
        }
    }

    private func applyClearedHistory(from source: ProjectHealthController) {
        guard let repository = source.checkout?.repository else { return }
        for entry in entries.values
        where entry.controller !== source && entry.controller.checkout?.repository == repository {
            entry.controller.applyClearedHistory(source.history)
        }
    }
}
