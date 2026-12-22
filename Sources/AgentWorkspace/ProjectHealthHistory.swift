import Darwin
import Foundation

struct ProjectHealthHistory: Sendable {
    static let byteLimit = 1024 * 1024
    static let scopeLimit = 30
    static let findingLimit = 60

    enum Status: String, Codable, Sendable {
        case new = "New", stillOpen = "Still open", resolved = "Resolved", recurring = "Recurring", unknown = "Unknown"
    }

    struct Evidence: Codable, Equatable, Sendable {
        let date: Date
        let revision: String?
        let fingerprint: String?
        let citations: [ProjectAudit.Evidence]

        init(date: Date, revision: String?, fingerprint: String? = nil, citations: [ProjectAudit.Evidence]) {
            self.date = date
            self.revision = revision
            self.fingerprint = fingerprint
            self.citations = Array(citations.filter { $0.path.utf8.count <= 512 }.prefix(4))
        }
    }

    struct Finding: Codable, Identifiable, Sendable {
        let id: String
        let area: ProjectAudit.Area
        var status: Status
        var latest: Evidence
        var prior: Evidence?
        var resolution: Evidence?
        var earlierResolution: Evidence?
        var checks: [ProjectHealthCheckEvidence] = []

        var changed: Bool {
            guard let previous = prior?.fingerprint, let current = latest.fingerprint else { return false }
            return previous != current
        }
    }

    struct Scope: Codable, Identifiable, Sendable {
        struct ID: Hashable {
            let checkout: DirectoryID
            let folder: DirectoryID
            let path: Data
            let version: Int
        }

        var id: ID { ID(checkout: checkout, folder: folder, path: path, version: version) }

        let checkout: DirectoryID
        let folder: DirectoryID
        let path: Data
        let version: Int
        var lastFullAudit: Date?
        var updated: Date
        var findings: [Finding] = []

        init(_ request: ProjectAuditRequest, version: Int = 1, now: Date) {
            checkout = LibraryCheckout(request.checkout.checkout).directory
            folder = request.checkout.scope.directory
            path = Data(request.scope.utf8)
            self.version = version
            updated = now
        }

        var name: String { String(decoding: path, as: UTF8.self) }
        var resolutionCandidates: [String] { findings.filter { $0.resolution == nil }.map(\.id) }

        func matches(_ other: Self) -> Bool {
            id == other.id
        }

        func comparison(_ result: ProjectAuditResult, focusedOn target: String?, now: Date) throws -> [Finding] {
            let report = result.report
            let relevant = findings.filter { target == nil || $0.id == target }
            let observed = Dictionary(
                uniqueKeysWithValues: report.findings.filter { target == nil || $0.id == target }
                    .map { ($0.id, $0) })
            let verified = result.freshness == .verified
            var compared: [Finding] = []
            for var finding in relevant {
                if verified, let present = observed[finding.id] {
                    finding.prior = finding.latest
                    finding.latest = Evidence(
                        date: now, revision: report.revision,
                        fingerprint: try result.fingerprint(present), citations: present.evidence)
                    finding.status = finding.resolution == nil ? .stillOpen : .recurring
                    if let resolution = finding.resolution { finding.earlierResolution = resolution }
                    finding.resolution = nil
                } else if finding.resolution == nil || !verified {
                    finding.status = .unknown
                }
                compared.append(finding)
            }
            let known = Set(relevant.map(\.id))
            for finding in observed.values where !known.contains(finding.id) && finding.id.utf8.count <= 160 {
                let evidence = Evidence(
                    date: now, revision: report.revision,
                    fingerprint: verified ? try result.fingerprint(finding) : nil, citations: finding.evidence)
                compared.append(
                    Finding(
                        id: finding.id, area: finding.area, status: verified ? .new : .unknown,
                        latest: evidence))
            }
            return compared.sorted { $0.id < $1.id }
        }

        static func resolutionCoverage(for finding: Finding, in result: ProjectAuditResult) -> ProjectAudit.Coverage? {
            let report = result.report
            guard result.freshness == .verified, !report.incomplete,
                !report.findings.contains(where: { $0.id == finding.id })
            else { return nil }
            return report.areas.first {
                $0.area == finding.area && $0.evidence.contains(where: { $0.path.utf8.count <= 512 })
                    && ($0.status == .established || $0.status == .partial)
                    && mentionsResolution(finding.id, in: $0.summary)
            }
        }

        private static func mentionsResolution(_ id: String, in summary: String) -> Bool {
            let escapedID = NSRegularExpression.escapedPattern(for: id)
            let sentence =
                #"(?:^\s*|[.!?]\s+)"# + escapedID
                + #" is resolved(?: through a documented manual procedure)?\.(?=\s|$)"#
            return summary.range(of: sentence, options: .regularExpression) != nil
        }

        mutating func retain(_ compared: [Finding], focusedOn target: String?, now: Date) {
            updated = now
            if target == nil { lastFullAudit = now }
            let stored = Dictionary(uniqueKeysWithValues: findings.map { ($0.id, $0) })
            let affected = Set(compared.map(\.id))
            // Uncertain absence never overwrites the last verified finding or resolution.
            findings =
                findings.filter { !affected.contains($0.id) }
                + compared.compactMap {
                    $0.status == .unknown ? stored[$0.id] : $0
                }
            findings.sort {
                let left = $0.resolution == nil
                let right = $1.resolution == nil
                if left != right { return left }
                if $0.latest.date != $1.latest.date { return $0.latest.date > $1.latest.date }
                return $0.id < $1.id
            }
            findings = Array(findings.prefix(ProjectHealthHistory.findingLimit))
        }
    }

