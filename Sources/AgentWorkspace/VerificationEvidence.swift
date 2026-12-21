import Darwin
import Foundation

struct VerificationEvidenceRoot: Equatable, Sendable {
    let path: String
    let identity: DirectoryID
    private let checkout: LibraryCheckout
    private let relativePath: String

    init(checkout: ReviewCheckout, relative: String) throws {
        let base = LibraryCheckout(checkout)
        let components = VerificationRecipe.parts(relative)
        guard VerificationRecipe.relative(relative), !components.isEmpty,
            !components.contains(where: { $0.lowercased() == ".git" }), LibraryCatalog.verifies(base)
        else { throw WorkflowError("Choose an existing evidence subfolder inside the checkout.") }
        let relative = components.joined(separator: "/")
        let fd = try Self.openFolder(checkout: base, relative: relative)
        defer { close(fd) }
        self.checkout = base
        relativePath = relative
        path = base.path + "/" + relative
        identity = try DirectoryID(descriptor: fd)
    }

    fileprivate func access<T>(_ action: (Int32) throws -> T) throws -> T {
        let fd = try Self.openFolder(checkout: checkout, relative: relativePath)
        defer { close(fd) }
        guard try DirectoryID(descriptor: fd) == identity else {
            throw WorkflowError("The selected evidence folder changed.")
        }
        return try action(fd)
    }

    private static func openFolder(checkout: LibraryCheckout, relative: String) throws -> Int32 {
        let failure = WorkflowError("The selected evidence folder is unavailable or uses a symbolic link.")
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        let base = open(checkout.path, flags)
        guard base >= 0 else { throw failure }
        defer { close(base) }
        guard try DirectoryID(descriptor: base) == checkout.directory else { throw failure }
        let fd = openat(base, relative, flags)
        guard fd >= 0 else { throw failure }
        return fd
    }

}

struct VerificationRevisionCheck: Sendable {
    let revision: String?
    let snapshot: VerificationRun.Snapshot?
    let repository: GitHubRepository?
    let checkedAt: Date

    @concurrent static func read(_ checkout: ReviewCheckout, git: ReviewGit, includeInputs: Bool) async -> Self {
        let origin = try? git.git.githubRepository(in: checkout.repository)
        let snapshot = includeInputs ? try? git.read(checkout) : nil
        let target = snapshot?.target ?? (try? git.inspect(checkout))
        let confirmed = try? git.git.githubRepository(in: checkout.repository)
        return Self(
            revision: target.flatMap { $0.unborn ? nil : $0.head },
            snapshot: includeInputs ? VerificationRun.Snapshot(snapshot) : nil,
            repository: origin == confirmed ? origin : nil, checkedAt: Date())
    }
}

struct VerificationEvidenceFile: Identifiable, Sendable {
    let name: String
    let data: Data
    let importedAt: Date
    let junit: VerificationJUnit?
    let id = UUID()

    static let sizeLimit = 32 * 1024 * 1024

    init(importing url: URL) throws {
        guard url.isFileURL, !url.path.utf8.contains(0), !url.pathComponents.contains("..") else {
            throw WorkflowError("Choose a local evidence file.")
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let bytes = try WorkflowDirectory.readFile(url.path, name: "evidence file", limit: Self.sizeLimit)
        name = url.lastPathComponent
        data = bytes
        importedAt = Date()
        junit = name.lowercased().hasSuffix(".xml") ? try? VerificationJUnit(bytes) : nil
    }

    var isJUnit: Bool { name.lowercased().hasSuffix(".xml") }
}

struct VerificationEvidence: Sendable {
    struct Report: Identifiable, Sendable {
        let id: String  // Relative path within the invocation's pinned root.
        let parsed: VerificationJUnit
        let bytes: Data
    }

    let reports: [Report]
    let issues: [String]
    let ambiguous: Set<VerificationJUnit.Test.Identity>

    // Older reports remain visible as diagnostics while fresh captured cases keep their provenance.
    let caseCaptureComplete: Bool

    var uncertain: Bool { !issues.isEmpty || !ambiguous.isEmpty }

