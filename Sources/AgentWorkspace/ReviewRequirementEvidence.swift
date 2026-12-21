import Foundation

struct ReviewRequirementEvidence {
    enum Status: String {
        case passed = "Passed", failed = "Failed", skipped = "Skipped", blocked = "Blocked"
        case manual = "Manual", stale = "Stale", unknown = "Unknown"
    }

    struct Key: Equatable {
        let scope: ReviewGuideRequest.Scope
        let requirements: ReviewRequirements
        let criterion: String
    }

    struct Case: Identifiable, Sendable {
        struct ID: Hashable, Sendable {
            let run: UUID
            let invocation: UUID
            let report: String
            let reportIndex: Int
            let test: Int
        }

        let id: ID
        let command: VerificationPlan.Command
        let test: VerificationJUnit.Test
        let report: VerificationEvidence.Report
        let verified: Bool

        var label: String {
            (test.identity.suite + [test.identity.className, test.identity.name]).joined(separator: " / ")
        }
    }

    struct Link: Sendable {
        enum Target: Sendable {
            case test(VerificationJUnit.Test.Identity, command: VerificationPlan.Command, exact: Case.ID?)
            case journey(VerificationRecipe.Journey)
        }

        let id = UUID()
        let plan: VerificationPlan
        let target: Target

        var context: ReviewContext { plan.context }

        var rerunJourneys: [VerificationRecipe.Journey] {
            if case .journey(let journey) = target { return [journey] }
            return []
        }

        var rerunCommands: [VerificationPlan.Command] {
            switch target {
            case .test(_, let command, _):
                return plan.commands.first { $0 == command }.map { [$0] } ?? []
            case .journey(let journey):
                let names = plan.source?.recipe.relevant(to: [journey.id]) ?? []
                let commands = names.compactMap { name in plan.commands.first { $0.name == name } }
                return commands.count == names.count ? commands : []
            }
        }

        func investigation(criterion: String, result: Resolution) -> String {
            let description: String
            switch target {
            case .test(let identity, let command, let exact):
                let label = (identity.suite + [identity.className, identity.name]).joined(separator: " / ")
                let selected =
                    "Linked test " + ReviewPrompt.quote(label, limit: 600)
                    + " from check " + ReviewPrompt.quote(command.name, limit: 160) + "."
                if let test = result.test {
                    description =
                        selected + " " + Self.occurrence(test.id)
                        + " Captured JUnit outcome " + ReviewPrompt.quote(test.test.outcome.rawValue) + "."
                } else if let exact {
                    description = selected + " The selected occurrence is unavailable. " + Self.occurrence(exact)
                } else {
                    description = selected + " No unambiguous matching JUnit occurrence is available."
                }
            case .journey(let journey):
                description =
                    "Linked journey " + ReviewPrompt.quote(journey.id, limit: 200)
                    + " from recipe " + ReviewPrompt.quote(plan.source?.path ?? "unavailable", limit: 400)
                    + ". No independently observed journey outcome is available."
            }
            let runContext =
                result.run.map { $0.investigation() }
                ?? ("No run is currently retained for checkout " + ReviewPrompt.quote(plan.checkout.path)
                    + ". Keep the investigation read-only and ask before running checks.")
            return "Investigate this quoted criterion " + ReviewPrompt.quote(criterion, limit: 700)
                + ". " + description + " Review result " + ReviewPrompt.quote(result.status.rawValue)
                + ". " + ReviewPrompt.quote(result.detail, limit: 600) + ". " + runContext
        }

        private static func occurrence(_ id: Case.ID) -> String {
            "Run " + ReviewPrompt.quote(id.run.uuidString) + ", invocation "
                + ReviewPrompt.quote(id.invocation.uuidString)
                + ", report " + ReviewPrompt.quote(id.report, limit: 400) + " (report "
                + ReviewPrompt.quote(String(id.reportIndex + 1))
                + "), case "
                + ReviewPrompt.quote(String(id.test + 1)) + "."
        }
    }

    struct Manual {
        let checkout: ReviewCheckout
        let snapshot: VerificationRun.Snapshot
        let name: String
        let notes: String
        let blocked: Bool
        let artifact: VerificationEvidenceFile?
    }

    enum Record {
        case observed(Link)
        case manual(Manual)
    }

    struct Resolution {
        var status: Status
        var detail: String
        var test: Case?
        var run: VerificationRun?
    }

