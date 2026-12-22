import Darwin
import Foundation

struct ProjectAuditCheckout: Sendable {
    struct Scope: Equatable, Sendable {
        let path: Data
        let directory: DirectoryID
    }

    let checkout: ReviewCheckout
    let scope: Scope
    let revision: String?
    let branch: Data?
    let digest: String
    let complete: Bool
    let workingPaths: Set<Data>

    static func read(_ checkout: ReviewCheckout, scope: String, git: ReviewGit, includeWorkingPaths: Bool = false)
        throws -> Self
    {
        let snapshot = try git.read(checkout, includeWorkingPaths: includeWorkingPaths)
        return Self(
            checkout: checkout, scope: try checkedScope(scope, in: checkout.path),
            revision: snapshot.target.unborn ? nil : snapshot.target.head,
            branch: snapshot.target.branch.map { Data($0.utf8) }, digest: snapshot.digest, complete: snapshot.complete,
            workingPaths: snapshot.workingPaths ?? [])
    }

    static func checkedScope(_ scope: String, in root: String) throws -> Scope {
        guard ProjectAudit.validPath(scope, scope: true) else {
            throw WorkspaceError("Enter a repository-relative folder, or leave it blank for the checkout root.")
        }
        do {
            let path = try resolved(scope, in: root)
            return Scope(path: Data(path.utf8), directory: try DirectoryID(path))
        } catch {
            throw WorkspaceError("The requested folder could not be verified inside the checkout.")
        }
    }

    fileprivate static func resolved(_ path: String, in root: String) throws -> String {
        let resolved = try physicalPath(path == "." ? root : root + "/" + path)
        if resolved.utf8.elementsEqual(root.utf8) { return resolved }
        let prefix = (root + "/").utf8
        guard resolved.utf8.starts(with: prefix),
            ProjectAudit.validPath(String(decoding: resolved.utf8.dropFirst(prefix.count), as: UTF8.self))
        else { throw WorkspaceError.stale }
        return resolved
    }
}

struct ProjectAuditRequest: Identifiable, Sendable {
    let id: String
    let scope: String
    let checkout: ProjectAuditCheckout
    let reportURL: URL?

    init(
        id: String = UUID().uuidString, scope: String, checkout: ProjectAuditCheckout,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) {
        self.id = id
        self.scope = scope
        self.checkout = checkout
        if temporaryDirectory.isFileURL, let directory = try? physicalPath(temporaryDirectory.path),
            !containsPath(checkout.checkout.path, directory)
        {
            reportURL = URL(fileURLWithPath: directory, isDirectory: true)
                .appendingPathComponent("project-audit-\(UUID().uuidString).json")
        } else {
            reportURL = nil
        }
    }

    private init(id: String, scope: String, checkout: ProjectAuditCheckout, reportURL: URL?) {
        self.id = id
        self.scope = scope
        self.checkout = checkout
        self.reportURL = reportURL
    }

    func rebound(to selected: ReviewCheckout) -> Self? {
        guard LibraryCheckout(checkout.checkout) == LibraryCheckout(selected) else { return nil }
        return Self(
            id: id, scope: scope,
            checkout: ProjectAuditCheckout(
                checkout: selected, scope: checkout.scope, revision: checkout.revision, branch: checkout.branch,
                digest: checkout.digest, complete: checkout.complete, workingPaths: checkout.workingPaths),
            reportURL: reportURL)
    }

    var instruction: String {
        let revision = checkout.revision.map { ReviewPrompt.quote($0) } ?? "null"
        let delivery: String
        if let reportURL {
            delivery =
                "Write the report as the sole JSON object in \(ReviewPrompt.quote(reportURL.path)). "
                + "This is the only permitted write. Verify the parent is the existing private temporary directory outside "
                + "the checkout. Create the file exclusively with mode 0600. Do not overwrite any file or follow or create links. "
                + "On success, confirm briefly in the terminal. If the path is unsafe or saving fails, return only the JSON object in the terminal."
        } else {
            delivery = "Do not write any files. Return only the JSON object in the terminal."
        }
        return
            "Audit the selected working tree at \(ReviewPrompt.quote(checkout.checkout.path)) with repository-relative scope "
            + "\(ReviewPrompt.quote(scope)). Keep the checkout read-only. Do not edit the checkout, change Git state, run checks, or upload anything. "
            + "Produce a project-audit version 1 JSON object for requestId \(ReviewPrompt.quote(id)). "
            + "The requested HEAD is \(revision). Verify the actual checkout revision before reporting. " + delivery
    }

    enum Freshness: Equatable, Sendable {
        case verified, stale, unverified

        var message: String {
            switch self {
            case .verified: "Verified against the selected working tree."
            case .stale: "Stale evidence. The checkout, scope or cited files changed. Run a new audit."
            case .unverified: "Unverified evidence. The checkout or revision could not be fully verified."
            }
        }
    }

    func freshness(in observed: ProjectAuditCheckout) -> Freshness {
        guard checkout.checkout == observed.checkout, checkout.scope == observed.scope,
            checkout.revision == observed.revision, checkout.branch == observed.branch,
            checkout.digest == observed.digest
        else { return .stale }
        return checkout.complete && observed.complete && observed.revision != nil ? .verified : .unverified
    }

