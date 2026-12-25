import Darwin
import Foundation

enum LibraryGroup: String, CaseIterable, Sendable {
    case notes = "Project notes"
    case skills = "Skills"
    case agents = "Subagents"
    case instructions = "Instructions"

    var symbol: String {
        switch self {
        case .notes: "note.text"
        case .skills: "book"
        case .agents: "person.crop.rectangle"
        case .instructions: "list.bullet.rectangle"
        }
    }
}

enum LibraryProvider: String, Codable, Sendable {
    case shared = "Shared"
    case codex = "Codex"
    case copilot = "Copilot"
    case project = "Project"

    func serves(_ client: Program) -> Bool {
        switch client {
        case .codex: self == .codex || self == .shared
        case .copilot: self == .copilot || self == .shared
        case .shell: false
        }
    }
}

struct LibraryCheckout: Codable, Hashable, Sendable {
    let repository: LocalRepository
    let path: String
    let directory: DirectoryID
    let admin: DirectoryID?

    init(_ checkout: ReviewCheckout) {
        repository = checkout.repository
        path = checkout.path
        directory = checkout.managed?.directory ?? checkout.linked?.directory ?? checkout.repository.directory
        admin = checkout.managed?.admin ?? checkout.linked?.admin
    }
}

enum LibraryScope: Hashable, Sendable {
    case personal
    case checkout(LibraryCheckout)

    var title: String {
        switch self {
        case .personal: "Personal"
        case .checkout: "Project"
        }
    }
}

struct LibraryEntry: Identifiable, Equatable, Sendable {
    struct ID: Hashable, Sendable {
        let scope: LibraryScope
        let path: String
    }

    struct Link: Equatable, Sendable {
        let path: String
        let target: String
        let revision: Revision
    }

    struct Revision: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanos: Int
        let changedSeconds: Int
        let changedNanos: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanos = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
        }
    }

    let id: ID
    let group: LibraryGroup
    let provider: LibraryProvider
    let relativePath: String
    let title: String
    let declaredSkillName: String?
    let skillDescription: String?
    let parentSkill: ID?
    let revision: Revision
    fileprivate let readPath: String
    fileprivate let installLink: Link?

    var isSkill: Bool { group == .skills && parentSkill == nil }
    var sourcePath: String { readPath }
    var source: String {
        provider == .project ? id.scope.title : "\(id.scope.title) · \(provider.rawValue)"
    }
    var isTOML: Bool { id.path.lowercased().hasSuffix(".toml") }

    func matches(_ query: String) -> Bool {
        let searchable = "\(title) \(source) \(relativePath) \(group.rawValue) \(skillDescription ?? "") \(sourcePath)"
        return query.split(whereSeparator: \.isWhitespace).allSatisfy {
            searchable.localizedStandardContains(String($0))
        }
    }
}

struct LibrarySnapshot: Equatable, Sendable {
    var entries: [LibraryEntry] = []
    var warnings: [String] = []
    var collisions: [LibraryEntry.ID: [Program]] = [:]

    init(entries: [LibraryEntry] = [], warnings: [String] = []) {
        self.entries = entries
        self.warnings = warnings
        let skills = Dictionary(grouping: entries.filter(\.isSkill), by: { $0.title.lowercased() })
        for definitions in skills.values where definitions.count > 1 {
            for client in [Program.codex, .copilot] {
                let competing = definitions.filter { $0.provider.serves(client) }
                if competing.count > 1 {
                    for entry in competing { collisions[entry.id, default: []].append(client) }
                }
            }
        }
    }
}

protocol LibraryReading: Sendable {
    func scan(checkout: LibraryCheckout?) -> LibrarySnapshot
    func read(_ entry: LibraryEntry) throws -> String
    func readMarkdown(_ url: URL) throws -> String
}

struct LibraryCatalog: LibraryReading {
    let home: String
    let codexHome: String
    let copilotHome: String