    static func cases(in run: VerificationRun) -> [Case] {
        var cases: [Case] = []
        for invocation in run.invocations {
            guard let evidence = invocation.evidence else { continue }
            for (reportIndex, report) in evidence.reports.enumerated() {
                for test in report.parsed.suites.flatMap(\.tests) {
                    cases.append(
                        Case(
                            id: .init(
                                run: run.id, invocation: invocation.id,
                                report: report.id, reportIndex: reportIndex, test: test.id),
                            command: invocation.command, test: test, report: report,
                            verified: !run.cancelled && invocation.exitCode != nil && evidence.caseCaptureComplete))
                }
            }
        }
        return cases
    }

    static func link(_ candidate: Case, in run: VerificationRun) -> Link? {
        let matches = cases(in: run).filter { $0.test.identity == candidate.test.identity }
        guard matches.contains(where: { $0.id == candidate.id }) else { return nil }
        return Link(
            plan: run.plan,
            target: .test(
                candidate.test.identity, command: candidate.command,
                exact: matches.count == 1 ? nil : candidate.id))
    }

    static func currency(
        _ tested: VerificationRun.Snapshot, _ current: VerificationRun.Snapshot?,
        revision: String?, headOnly: Bool
    ) -> Status? {
        guard let current, tested.complete, current.complete, tested.digest != nil, current.digest != nil,
            let revision, tested.revision != nil, current.revision != nil
        else { return .unknown }
        guard tested == current, tested.revision == revision,
            !headOnly || tested.changeState == "clean"
        else { return .stale }
        return nil
    }

    private static func matchesOrigin(_ candidate: VerificationPlan.Command, _ origin: VerificationPlan.Command) -> Bool
    {
        candidate == origin && candidate.name.utf8.elementsEqual(origin.name.utf8)
            && candidate.check.cwd.utf8.elementsEqual(origin.check.cwd.utf8)
            && candidate.check.argv.elementsEqual(origin.check.argv) { $0.utf8.elementsEqual($1.utf8) }
    }

    static func resolve(
        _ manual: Manual, current: VerificationRun.Snapshot?, revision: String?,
        headOnly: Bool
    ) -> Resolution {
        let status = currency(manual.snapshot, current, revision: revision, headOnly: headOnly)
        return Resolution(
            status: status ?? (manual.blocked ? .blocked : .manual),
            detail: manual.name + (status == nil ? "" : " · Playtest provenance is stale or unverified."))
    }

    static func resolve(
        _ link: Link, run: VerificationRun?, checkout: ReviewCheckout,
        current: VerificationRun.Snapshot?, revision: String?, headOnly: Bool
    ) -> Resolution {
        guard let run, run.plan.context == link.context, run.plan.checkout == checkout else {
            return Resolution(status: .stale, detail: "Linked run is no longer retained for this task and checkout.")
        }
        var result: Resolution
        switch link.target {
        case .test(let identity, let command, let exact):
            let matches =
                run.plan.source == link.plan.source
                ? cases(in: run).filter { $0.test.identity == identity && matchesOrigin($0.command, command) } : []
            if let exact, exact.run != run.id {
                return Resolution(
                    status: .stale, detail: "The explicitly selected case belonged to a previous run.", run: run)
            }
            guard
                let test = exact.flatMap({ id in matches.first { $0.id == id } })
                    ?? (exact == nil && matches.count == 1 ? matches.first : nil)
            else {
                let detail =
                    matches.count > 1
                    ? "Multiple matching cases. Choose the exact invocation, report and case."
                    : "No matching fresh report for this test in the retained run."
                return Resolution(status: .unknown, detail: detail, run: run)
            }
            let status: Status =
                switch test.test.outcome {
                case .passed: .passed
                case .failed, .error: .failed
                case .skipped: .skipped
                case .unknown: .unknown
                }
            result = Resolution(
                status: test.verified ? status : .unknown,
                detail: test.verified ? test.label : test.label + " · Report or command completion uncertain.",
                test: test, run: run)
        case .journey(let journey):
            guard run.plan.source == link.plan.source, run.plan.journeys.contains(journey) else {
                return Resolution(status: .unknown, detail: "The retained run did not select this journey.", run: run)
            }
            let attempted = run.invocations.filter { $0.exitCode != nil }.map(\.command)
            let relevant = link.rerunCommands
            let blocked = run.cancelled || relevant.isEmpty || !relevant.allSatisfy(attempted.contains)
            result = Resolution(
                status: blocked ? .blocked : .unknown,
                detail: journey.id
                    + (blocked ? " · Relevant checks did not complete." : " · No observed journey outcome."),
                run: run)
        }
        let status =
            currency(run.start, run.end, revision: revision, headOnly: headOnly)
            ?? currency(run.end, current, revision: revision, headOnly: headOnly)
        if let status {
            result.status = status
            result.detail +=
                status == .stale
                ? " · Tested revision or checkout inputs changed."
                : " · Checkout inputs could not be verified."
        }
        return result
    }
}
