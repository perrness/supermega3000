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

    struct ResolutionReview {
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
        guard finding.status == .unknown, finding.latest.fingerprint != nil, let comparison,
            comparison.scope.matches(scope),
            comparison.findings.contains(where: {
                $0.id == finding.id && $0.latest == finding.latest && $0.status == .unknown
            }), let (request, result) = activeComparisonReport(),
            let coverage = ProjectHealthHistory.Scope.resolutionCoverage(for: finding, in: result)
        else { return nil }
        return ResolutionReview(requestID: request.id, coverage: coverage)
    }

    func confirmResolution(
        _ finding: ProjectHealthHistory.Finding, in scope: ProjectHealthHistory.Scope,
        review: ResolutionReview, current: @escaping () -> Bool
    ) async -> Bool {
        guard let (request, result) = activeComparisonReport(), request.id == review.requestID else { return false }
        let coverage = review.coverage
        let reviewIsCurrent = {
            guard current(), self.comparisonRequestID == request.id,
                let shown = self.resolutionReview(for: finding, in: scope)?.coverage
            else { return false }
            return shown.summary == coverage.summary && shown.evidence == coverage.evidence
        }
        let freshness = await perform(current: reviewIsCurrent) { git in
            Self.revalidate(request, result, git: git)
        } apply: { _ in
        }
        guard freshness == .verified, reviewIsCurrent() else { return false }
        let now = clock()
        guard
            updateHistory(
                current: reviewIsCurrent,
                { record in
                    var retained = record.scope(request, version: result.report.version, now: now)
                    guard retained.matches(scope),
                        let index = retained.findings.firstIndex(where: {
                            $0.id == finding.id && $0.latest == finding.latest && $0.resolution == finding.resolution
                        })
                    else {
                        throw WorkspaceError(
                            "The earlier finding changed. Prepare a new recheck before confirming resolution.")
                    }
                    retained.findings[index].status = .resolved
                    retained.findings[index].resolution = .init(
                        date: now, revision: result.report.revision, citations: coverage.evidence)
                    record.retain(retained)
                }), let comparison,
            let saved = history.scope(request, version: result.report.version, now: now)
                .findings.first(where: { $0.id == finding.id })
        else { return false }
        let rows = comparison.findings.map { $0.id == finding.id ? saved : $0 }
        let reviewed = (scope: comparison.scope, findings: rows)
        self.comparison = reviewed
        if let first = importedComparisons[request.id] {
            importedComparisons[request.id] = ImportedComparison(fingerprint: first.fingerprint, comparison: reviewed)
        }
        return true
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
    }

    func select(_ checkout: ReviewCheckout?) {
        guard self.checkout != checkout else { return }
        let sameCheckout = self.checkout.map(LibraryCheckout.init) == checkout.map(LibraryCheckout.init)
        self.checkout = checkout
        deactivate()
        if sameCheckout {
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
        guard checkout.map(LibraryCheckout.init) == LibraryCheckout(draft.checkout.checkout) else { return false }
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
            let imported =
                await perform(current: current) { git in
                    let report = try followUp.request.validate(bytes, git: git)
                    guard report.report.findings.allSatisfy({ $0.id == followUp.finding }) else {
                        throw WorkspaceError("The focused report contains an unrelated finding.")
                    }
                    return report
                } apply: {
                    followUpResult = $0
                    compare($0, request: followUp.request, focusedOn: followUp.finding)
                } != nil
            if !imported, current(), !busy, self.followUp?.request.id == followUp.request.id {
                unknownComparison(followUp.request, focusedOn: followUp.finding)
            }
            return imported
        }
        guard let request else { return false }
        let imported =
            await perform(current: current) { git in
                let report = try request.validate(bytes, git: git)
                return (report, try ProjectHealthDecisions(workspace: git.store).load(request, report))
            } apply: { report, reasons in
                result = report
                dismissed = reasons
                improvements.reset()
                source = nil
                compare(report, request: request, focusedOn: nil)
            } != nil
        if !imported, current(), !busy, self.request?.id == request.id { unknownComparison(request, focusedOn: nil) }
        return imported
    }

    @discardableResult
    func refresh(background: Bool = false, current: () -> Bool) async -> ProjectAuditRequest.Freshness? {
        guard let request, let result else { return nil }
        let focusedRequest = followUp?.request
        let focusedResult = followUpResult
        return await perform(background: background, current: current) { git in
            let focusedFreshness = focusedRequest.flatMap { request in
                focusedResult.map { Self.revalidate(request, $0, git: git) }
            }
            return (Self.revalidate(request, result, git: git), focusedFreshness)
        } apply: { freshness, focusedFreshness in
            if let focusedFreshness { followUpResult?.freshness = focusedFreshness }
            if freshness != .verified { source = nil }
            self.result?.freshness = freshness
            do {
                if freshness == .verified {
                    dismissed =
                        try self.result.map { try ProjectHealthDecisions(workspace: git.store).load(request, $0) }
                        ?? [:]
                }
            } catch {
                dismissed = [:]
                message = error.localizedDescription
            }
        }?.0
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
        guard checkout.map(LibraryCheckout.init) == LibraryCheckout(request.checkout.checkout) else { return false }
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

    func isCurrentImprovement(_ item: ProjectImprovement, endpoint: ProjectImprovement.Endpoint) -> Bool {
        guard checkout == item.request.checkout.checkout, request?.id == item.request.id, let result,
            result.report.findings.contains(where: { $0 == item.finding }),
            dismissed[item.id] == nil,
            let selected = improvements.items.first(where: { $0.id == item.id }),
            endpoint.readOnly || (selected.approved && selected.sameProposal(as: item))
        else { return false }
        return true
    }

    func checkImprovement(_ item: ProjectImprovement, endpoint: ProjectImprovement.Endpoint, current: () -> Bool) async
        -> Bool
    {
        guard current() else { return false }
        guard checkout == item.request.checkout.checkout else {
            message = "Prepare an audit in the selected task and checkout before continuing."
            return false
        }
        guard isCurrentImprovement(item, endpoint: endpoint), let result else { return false }
        let fresh = await perform(current: current) { git in
            let freshness = Self.revalidate(item.request, result, git: git)
            if freshness == .verified, endpoint == .implement { try item.verifyWritePaths(git: git.git) }
            return freshness
        } apply: {
            self.result?.freshness = $0
        }
        return fresh == .verified && current() && isCurrentImprovement(item, endpoint: endpoint)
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
        background: Bool = false, current: () -> Bool, read: @escaping @Sendable (ReviewGit) throws -> Value,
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
            if sequence == token, current(), !Task.isCancelled { message = error.localizedDescription }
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

    @Observable final class Entry {
        let controller: ProjectHealthController
        var isOpen = false

        init(controller: ProjectHealthController) {
            self.controller = controller
        }
    }

    private let git: ReviewGit
    private var entries: [Scope: Entry] = [:]
    private(set) var active: Entry?
    private(set) var activation = UUID()

    init(git: ReviewGit = ReviewGit()) { self.git = git }

    func invalidate() {
        active?.controller.deactivate()
        activation = UUID()
    }

    func select(_ scope: Scope?, checkout: ReviewCheckout?) {
        invalidate()
        guard let scope else {
            active = nil
            return
        }
        let entry =
            entries[scope]
            ?? Entry(
                controller: ProjectHealthController(
                    git: git,
                    didClearHistory: { [weak self] source in
                        self?.applyClearedHistory(from: source)
                    }))
        entries[scope] = entry
        if entry.controller.checkout == checkout {
            entry.controller.refreshHistory(offerReminder: false)
        } else {
            entry.controller.select(checkout)
        }
        active = entry
    }

    func transferLaunch(to id: UUID, checkout: ReviewCheckout) {
        guard let launch = entries[.launch], launch.controller.checkout == checkout,
            entries[.session(id)] == nil
        else { return }
        entries[.session(id)] = launch
        entries[.launch] = nil
    }

    func retainSessions(_ ids: Set<UUID>) {
        entries = entries.filter { scope, _ in
            guard case .session(let id) = scope else { return true }
            return ids.contains(id)
        }
        if let active, !entries.values.contains(where: { $0 === active }) {
            invalidate()
            self.active = nil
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