    init(
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.home = home
        codexHome = Self.absolute(environment["CODEX_HOME"]) ?? home + "/.codex"
        copilotHome = Self.absolute(environment["COPILOT_HOME"]) ?? home + "/.copilot"
    }

    func scan(checkout: LibraryCheckout?) -> LibrarySnapshot {
        var scan = Scan(checkout: checkout)
        scan.skills(home, at: ".agents/skills", .personal, .shared)
        scan.agents(home, at: ".agents/agents", .personal, .shared)
        scan.agents(home, at: ".agents/subagents", .personal, .shared)
        scan.skills(codexHome, at: "skills", .personal, .codex)
        scan.skills(codexHome, at: "skills/.system", .personal, .codex)
        scan.agents(codexHome, at: "agents", .personal, .codex)
        scan.instructions(codexHome, paths: ["AGENTS.md", "AGENTS.override.md"], .personal, .codex)
        scan.skills(copilotHome, at: "skills", .personal, .copilot)
        scan.agents(copilotHome, at: "agents", .personal, .copilot)
        scan.instructions(copilotHome, paths: ["copilot-instructions.md"], .personal, .copilot)
        scan.notes(copilotHome, at: "instructions", .personal, .copilot, group: .instructions)
        if let checkout {
            guard let root = Self.openCheckout(checkout) else {
                scan.warn(checkout.path, "the saved checkout moved, disappeared or was replaced")
                return scan.snapshot
            }
            scan.checkoutRoot = root
            let path = checkout.path
            let scope = LibraryScope.checkout(checkout)
            scan.skills(path, at: ".agents/skills", scope, .shared)
            scan.agents(path, at: ".agents/agents", scope, .shared)
            scan.agents(path, at: ".agents/subagents", scope, .shared)
            scan.skills(path, at: ".codex/skills", scope, .codex)
            scan.agents(path, at: ".codex/agents", scope, .codex)
            for folder in [".github", ".copilot"] {
                scan.skills(path, at: folder + "/skills", scope, .copilot)
                scan.agents(path, at: folder + "/agents", scope, .copilot)
                scan.instructions(path, paths: [folder + "/copilot-instructions.md"], scope, .copilot)
                scan.notes(path, at: folder + "/instructions", scope, .copilot, group: .instructions)
            }
            scan.instructions(path, paths: ["AGENTS.md", "AGENTS.override.md"], scope, .shared)
            for folder in [
                ".agent", ".agents", "docs/plans", "docs/superpowers", "plans",
                ".codex/plans", ".copilot/plans", ".github/plans",
            ] {
                scan.notes(path, at: folder, scope, .project, group: .notes)
            }
            for folder in [".codex", ".copilot", ".github"] {
                for name in ["plan.md", "investigation.md", "design.md"] {
                    scan.direct(path, at: folder + "/" + name, scope, .project, group: .notes)
                }
            }
        }
        return scan.snapshot
    }

    func read(_ entry: LibraryEntry) throws -> String {
        if case .checkout(let checkout) = entry.id.scope {
            guard let root = Self.openCheckout(checkout) else { throw WorkspaceError.stale }
            let parts = Self.components(entry.relativePath)
            guard let name = parts.last, let parent = root.descendant(parts.dropLast()) else {
                throw WorkflowError("Cannot open the document folder.")
            }
            let limit = WorkflowText.resultLimit
            let bytes = try parent.read(name, limit: limit)
            return try WorkflowDirectory.decode(bytes, name: name, limit: limit)
        }
        if let link = entry.installLink, Self.target(of: link.path) != link.target {
            throw WorkflowError("The installation link changed. Refresh the Library and reopen the file.")
        }
        return try Self.read(entry.readPath, name: (entry.id.path as NSString).lastPathComponent)
    }

    func readMarkdown(_ url: URL) throws -> String {
        try WorkflowDirectory.importMarkdown(url)
    }

    static func verifies(_ checkout: LibraryCheckout) -> Bool {
        openCheckout(checkout) != nil
    }

    static func verifiesSkillRevision(_ entry: LibraryEntry) -> Bool {
        verifiedSkillFolder(entry) != nil
    }