    func validate(_ bytes: Data, git: ReviewGit) throws -> ProjectAuditResult {
        let report = try ProjectAudit.decode(bytes)
        guard report.requestId.utf8.elementsEqual(id.utf8), report.scope.utf8.elementsEqual(scope.utf8) else {
            throw WorkspaceError("The report belongs to a different audit request or scope.")
        }
        guard report.revision == nil || report.revision == checkout.revision else {
            throw WorkspaceError("The report revision does not match the requested HEAD.")
        }
        let before = try ProjectAuditCheckout.read(checkout.checkout, scope: scope, git: git)
        let evidence = try ProjectAuditResult.verify(report.evidence, in: checkout.checkout)
        let after = try ProjectAuditCheckout.read(checkout.checkout, scope: scope, git: git)
        guard before.digest == after.digest, before.scope == after.scope else { throw WorkspaceError.changed }
        let freshness = freshness(in: after)
        let covered = evidence.allSatisfy { path, file in
            path == file.resolved && checkout.workingPaths.contains(path)
        }
        return ProjectAuditResult(
            report: report, evidence: evidence, evidenceCovered: covered,
            freshness: freshness == .verified && (report.revision == nil || !covered) ? .unverified : freshness)
    }
}

enum ProjectAuditReportFile {
    static func read(_ url: URL, saved: Bool = false) throws -> Data {
        guard url.isFileURL, url.pathExtension.lowercased() == "json" else {
            throw WorkspaceError("Choose a local JSON (.json) file.")
        }
        do {
            return try WorkflowDirectory.readFile(url.path, name: "the audit JSON file", limit: ProjectAudit.limit)
        } catch {
            if saved, (try? fileInfo(url.path) == nil) == true {
                throw WorkspaceError(
                    "No saved report yet. Wait for the agent to finish, then try again, or choose a file.")
            }
            throw error
        }
    }
}

struct ProjectAuditSource: Identifiable, Sendable {
    let citation: ProjectAudit.Evidence
    let firstLine: Int
    let lines: [String]
    var id: ProjectAudit.Evidence { citation }
}

struct ProjectAuditResult: Sendable {
    struct VerifiedFile: Equatable, Sendable {
        let resolved: Data
        let hash: String
    }

    let report: ProjectAudit
    let evidence: [Data: VerifiedFile]
    let evidenceCovered: Bool
    var freshness: ProjectAuditRequest.Freshness

    func fingerprint(_ finding: ProjectAudit.Finding) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let content = try encoder.encode(finding)
        let hashes = finding.evidence.compactMap { evidence[Data($0.path.utf8)]?.hash }
        return WorkflowText.hash(content + Data(hashes.joined().utf8))
    }

    static func verify(_ citations: Set<ProjectAudit.Evidence>, in checkout: ReviewCheckout) throws -> [Data:
        VerifiedFile]
    {
        let root = try verifiedRoot(checkout)
        defer { close(root) }
        var result: [Data: VerifiedFile] = [:]
        var remaining = 16 * 1024 * 1024
        for (key, references) in Dictionary(grouping: citations, by: { Data($0.path.utf8) }) {
            try Task.checkCancellation()
            let file = String(decoding: key, as: UTF8.self)
            let content = try read(
                file, under: root, checkoutPath: checkout.path, limit: min(remaining, ReviewPatch.limit))
            remaining -= content.bytes.count
            guard references.allSatisfy({ $0.line <= content.lines.count }) else { throw invalid(file) }
            result[key] = VerifiedFile(resolved: content.resolved, hash: WorkflowText.hash(content.bytes))
        }
        return result
    }

    func source(_ citation: ProjectAudit.Evidence, in checkout: ReviewCheckout) throws -> ProjectAuditSource {
        guard report.evidence.contains(citation) else { throw WorkspaceError.stale }
        let root = try Self.verifiedRoot(checkout)
        defer { close(root) }
        let content = try Self.read(citation.path, under: root, checkoutPath: checkout.path, limit: ReviewPatch.limit)
        guard
            evidence[Data(citation.path.utf8)]
                == VerifiedFile(resolved: content.resolved, hash: WorkflowText.hash(content.bytes)),
            citation.line <= content.lines.count
        else {
            throw WorkspaceError.changed
        }
        let first = max(1, citation.line - 8)
        let last = min(content.lines.count, citation.line + 8)
        return ProjectAuditSource(
            citation: citation, firstLine: first,
            lines: content.lines[(first - 1)..<last].map {
                String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .newlines)
            })
    }

    private static func verifiedRoot(_ checkout: ReviewCheckout) throws -> Int32 {
        let root = open(checkout.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        let expected = checkout.managed?.directory ?? checkout.linked?.directory ?? checkout.repository.directory
        guard root >= 0 else { throw WorkspaceError.stale }
        guard (try? DirectoryID(descriptor: root)) == expected else {
            close(root)
            throw WorkspaceError.stale
        }
        return root
    }

    private static func read(
        _ file: String, under root: Int32, checkoutPath: String,
        limit: Int
    ) throws -> (resolved: Data, bytes: Data, lines: [Data]) {
        guard ProjectAudit.validPath(file) else { throw invalid(file) }
        do {
            let path = try ProjectAuditCheckout.resolved(file, in: checkoutPath)
            let relative = String(decoding: path.utf8.dropFirst(checkoutPath.utf8.count + 1), as: UTF8.self)
            guard ProjectAudit.validPath(relative) else { throw invalid(file) }
            let fd = openat(root, relative, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
            let bytes = try WorkflowDirectory.read(fd, name: "Project Audit evidence", limit: limit)
            return (Data(relative.utf8), bytes, try ReviewPatch.lines(bytes))
        } catch {
            throw invalid(file)
        }
    }

    private static func invalid(_ file: String) -> WorkspaceError {
        WorkspaceError(
            "Could not verify a bounded source location inside the checkout for \(ReviewFile.display(file)).")
    }
}