    struct Inventory {
        fileprivate var entries: [String: Entry] = [:]
        fileprivate var unreadable: Set<String> = []
        fileprivate(set) var partial = false
    }

    fileprivate struct Entry {
        let stamp: Stamp
        let digest: String
        let bytes: Data?
    }

    fileprivate struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modified: timespec
        let changed: timespec

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modified = info.st_mtimespec
            changed = info.st_ctimespec
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.size == rhs.size
                && lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec
                && lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
        }
    }

    static let runByteLimit = 8 * 1024 * 1024

    static func inventory(_ root: VerificationEvidenceRoot, capture: Bool) -> Inventory {
        var inventory = Inventory()
        var entries = 0
        var reports = 0
        var bytes = 0
        var limitExceeded = false
        func scan(_ fd: Int32, prefix: String, depth: Int) {
            guard depth <= 8, let directory = fdopendir(fd) else {
                close(fd)
                inventory.partial = true
                return
            }
            defer { closedir(directory) }
            while !limitExceeded {
                errno = 0
                guard let entry = readdir(directory) else {
                    if errno != 0 { inventory.partial = true }
                    return
                }
                let name = withUnsafeBytes(of: entry.pointee.d_name) {
                    String(bytes: $0.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
                }
                if name == "." || name == ".." { continue }
                guard entries < 512 else {
                    limitExceeded = true
                    inventory.partial = true
                    return
                }
                entries += 1
                guard let name else {
                    inventory.partial = true
                    continue
                }
                if name.lowercased() == ".git" { continue }
                let path = prefix + name
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    inventory.partial = true
                    continue
                }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                    guard child >= 0 else {
                        inventory.partial = true
                        continue
                    }
                    scan(child, prefix: path + "/", depth: depth + 1)
                case S_IFLNK:
                    inventory.partial = true
                    if name.lowercased().hasSuffix(".xml") { inventory.unreadable.insert(path) }
                default:
                    guard name.lowercased().hasSuffix(".xml") else { continue }
                    guard reports < 32 else {
                        limitExceeded = true
                        inventory.partial = true
                        return
                    }
                    reports += 1
                    let stamp = Stamp(info)
                    guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == getuid(),
                        info.st_size <= VerificationJUnit.byteLimit, info.st_size >= 0
                    else {
                        inventory.unreadable.insert(path)
                        continue
                    }
                    guard bytes + Int(info.st_size) <= runByteLimit,
                        let data = try? readReport(fd, name: name, stamp: stamp)
                    else {
                        inventory.unreadable.insert(path)
                        continue
                    }
                    bytes += data.count
                    inventory.entries[path] = Entry(
                        stamp: stamp, digest: WorkflowText.hash(data),
                        bytes: capture ? data : nil)
                }
            }
        }
        do {
            try root.access { fd in
                let copy = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                guard copy >= 0 else { throw WorkspaceError.stale }
                scan(copy, prefix: "", depth: 0)
            }
        } catch {
            inventory.partial = true
        }
        return inventory
    }

    private static func readReport(_ folder: Int32, name: String, stamp: Stamp) throws -> Data {
        let fd = openat(folder, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw WorkspaceError.stale }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
            info.st_uid == getuid(), Stamp(info) == stamp
        else { throw WorkspaceError.stale }
        let data = try file.read(upToCount: VerificationJUnit.byteLimit + 1) ?? Data()
        guard data.count == stamp.size, fstat(fd, &info) == 0, info.st_nlink == 1, Stamp(info) == stamp,
            fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0, Stamp(info) == stamp
        else { throw WorkspaceError.stale }
        return data
    }

    init(
        before: Inventory, after: Inventory, invocation: VerificationRun.Invocation, cancelled: Bool,
        remainingBytes: inout Int, remainingTests: inout Int
    ) {
        var reports: [Report] = []
        var issues: [String] = []
        var identities: Set<VerificationJUnit.Test.Identity> = []
        var ambiguous: Set<VerificationJUnit.Test.Identity> = []
        var foundFailure = false
        var oldReports = 0
        if before.partial || after.partial { issues.append("The evidence folder inventory was incomplete.") }
        if cancelled || invocation.exitCode == nil { issues.append("Command completion is uncertain.") }
        if !before.unreadable.isEmpty || !after.unreadable.isEmpty {
            issues.append("Some reports were unsafe, unreadable or exceeded capture limits.")
        }
        for path in before.entries.keys.sorted() where after.entries[path] == nil {
            issues.append("\(path) · Report disappeared")
        }
        let previousDigests = Set(before.entries.values.map(\.digest))
        for path in after.entries.keys.sorted() {
            guard let entry = after.entries[path], let data = entry.bytes else { continue }
            let modified = Date(
                timeIntervalSince1970: Double(entry.stamp.modified.tv_sec)
                    + Double(entry.stamp.modified.tv_nsec) / 1_000_000_000)
            guard !previousDigests.contains(entry.digest), before.entries[path]?.stamp != entry.stamp,
                !before.unreadable.contains(path),
                modified >= invocation.startedAt, modified <= invocation.endedAt
            else {
                issues.append("\(path) · Old or unchanged report")
                oldReports += 1
                continue
            }
            guard data.count <= remainingBytes, remainingTests > 0 else {
                issues.append("The run exceeded evidence capture limits.")
                break
            }
            remainingBytes -= data.count
            guard let parsed = try? VerificationJUnit(data) else {
                issues.append("\(path) · Malformed or unsupported JUnit report")
                continue
            }
            let tests = parsed.suites.flatMap(\.tests)
            guard tests.count <= remainingTests else {
                issues.append("The run exceeded evidence capture limits.")
                break
            }
            remainingTests -= tests.count
            if parsed.incomplete { issues.append("\(path) · Empty or incomplete report") }
            for test in tests {
                if !identities.insert(test.identity).inserted { ambiguous.insert(test.identity) }
                foundFailure = foundFailure || [.failed, .error].contains(test.outcome)
            }
            reports.append(.init(id: path, parsed: parsed, bytes: data))
        }
        if reports.isEmpty { issues.append("No fresh JUnit reports were captured.") }
        if let code = invocation.exitCode, code != 0, !foundFailure {
            issues.append("The command failed without a reported test failure or error.")
        }
        if invocation.exitCode == 0, foundFailure {
            issues.append("JUnit reported a failure or error despite the command exiting 0.")
        }
        caseCaptureComplete = issues.count == oldReports
        if !ambiguous.isEmpty { issues.append("Some test identifiers occur more than once in this invocation.") }
        self.reports = reports
        self.issues = issues
        self.ambiguous = ambiguous
    }
}