    static func verificationFeatureMap(_ entry: LibraryEntry) throws -> (path: String, data: Data)? {
        guard let folder = verifiedSkillFolder(entry) else { throw WorkspaceError.stale }
        guard folder.info("features.json") != nil else { return nil }
        let data = try folder.read("features.json", limit: WorkflowText.resultLimit)
        guard verifiedSkillFolder(entry)?.identity == folder.identity else { throw WorkspaceError.stale }
        let path = (entry.sourcePath as NSString).deletingLastPathComponent + "/features.json"
        return (path, data)
    }

    // Copies a skill for an agent run. Unlike a Library scan, this fails on anything it can't represent exactly.
    static func snapshot(_ entry: LibraryEntry) throws -> SkillSnapshot {
        guard let folder = verifiedSkillFolder(entry) else { throw WorkspaceError.stale }
        var files: [SkillSnapshot.File] = []
        var bytes = 0
        var budget = 512
        func collect(_ directory: Directory, _ prefix: String, depth: Int) throws {
            for name in try directory.names(budget: &budget, strict: true) where name != "__pycache__" {
                let path = prefix + name
                guard let info = directory.info(name) else { throw WorkspaceError.stale }
                if info.st_mode & S_IFMT == S_IFDIR {
                    guard depth < 8, let child = Directory(at: directory, name: name) else {
                        throw WorkflowError("Could not open \(path) in the skill.")
                    }
                    try collect(child, path + "/", depth: depth + 1)
                    continue
                }
                guard files.count < 64 else { throw WorkflowError("A skill can have up to 64 files in an agent run.") }
                let data = try directory.read(name, limit: 256 * 1024)
                bytes += data.count
                guard bytes <= 1024 * 1024 else {
                    throw WorkflowError("A skill can have up to 1 MiB of files in an agent run.")
                }
                files.append(.init(path: path, data: data))
            }
        }
        try collect(folder, "", depth: 0)
        guard verifiedSkillFolder(entry)?.identity == folder.identity else { throw WorkspaceError.stale }
        return try SkillSnapshot(name: entry.title, source: entry.sourcePath, files: files)
    }

    private static func verifiedSkillFolder(_ entry: LibraryEntry) -> Directory? {
        guard entry.isSkill else { return nil }
        let folder: Directory?
        switch entry.id.scope {
        case .checkout(let checkout):
            folder = openCheckout(checkout)?.descendant(components(entry.relativePath).dropLast())
        case .personal:
            if let link = entry.installLink {
                let parent = Directory(path: (link.path as NSString).deletingLastPathComponent)
                let name = (link.path as NSString).lastPathComponent
                guard let info = parent?.info(name), info.st_mode & S_IFMT == S_IFLNK,
                    LibraryEntry.Revision(info) == link.revision,
                    target(of: link.path)?.utf8.elementsEqual(link.target.utf8) == true
                else { return nil }
            }
            folder = Directory(path: (entry.readPath as NSString).deletingLastPathComponent)
        }
        guard let folder, let info = folder.info("SKILL.md"), info.st_mode & S_IFMT == S_IFREG,
            info.st_nlink == 1, info.st_uid == getuid(), LibraryEntry.Revision(info) == entry.revision
        else { return nil }
        return folder
    }

    static func verifiesTrustedSource(_ checkout: LibraryCheckout) -> Bool {
        openCheckout(checkout, asTrustedSource: true) != nil
    }

