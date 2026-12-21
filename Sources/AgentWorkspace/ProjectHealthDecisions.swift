import Darwin
import Foundation

struct ProjectHealthDecisions: Sendable {
    let workspace: WorkspaceStore

    private struct Key: Encodable {
        let repository: LocalRepository
        let scope: Data
        let finding: String
    }

    private struct Decision: Codable {
        let fingerprint: String
        let reason: String
    }

    private func filename(_ request: ProjectAuditRequest, _ finding: ProjectAudit.Finding) throws -> String {
        let key = Key(
            repository: request.checkout.checkout.repository, scope: Data(request.scope.utf8), finding: finding.id)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return WorkflowText.hash(try encoder.encode(key)) + ".json"
    }

    private func directory(create: Bool) throws -> WorkflowDirectory? {
        if !create, try fileInfo(workspace.root) == nil { return nil }
        guard let directory = try workspace.directory("ProjectHealth-v1", create: create) else { return nil }
        guard let info = try fileInfo(directory.path), info.st_mode & 0o077 == 0 else {
            throw WorkspaceError("Project Health decision storage must be private to your account.")
        }
        return directory
    }

    func load(_ request: ProjectAuditRequest, _ result: ProjectAuditResult) throws -> [String: String] {
        guard result.freshness == .verified, let directory = try directory(create: false) else { return [:] }
        var reasons: [String: String] = [:]
        for finding in result.report.findings {
            if let data = try directory.read(filename(request, finding), limit: 8192) {
                let decision = try JSONDecoder().decode(Decision.self, from: data)
                if decision.fingerprint == (try result.fingerprint(finding)) { reasons[finding.id] = decision.reason }
            }
        }
        return reasons
    }

    func save(
        _ reason: String?, finding: ProjectAudit.Finding, request: ProjectAuditRequest,
        result: ProjectAuditResult
    ) throws {
        guard result.freshness == .verified, result.report.findings.contains(where: { $0.id == finding.id }) else {
            throw WorkspaceError.stale
        }
        if let reason { try WorkflowText.check(reason, limit: 1_000, field: "Dismissal reason") }
        let filename = try filename(request, finding)
        let fingerprint = try result.fingerprint(finding)
        try workspace.locked { _ in
            guard let directory = try directory(create: true) else { throw WorkspaceError.stale }
            try directory.locked {
                if let reason {
                    let data = try JSONEncoder().encode(Decision(fingerprint: fingerprint, reason: reason))
                    _ = try directory.publish(data, as: filename, replace: true)
                } else if let data = try directory.read(filename, limit: 8192),
                    try JSONDecoder().decode(Decision.self, from: data).fingerprint == fingerprint
                {
                    try directory.remove(filename, matching: data)
                }
            }
        }
    }
}