struct VerificationImports {
    enum Slot { case single, before, after }

    private(set) var single: VerificationEvidenceFile?
    private(set) var before: VerificationEvidenceFile?
    private(set) var after: VerificationEvidenceFile?

    var byteCount: Int { [single, before, after].compactMap { $0?.data.count }.reduce(0, +) }

    mutating func set(_ file: VerificationEvidenceFile, slot: Slot) {
        switch slot {
        case .single: single = file
        case .before: before = file
        case .after: after = file
        }
    }
}

extension VerificationRun {
    var evidenceSummary: String {
        var lines = [
            "Verification run \(id)", summary, attempts,
            "Start revision \(start.revision ?? "unknown")", "End revision \(end.revision ?? "unknown")",
        ]
        for (index, invocation) in invocations.enumerated() {
            let evidence = invocation.evidence
            let tests = evidence?.reports.flatMap { $0.parsed.suites.flatMap(\.tests) } ?? []
            let counts = [VerificationJUnit.Outcome.passed, .failed, .error, .skipped, .unknown].map { outcome in
                "\(outcome.rawValue) \(tests.count { $0.outcome == outcome })"
            }.joined(separator: ", ")
            let status = evidence?.uncertain == false ? "JUnit reported" : "JUnit uncertain"
            lines.append("Check \(index + 1) · \(status) · \(counts)")
        }
        return lines.joined(separator: "\n")
    }
}