    static func trustedSource(at url: URL) throws -> LibraryCheckout {
        let failure = WorkflowError("Choose the root of a local Git checkout directly, without links.")
        guard url.isFileURL, absolute(url.path) == url.path, let active = Directory(path: url.path) else {
            throw failure
        }
        let repository: LocalRepository
        var linked: LinkedReviewCheckout?
        if Directory(at: active, name: ".git") != nil {
            repository = try LocalRepository(path: url.path)
        } else {
            let prefix = "gitdir: "
            guard let pointer = active.metadata(".git"), pointer.hasPrefix(prefix) else { throw failure }
            let admin = (String(pointer.dropFirst(prefix.count)) as NSString).deletingLastPathComponent
            let suffix = "/.git/worktrees"
            guard admin.hasSuffix(suffix) else { throw failure }
            repository = try LocalRepository(path: String(admin.dropLast(suffix.count)))
            linked = try ReviewGit().linkedIdentity(at: url.path, repository: repository).0
        }
        let source = LibraryCheckout(
            ReviewCheckout(
                task: WorkspaceTask(repository: repository), repository: repository, managed: nil, linked: linked))
        guard verifiesTrustedSource(source) else { throw failure }
        return source
    }

    private static func read(_ path: String, name: String) throws -> String {
        let limit = WorkflowText.resultLimit
        let bytes = try WorkflowDirectory.readFile(path, name: name, limit: limit)
        return try WorkflowDirectory.decode(bytes, name: name, limit: limit)
    }

    private static func openCheckout(_ checkout: LibraryCheckout, asTrustedSource: Bool = false) -> Directory? {
        let repository = checkout.repository
        guard absolute(repository.path) == repository.path, absolute(checkout.path) == checkout.path,
            let root = Directory(path: repository.path), root.matches(repository.directory),
            let git = Directory(at: root, name: ".git"), git.matches(repository.gitDirectory)
        else { return nil }
        if asTrustedSource, git.info("commondir") != nil || git.metadata("HEAD")?.isEmpty != false {
            return nil
        }

        guard let expectedAdmin = checkout.admin else {
            return checkout.path == repository.path && checkout.directory == repository.directory ? root : nil
        }
        guard let active = Directory(path: checkout.path), active.matches(checkout.directory),
            let pointer = active.metadata(".git")
        else { return nil }

        let prefix = "gitdir: " + repository.path + "/.git/worktrees/"
        guard pointer.utf8.starts(with: prefix.utf8) else { return nil }
        let name = String(decoding: pointer.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
        guard let worktrees = Directory(at: git, name: "worktrees"),
            worktrees.identity?.device == repository.gitDirectory.device,
            let admin = Directory(at: worktrees, name: name), admin.matches(expectedAdmin),
            admin.metadata("commondir") == "../..",
            let backlink = admin.metadata("gitdir"), backlink.utf8.elementsEqual((checkout.path + "/.git").utf8),
            !asTrustedSource || admin.metadata("HEAD")?.isEmpty == false
        else { return nil }
        return active
    }

    private static func absolute(_ path: String?) -> String? {
        guard let path, path.utf8.first == 47 else { return nil }
        let parts = components(path)
        guard parts.allSatisfy(isComponent) else { return nil }
        return "/" + parts.joined(separator: "/")
    }

    // A following combining mark can make a slash part of one Swift Character.
    private static func components(_ path: String) -> [String] {
        path.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func isComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(0) && !name.utf8.contains(47)
    }

    // Resolve one personal installation link. Descendants and the resulting
    // absolute path still pass through the ordinary no-follow operations.
    private static func target(of path: String) -> String? {
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard isComponent(name), let folder = Directory(path: parent) else { return nil }
        var bytes = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = readlinkat(folder.fd, name, &bytes, bytes.count)
        guard count > 0, count < bytes.count,
            let link = String(bytes: bytes.prefix(count).map({ UInt8(bitPattern: $0) }), encoding: .utf8)
        else { return nil }
        // Preserve .. until the kernel can check preceding components for links.
        return link.utf8.first == 47 ? link : parent + "/" + link
    }

    private final class Directory {
        let fd: Int32

        private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC

        private init?(fd: Int32) {
            guard fd >= 0 else { return nil }
            self.fd = fd
        }

        convenience init?(path: String) {
            guard path.utf8.first == 47, !path.utf8.contains(0) else { return nil }
            self.init(fd: open(path, Self.directoryFlags))
        }

        convenience init?(at parent: Directory, name: String) {
            guard isComponent(name) else { return nil }
            self.init(fd: openat(parent.fd, name, Self.directoryFlags))
        }

        deinit { close(fd) }

        var identity: DirectoryID? { try? DirectoryID(descriptor: fd) }

        func matches(_ identity: DirectoryID) -> Bool { self.identity == identity }

        func hasAncestor(in identities: Set<DirectoryID>, within levels: Int) -> Bool {
            var current = self
            for _ in 0..<levels {
                guard let identity = current.identity else { return false }
                if identities.contains(identity) { return true }
                guard let parent = Directory(fd: openat(current.fd, "..", Self.directoryFlags)),
                    parent.identity != identity
                else { return false }
                current = parent
            }
            return false
        }

        func descendant(_ parts: ArraySlice<String>) -> Directory? {
            var current = self
            for part in parts {
                guard let child = Directory(at: current, name: part) else { return nil }
                current = child
            }
            return current
        }

        func info(_ name: String) -> stat? {
            var info = stat()
            guard isComponent(name), fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
            return info
        }

        func read(_ name: String, limit: Int) throws -> Data {
            guard isComponent(name) else { throw WorkspaceError.stale }
            let file = openat(fd, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
            return try WorkflowDirectory.read(file, name: name, limit: limit)
        }

        func metadata(_ name: String) -> String? {
            guard let data = try? read(name, limit: 4096), data.last == 10,
                let text = String(data: data.dropLast(), encoding: .utf8),
                !text.contains(where: \.isNewline), !text.utf8.contains(0)
            else { return nil }
            return text
        }

        // Leaves out hidden files. Other names that can't be shown are also left out, or fail when strict.
        func names(budget: inout Int, strict: Bool = false) throws -> [String] {
            let copy = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard copy >= 0 else { throw WorkflowError("could not list folder") }
            guard let stream = fdopendir(copy) else {
                close(copy)
                throw WorkflowError("could not list folder")
            }
            defer { closedir(stream) }
            var names: [String] = []
            var count = 0
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    guard errno == 0 else { throw WorkflowError("could not list folder") }
                    return names.sorted()
                }
                let length = Int(entry.pointee.d_namlen)
                let name = withUnsafeBytes(of: entry.pointee.d_name) {
                    String(bytes: $0.prefix(length), encoding: .utf8)
                }
                if name == "." || name == ".." { continue }
                guard budget > 0, count < 512 else { throw WorkflowError("folder scan limit reached") }
                budget -= 1
                count += 1
                if let name, name.utf8.first != 46,
                    (try? WorkflowText.check(name, limit: Int(NAME_MAX), field: "Filename")) != nil,
                    !strict || !name.contains(where: \.isNewline)
                {
                    names.append(name)
                } else if strict, entry.pointee.d_name.0 != 46 {
                    throw WorkflowError("A filename in the skill contains unsupported characters.")
                }
            }
        }
    }