    enum Cadence: Int, CaseIterable, Codable, Identifiable, Sendable {
        case weekly = 7, monthly = 30
        var id: Int { rawValue }
        var title: String { self == .weekly ? "Every 7 days" : "Every 30 days" }

        func next(after date: Date) -> Date { date.addingTimeInterval(Double(rawValue) * 86_400) }
    }

    struct Record: Codable, Sendable {
        var version = 1
        var scopes: [Scope] = []
        var importedRequests: [String] = []
        var reminderPending = false
        var cadence: Cadence?
        var nextReminder: Date?
        var lastCheck: Date?

        mutating func remind(at date: Date) -> Bool {
            guard cadence != nil, let nextReminder, nextReminder <= date else { return false }
            reminderPending = true
            self.nextReminder = nil
            return true
        }

        mutating func accept(_ request: ProjectAuditRequest) -> Bool {
            let id = WorkflowText.hash(Data(request.id.utf8))
            guard !importedRequests.contains(id) else { return false }
            importedRequests = Array((importedRequests + [id]).suffix(ProjectHealthHistory.scopeLimit))
            return true
        }

        func previous(in checkout: ReviewCheckout) -> Scope? {
            scopes.filter { $0.checkout == LibraryCheckout(checkout).directory && $0.lastFullAudit != nil }
                .max { ($0.lastFullAudit ?? .distantPast) < ($1.lastFullAudit ?? .distantPast) }
        }

        func scope(_ request: ProjectAuditRequest, version: Int, now: Date) -> Scope {
            let key = Scope(request, version: version, now: now)
            return scopes.first(where: { $0.matches(key) }) ?? key
        }

        mutating func retain(_ scope: Scope) {
            scopes.removeAll(where: { $0.matches(scope) })
            scopes.insert(scope, at: 0)
            if scopes.count > ProjectHealthHistory.scopeLimit { scopes.removeLast() }
        }
    }

    let workspace: WorkspaceStore

    func load(_ checkout: ReviewCheckout) throws -> Record {
        try access(checkout, create: false) { _, record in record }
    }

    func update<Value>(_ checkout: ReviewCheckout, _ change: (inout Record) throws -> Value) throws -> (Record, Value) {
        try access(checkout, create: true) { directory, previous in
            guard let directory else { throw WorkspaceError.stale }
            var record = previous
            let value = try change(&record)
            let encoder = JSONEncoder()
            var bytes = try encoder.encode(record)
            while bytes.count > Self.byteLimit, record.scopes.count > 1 {
                record.scopes.removeLast()
                bytes = try encoder.encode(record)
            }
            guard bytes.count <= Self.byteLimit, LibraryCatalog.verifies(LibraryCheckout(checkout)) else {
                throw WorkspaceError("Project Health history could not be saved for the verified checkout.")
            }
            _ = try directory.publish(bytes, as: try filename(checkout), replace: true)
            return (record, value)
        }
    }

    private func filename(_ checkout: ReviewCheckout) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return WorkflowText.hash(try encoder.encode(checkout.repository)) + ".json"
    }

    private func access<Value>(
        _ checkout: ReviewCheckout, create: Bool,
        _ body: (WorkflowDirectory?, Record) throws -> Value
    ) throws -> Value {
        guard LibraryCatalog.verifies(LibraryCheckout(checkout)) else { throw WorkspaceError.stale }
        let root = try workspace.root
        let path = root + "/ProjectHealth History-v1"
        guard !containsPath(path, checkout.path), !containsPath(checkout.path, path),
            !containsPath(path, checkout.repository.path), !containsPath(checkout.repository.path, path)
        else {
            throw WorkspaceError("Project Health history storage overlaps the project checkout.")
        }
        if !create, try fileInfo(root) == nil { return try body(nil, Record()) }
        guard let directory = try workspace.directory("ProjectHealth History-v1", create: create) else {
            return try body(nil, Record())
        }
        guard let info = try fileInfo(directory.path), info.st_mode & 0o077 == 0 else {
            throw WorkspaceError("Project Health history storage must be private to your account.")
        }
        return try directory.locked(until: .now() + .milliseconds(250)) {
            guard let bytes = try directory.read(filename(checkout), limit: Self.byteLimit) else {
                return try body(directory, Record())
            }
            guard let record = try? JSONDecoder().decode(Record.self, from: bytes), record.version == 1,
                record.scopes.count <= Self.scopeLimit, record.importedRequests.count <= Self.scopeLimit,
                record.scopes.allSatisfy({ scope in
                    ProjectAudit.validPath(scope.name, scope: true) && Data(scope.name.utf8) == scope.path
                        && scope.findings.count <= Self.findingLimit
                        && Set(scope.findings.map(\.id)).count == scope.findings.count
                })
            else { throw WorkspaceError("Unsupported or damaged local Project Health history.") }
            return try body(directory, record)
        }
    }
}
