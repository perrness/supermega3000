import CoreFoundation
import Foundation

struct ProjectAudit: Codable, Sendable {
    static let limit = 65_536

    enum Area: String, Codable, CaseIterable, Sendable {
        case instructions, buildRun = "build-run", packageBoundaries = "package-boundaries"
        case staticChecks = "static-checks", tests, runtimeVerification = "runtime-verification"
        case properties, featureCoverage = "feature-coverage", ci, recurringWorkarounds = "recurring-workarounds"

        var title: String { self == .ci ? "CI" : rawValue.replacingOccurrences(of: "-", with: " ").capitalized }
    }

    enum Status: String, Codable, Sendable {
        case established, partial, missing, unknown, notApplicable = "not-applicable"
    }

    enum Priority: String, Codable, CaseIterable, Sendable {
        case high, medium, low
    }

    enum Effort: String, Codable, Sendable {
        case small, medium, large
    }

    struct Evidence: Codable, Hashable, Sendable {
        let path: String
        let line: Int
        static func == (left: Self, right: Self) -> Bool {
            left.line == right.line && left.path.utf8.elementsEqual(right.path.utf8)
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(line)
            hasher.combine(Data(path.utf8))
        }

        var label: String { "\(ReviewFile.display(path)):\(line)" }
    }

    struct Coverage: Codable, Identifiable, Sendable {
        let area: Area
        let status: Status
        let summary: String
        let evidence: [Evidence]
        var id: Area { area }
    }

    struct Finding: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let area: Area
        let priority: Priority
        let evidence: [Evidence]
        let impact: String
        let remedy: String
        let effort: Effort
        let acceptanceCheck: String
    }

    struct Gap: Codable, Sendable {
        let area: Area?
        let reason: String
    }

    let version: Int
    let requestId: String
    let revision: String?
    let scope: String
    let areas: [Coverage]
    let findings: [Finding]
    let gaps: [Gap]
    let truncated: Bool

    var evidence: Set<Evidence> { Set(areas.flatMap(\.evidence) + findings.flatMap(\.evidence)) }
    var incomplete: Bool { truncated || !gaps.isEmpty || areas.contains { $0.status == .unknown } }

    var focusedSummary: String {
        if let finding = findings.first { return finding.impact }
        return incomplete ? "No matching finding returned. Inspection was incomplete." : "No matching finding returned."
    }

    static func decode(_ bytes: Data) throws -> Self {
        let invalid = WorkspaceError("The report does not match the Project Audit v1 format.")
        guard bytes.count <= limit else { throw WorkspaceError("The report exceeds 65,536 bytes.") }
        guard let json = String(data: bytes, encoding: .utf8), !json.utf8.contains(0),
            let object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
            let version = object["version"], integer(version), object["revision"] != nil,
            let gaps = object["gaps"] as? [[String: Any]], gaps.allSatisfy({ $0["area"] != nil }),
            let areas = object["areas"] as? [[String: Any]], let findings = object["findings"] as? [[String: Any]],
            (areas + findings).allSatisfy({ item in
                guard let evidence = item["evidence"] as? [[String: Any]] else { return false }
                return evidence.allSatisfy { $0.count == 2 && $0["path"] != nil && $0["line"].map(integer) == true }
            }),
            let report = try? JSONDecoder().decode(Self.self, from: bytes),
            report.version == 1, nonempty(report.requestId), validPath(report.scope, scope: true),
            report.revision.map({ $0.wholeMatch(of: /[0-9a-f]{40}(?:[0-9a-f]{24})?/) != nil }) ?? true,
            report.areas.map(\.area) == Area.allCases, report.areas.allSatisfy({ nonempty($0.summary) }),
            report.gaps.allSatisfy({ nonempty($0.reason) }),
            Set(report.areas.filter { $0.status == .unknown }.map(\.area)).isSubset(
                of: Set(report.gaps.compactMap(\.area))),
            report.findings.count <= 20, Set(report.findings.map(\.id)).count == report.findings.count,
            report.findings.elementsEqual(report.findings.sorted(by: findingOrder), by: { $0.id == $1.id }),
            report.findings.allSatisfy({ finding in
                finding.id.hasPrefix(finding.area.rawValue + ".")
                    && finding.id.dropFirst(finding.area.rawValue.count + 1)
                        .wholeMatch(of: /[a-z0-9]+(?:-[a-z0-9]+)*/) != nil
                    && !finding.evidence.isEmpty && nonempty(finding.impact)
                    && nonempty(finding.remedy) && nonempty(finding.acceptanceCheck)
            }),
            report.evidence.allSatisfy({ validPath($0.path) && $0.line > 0 })
        else { throw invalid }
        return report
    }

    static func validPath(_ path: String, scope: Bool = false) -> Bool {
        if scope && path == "." { return true }
        let bytes = path.utf8
        let drivePrefix =
            bytes.count >= 2 && bytes.dropFirst().first == 58
            && bytes.prefix(1).contains { (65...90).contains($0) || (97...122).contains($0) }
        return ReviewPrompt.isPrintable(path) && !bytes.contains(92) && !drivePrefix
            && bytes.split(separator: 47, omittingEmptySubsequences: false).allSatisfy {
                let segment = String(decoding: $0, as: UTF8.self).lowercased()
                return !segment.isEmpty && segment != "." && segment != ".." && segment != ".git"
            }
    }

    private static func integer(_ value: Any) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return !["d", "f"].contains(String(cString: number.objCType))
    }

    private static func nonempty(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func findingOrder(_ left: Finding, _ right: Finding) -> Bool {
        if left.priority == right.priority { return left.id < right.id }
        let priority = Priority.allCases
        return priority.firstIndex(of: left.priority)! < priority.firstIndex(of: right.priority)!
    }
}