    private struct Scan {
        private static let skippedFolders: Set<String> = [
            "node_modules", "vendor", "build", "dist", "target", "Pods", "venv", "__pycache__",
        ]
        private static let definitions: Set<String> = [
            "skills", "agents", "subagents", "instructions", "plugins", "hooks", "commands",
        ]

        let checkout: LibraryCheckout?
        var checkoutRoot: Directory?
        private var budget = 12_000
        private var entries: [LibraryEntry.ID: LibraryEntry] = [:]
        private var warnings: Set<String> = []

        init(checkout: LibraryCheckout?) { self.checkout = checkout }

        var snapshot: LibrarySnapshot {
            LibrarySnapshot(
                entries: entries.values.sorted(by: { sortKey($0) < sortKey($1) }),
                warnings: warnings.sorted())
        }

        private func sortKey(_ entry: LibraryEntry) -> (String, Int, String, String) {
            (entry.parentSkill?.path ?? entry.id.path, entry.parentSkill == nil ? 0 : 1, entry.id.path, entry.source)
        }

        private mutating func folder(_ path: String) -> Directory? {
            let directory = Directory(path: path)
            if directory == nil && errno != ENOENT && errno != ENOTDIR && errno != ELOOP {
                warn(path, "could not open folder")
            }
            return directory
        }

