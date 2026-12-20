import Foundation
import Observation

@MainActor @Observable
final class ProjectHealthController {
    let git: ReviewGit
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

    init(git: ReviewGit = ReviewGit()) { self.git = git }

    func select(_ checkout: ReviewCheckout?) {
        guard self.checkout != checkout else { return }
        let sameCheckout = self.checkout.map(LibraryCheckout.init) == checkout.map(LibraryCheckout.init)
        self.checkout = checkout
        sequence = UUID()
        busy = false
        if sameCheckout { return }
        request = nil
        result = nil
        dismissed = [:]
        improvements.reset()
        followUp = nil
        followUpResult = nil
        source = nil
        message = nil
    }

    func prepare(_ scope: String, current: () -> Bool) async -> ProjectAuditRequest? {
        guard let checkout else { return nil }
        let scope = scope.isEmpty ? "." : scope
        return await perform(current: current) { git in
            ProjectAuditRequest(scope: scope, checkout: try .read(checkout, scope: scope, git: git, includeWorkingPaths: true))
        } apply: { _ in }
    }

    @discardableResult
    func activate(_ draft: ProjectAuditRequest, focusedOn finding: String? = nil) -> Bool {
        guard checkout.map(LibraryCheckout.init) == LibraryCheckout(draft.checkout.checkout) else { return false }
        sequence = UUID()
        busy = false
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
            return await perform(current: current) { git in
                let report = try followUp.request.validate(bytes, git: git)
                guard report.report.findings.allSatisfy({ $0.id == followUp.finding }) else {
                    throw WorkspaceError("The focused report contains an unrelated finding.")
                }
                return report
            } apply: { followUpResult = $0 } != nil
        }
        guard let request else { return false }
        return await perform(current: current) { git in
            let report = try request.validate(bytes, git: git)
            return (report, try ProjectHealthDecisions(workspace: git.store).load(request, report))
        } apply: { report, reasons in
            result = report
            dismissed = reasons
            improvements.reset()
            source = nil
        } != nil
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
                    dismissed = try self.result.map { try ProjectHealthDecisions(workspace: git.store).load(request, $0) } ?? [:]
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

    func checkPrompt(_ request: ProjectAuditRequest, finding: Bool, current: () -> Bool) async -> Bool {
        guard checkout.map(LibraryCheckout.init) == LibraryCheckout(request.checkout.checkout) else { return false }
        if finding {
            guard self.request?.id == request.id else { return false }
            return await refresh(current: current) == .verified && current() && self.request?.id == request.id
        }
        return await perform(current: current) { git in
            let observed = try ProjectAuditCheckout.read(request.checkout.checkout, scope: request.scope, git: git)
            guard request.freshness(in: observed) != .stale else { throw WorkspaceError.changed }
            return true
        } apply: { _ in } == true
    }

    func isCurrentImprovement(_ item: ProjectImprovement, endpoint: ProjectImprovement.Endpoint) -> Bool {
        guard checkout == item.request.checkout.checkout, request?.id == item.request.id, let result,
            result.report.findings.contains(where: { $0 == item.finding }),
            dismissed[item.id] == nil,
            let selected = improvements.items.first(where: { $0.id == item.id }),
            endpoint.readOnly || (selected.approved && selected.sameProposal(as: item)) else { return false }
        return true
    }

    func checkImprovement(_ item: ProjectImprovement, endpoint: ProjectImprovement.Endpoint, current: () -> Bool) async -> Bool {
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
        } apply: { self.result?.freshness = $0 }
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
        guard let freshness = await perform(current: current, read: { git in
            Self.revalidate(request, result, git: git)
        }, apply: { self.result?.freshness = $0 }), freshness == .verified, current(), let latest = self.result else { return }
        do {
            let decisions = ProjectHealthDecisions(workspace: git.store)
            try decisions.save(reason, finding: finding, request: request, result: latest)
            if reason != nil { improvements.exclude(finding.id) }
            dismissed = try decisions.load(request, latest)
        } catch {
            message = error.localizedDescription
        }
    }

    private func perform<Value: Sendable>(background: Bool = false, current: () -> Bool, read: @escaping @Sendable (ReviewGit) throws -> Value,
        apply: (Value) -> Void) async -> Value?
    {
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
            let value = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard sequence == token, current(), !Task.isCancelled else { return nil }
            apply(value)
            return value
        } catch {
            if sequence == token, current(), !Task.isCancelled { message = error.localizedDescription }
            return nil
        }
    }

    private nonisolated static func revalidate(_ request: ProjectAuditRequest, _ result: ProjectAuditResult,
        git: ReviewGit) -> ProjectAuditRequest.Freshness
    {
        let root = request.checkout.checkout.path
        guard let scope = try? ProjectAuditCheckout.checkedScope(request.scope, in: root),
            scope == request.checkout.scope
        else { return .stale }
        do {
            let observed = try ProjectAuditCheckout.read(request.checkout.checkout, scope: request.scope, git: git)
            let freshness = request.freshness(in: observed)
            guard freshness == .verified else { return freshness }
            guard (try? ProjectAuditResult.verify(result.report.evidence, in: request.checkout.checkout)) == result.evidence else { return .stale }
            return result.report.revision == nil || !result.evidenceCovered ? .unverified : .verified
        } catch let error as WorkspaceError where error == .changed {
            return .stale
        } catch {
            return .unverified
        }
    }
}