        private mutating func folder(_ root: String, at relative: String, _ scope: LibraryScope) -> Directory? {
            let path = relative.isEmpty ? root : root + "/" + relative
            if scope == .personal {
                // A configured profile inside the checkout inherits checkout rules.
                // Fold case and Unicode to account for aliases on case-insensitive volumes.
                guard let checkout else { return folder(path) }
                let checkoutPath = checkout.path.precomposedStringWithCanonicalMapping.lowercased()
                let profilePath = path.precomposedStringWithCanonicalMapping.lowercased()
                let prefix = checkoutPath == "/" ? "/" : checkoutPath + "/"
                guard profilePath != checkoutPath, !profilePath.utf8.starts(with: prefix.utf8),
                    let directory = folder(path)
                else { return nil }
                // APFS also exposes the data volume under a second path. Check ancestry
                // of the opened profile, including the directory now at a stale checkout path.
                let current = Directory(path: checkout.path)?.identity
                let identities = Set([checkout.directory, current].compactMap { $0 })
                let levels = components(path).count + 1
                return directory.hasAncestor(in: identities, within: levels) ? nil : directory
            }
            guard let directory = checkoutRoot?.descendant(components(relative)[...]) else {
                if errno != ENOENT && errno != ENOTDIR && errno != ELOOP {
                    warn(path, "could not open folder")
                }
                return nil
            }
            return directory
        }

        mutating func warn(_ path: String, _ message: String) {
            if warnings.count < 12 { warnings.insert("\(path): \(message)") }
        }

        private mutating func names(_ folder: Directory, path: String) -> [String] {
            do { return try folder.names(budget: &budget) } catch {
                warn(path, error.localizedDescription)
                return []
            }
        }

        private mutating func add(
            _ root: String, _ relative: String, _ scope: LibraryScope, _ provider: LibraryProvider,
            group: LibraryGroup, info: stat, title: String? = nil, parentSkill: LibraryEntry.ID? = nil,
            readPath: String? = nil, installLink: LibraryEntry.Link? = nil,
            declaredSkillName: String? = nil, skillDescription: String? = nil
        ) {
            guard info.st_mode & S_IFMT == S_IFREG else { return }
            let path = root + "/" + relative
            let id = LibraryEntry.ID(scope: scope, path: path)
            guard entries[id] == nil else { return }
            let name = (relative as NSString).lastPathComponent
            let display =
                name.lowercased().hasSuffix(".agent.md")
                ? String(name.dropLast(9))
                : (name as NSString).deletingPathExtension
            entries[id] = LibraryEntry(
                id: id, group: group, provider: provider, relativePath: relative,
                title: title ?? display, declaredSkillName: declaredSkillName, skillDescription: skillDescription,
                parentSkill: parentSkill, revision: LibraryEntry.Revision(info),
                readPath: readPath ?? path, installLink: installLink)
        }

        mutating func direct(
            _ root: String, at relative: String, _ scope: LibraryScope, _ provider: LibraryProvider, group: LibraryGroup
        ) {
            let name = (relative as NSString).lastPathComponent
            guard let parent = folder(root, at: (relative as NSString).deletingLastPathComponent, scope),
                let info = parent.info(name)
            else { return }
            add(root, relative, scope, provider, group: group, info: info, title: group == .instructions ? name : nil)
        }

        mutating func instructions(_ root: String, paths: [String], _ scope: LibraryScope, _ provider: LibraryProvider)
        {
            for relative in paths { direct(root, at: relative, scope, provider, group: .instructions) }
        }

        mutating func skills(_ root: String, at relative: String, _ scope: LibraryScope, _ provider: LibraryProvider) {
            let path = root + "/" + relative
            guard let directory = folder(root, at: relative, scope) else { return }
            for name in names(directory, path: path) {
                let installed = path + "/" + name
                guard let installation = directory.info(name) else { continue }
                let kind = installation.st_mode & S_IFMT
                guard kind == S_IFDIR || kind == S_IFLNK else { continue }
                let readPath: String
                let link: LibraryEntry.Link?
                let skill: Directory?
                if kind == S_IFLNK {
                    guard scope == .personal else {
                        warn(installed, "project skill links are not followed")
                        continue
                    }
                    guard let target = LibraryCatalog.target(of: installed), let targetFolder = folder(target) else {
                        warn(installed, "broken or inaccessible skill installation link")
                        continue
                    }
                    readPath = target
                    link = .init(path: installed, target: target, revision: LibraryEntry.Revision(installation))
                    skill = targetFolder
                } else {
                    readPath = installed
                    link = nil
                    skill = Directory(at: directory, name: name)
                }
                guard let skill, let info = skill.info("SKILL.md"), info.st_mode & S_IFMT == S_IFREG else {
                    warn(installed, "SKILL.md is missing or is not a regular file")
                    continue
                }
                let metadata: LibrarySkillMetadata?
                do {
                    let limit = WorkflowText.resultLimit
                    let bytes = try skill.read("SKILL.md", limit: limit)
                    metadata = LibrarySkillMetadata(try WorkflowDirectory.decode(bytes, name: "SKILL.md", limit: limit))
                } catch {
                    warn(installed, error.localizedDescription)
                    metadata = nil
                }
                let base = relative + "/" + name
                let skillFile = base + "/SKILL.md"
                add(
                    root, skillFile, scope, provider, group: .skills, info: info, title: metadata?.name ?? name,
                    readPath: readPath + "/SKILL.md", installLink: link, declaredSkillName: metadata?.name,
                    skillDescription: metadata?.description)
                let id = LibraryEntry.ID(scope: scope, path: root + "/" + skillFile)
                walk(
                    skill, root: root, relative: base, readPath: readPath, scope: scope,
                    provider: provider, group: .skills, parentSkill: id, installLink: link)
            }
        }

        mutating func agents(_ root: String, at relative: String, _ scope: LibraryScope, _ provider: LibraryProvider) {
            let path = root + "/" + relative
            guard let directory = folder(root, at: relative, scope) else { return }
            walk(
                directory, root: root, relative: relative, readPath: path, scope: scope, provider: provider,
                group: .agents)
        }

        mutating func notes(
            _ root: String, at relative: String, _ scope: LibraryScope, _ provider: LibraryProvider, group: LibraryGroup
        ) {
            let path = root + "/" + relative
            guard let directory = folder(root, at: relative, scope) else { return }
            walk(
                directory, root: root, relative: relative, readPath: path, scope: scope, provider: provider,
                group: group)
        }

        private mutating func walk(
            _ directory: Directory, root: String, relative: String, readPath: String, scope: LibraryScope,
            provider: LibraryProvider, group: LibraryGroup, parentSkill: LibraryEntry.ID? = nil,
            installLink: LibraryEntry.Link? = nil, depth: Int = 0
        ) {
            for name in names(directory, path: root + "/" + relative) {
                guard let info = directory.info(name) else { continue }
                let kind = info.st_mode & S_IFMT
                let file = relative + "/" + name
                let actual = readPath + "/" + name
                if kind == S_IFDIR {
                    guard group != .agents || provider != .codex, !Self.skippedFolders.contains(name),
                        group != .notes || !Self.definitions.contains(name)
                    else { continue }
                    guard depth < 8 else {
                        warn(root + "/" + relative, "folder depth limit reached")
                        continue
                    }
                    guard let child = Directory(at: directory, name: name) else {
                        warn(root + "/" + file, "could not open folder")
                        continue
                    }
                    walk(
                        child, root: root, relative: file, readPath: actual, scope: scope, provider: provider,
                        group: group, parentSkill: parentSkill, installLink: installLink, depth: depth + 1)
                } else if Self.includes(name, group: group, provider: provider) {
                    if kind == S_IFLNK, group == .agents, scope == .personal, provider == .copilot, depth == 0,
                        name.lowercased().hasSuffix(".agent.md"), let target = LibraryCatalog.target(of: actual),
                        target.lowercased().hasSuffix(".md"),
                        let parent = Directory(path: (target as NSString).deletingLastPathComponent),
                        let targetInfo = parent.info((target as NSString).lastPathComponent)
                    {
                        add(
                            root, file, scope, provider, group: group, info: targetInfo, readPath: target,
                            installLink: .init(path: actual, target: target, revision: LibraryEntry.Revision(info)))
                    } else {
                        add(
                            root, file, scope, provider, group: group, info: info, parentSkill: parentSkill,
                            readPath: actual, installLink: installLink)
                    }
                }
            }
        }

        private static func includes(_ name: String, group: LibraryGroup, provider: LibraryProvider) -> Bool {
            let lower = name.lowercased()
            switch group {
            case .skills: return lower.hasSuffix(".md") && lower != "skill.md"
            case .agents:
                return (provider != .copilot && lower.hasSuffix(".toml"))
                    || (provider != .codex && lower.hasSuffix(".md"))
            case .instructions: return lower.hasSuffix(".instructions.md")
            case .notes:
                return lower.hasSuffix(".md") && !lower.hasSuffix(".agent.md")
                    && !lower.hasSuffix(".instructions.md")
                    && !["skill.md", "agents.md", "agents.override.md", "copilot-instructions.md"].contains(lower)
            }
        }
    }
}

private struct LibrarySkillMetadata {
    let name: String?
    let description: String?

    init?(_ text: String) {
        // Read only simple top-level fields. Treat other front matter as document text.
        let lines = text.prefix(8192).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(where: { $0 == "---" || $0 == "..." }),
            lines[...end].reduce(0, { $0 + $1.utf8.count + 1 }) <= 8192
        else { return nil }

        func field(_ key: String, limit: Int) -> String? {
            let prefix = key + ":"
            let indices = lines.indices.dropFirst().prefix(end - 1).filter { lines[$0].hasPrefix(prefix) }
            guard let index = indices.first, indices.count == 1,
                var value = Self.scalarWithoutComment(lines[index].dropFirst(prefix.count))
            else { return nil }
            if [">", ">-", ">+", "|", "|-", "|+"].contains(value) {
                value = lines[(index + 1)..<end].prefix { $0.isEmpty || $0.first?.isWhitespace == true }
                    .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
            } else if value.hasPrefix("'"), value.hasSuffix("'"), value.count >= 2 {
                value = String(value.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
            } else if value.hasPrefix("\"") {
                guard let quoted = try? JSONDecoder().decode(String.self, from: Data(value.utf8)) else { return nil }
                value = quoted
            } else {
                guard value.first.map({ !"!&*[{".contains($0) }) ?? false else { return nil }
            }
            let compact = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !compact.isEmpty, (try? WorkflowText.check(compact, limit: limit, field: key)) != nil else {
                return nil
            }
            return compact
        }

        let candidate = field("name", limit: 128)
        name = candidate?.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9_-]*/) == nil ? nil : candidate
        description = field("description", limit: 2048)
    }

    private static func scalarWithoutComment(_ raw: Substring) -> String? {
        let value = raw.trimmingCharacters(in: .whitespaces)
        if value.first == "\"" || value.first == "'" {
            guard let quoted = value.prefixMatch(of: /"(?:\\.|[^"\\])*"|'(?:''|[^'])*'/) else { return nil }
            let remainder = value[quoted.range.upperBound...]
            guard
                remainder.isEmpty
                    || (remainder.first?.isWhitespace == true && remainder.drop(while: \.isWhitespace).first == "#")
            else { return nil }
            return String(quoted.output)
        }
        let comment = value.indices.first {
            value[$0] == "#" && ($0 == value.startIndex || value[value.index(before: $0)].isWhitespace)
        }
        return value[..<(comment ?? value.endIndex)].trimmingCharacters(in: .whitespaces)
    }
}
