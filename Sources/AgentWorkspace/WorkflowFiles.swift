import Darwin
import Foundation

// All managed references are single components relative to an already opened directory.
final class WorkflowDirectory {
    let path: String
    let created: Bool
    private let descriptor: Int32

    private static func requireLeaf(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.utf8.contains(0), !name.utf8.contains(47) else {
            throw WorkflowError("Use a single filename, not a path.")
        }
    }

    init?(name: String, under parent: String, create: Bool) throws {
        try Self.requireLeaf(name)
        let fd = open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw WorkflowError("Cannot open the workflow storage parent.") }
        defer { close(fd) }
        path = parent + "/" + name
        let failure = WorkflowError("Check the ownership, permissions and links at \(path).")
        if create, mkdirat(fd, name, 0o700) == 0 {
            created = true
        } else {
            if create && errno != EEXIST { throw failure }
            created = false
        }
        let folder = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if folder == -1, !create, errno == ENOENT { return nil }
        guard folder >= 0 else { throw failure }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0,
            fstatat(folder, ".git", &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT
        else {
            close(folder)
            throw failure
        }
        descriptor = folder
    }

    deinit { close(descriptor) }

    func child(_ name: String, create: Bool) throws -> WorkflowDirectory? {
        try WorkflowDirectory(name: name, under: path, create: create)
    }

    func names(limit: Int) throws -> [String] {
        let failure = WorkflowError("Cannot list the files at \(path).")
        let copy = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { throw failure }
        guard let directory = fdopendir(copy) else {
            close(copy)
            throw failure
        }
        defer { closedir(directory) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw failure }
                return names.sorted()
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
            guard let name else { throw failure }
            if name == "." || name == ".." { continue }
            guard names.count < limit else { throw WorkflowError("Keep at most \(limit) entries in \(path).") }
            names.append(name)
        }
    }

    func locked<T>(until deadline: DispatchTime? = nil, _ action: () throws -> T) throws -> T {
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            if errno == EWOULDBLOCK, let deadline, DispatchTime.now() < deadline {
                usleep(2_000)
                continue
            }
            throw WorkflowError("Workflow storage is busy. Retry the save.")
        }
        defer { flock(descriptor, LOCK_UN) }
        return try action()
    }

    func read(_ name: String, limit: Int) throws -> Data? {
        try Self.requireLeaf(name)
        let fd = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd == -1 && errno == ENOENT { return nil }
        return try Self.read(fd, name: name, limit: limit)
    }

    func text(_ name: String, limit: Int) throws -> String {
        guard let data = try read(name, limit: limit) else { throw WorkflowError("Missing \(name).") }
        return try Self.decode(data, name: name, limit: limit)
    }

    static func isMarkdownFile(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == "md" && !url.path.utf8.contains(0)
            && !url.pathComponents.contains("..")
    }

    static func importMarkdown(_ url: URL) throws -> String {
        guard isMarkdownFile(url) else { throw WorkflowError("Choose a local Markdown (.md) file.") }
        let limit = WorkflowText.resultLimit
        let data = try readFile(url.path, name: "Markdown file", limit: limit)
        return try decode(data, name: "Markdown file", limit: limit)
    }

    static func readFile(_ path: String, name: String, limit: Int) throws -> Data {
        guard !path.utf8.contains(0) else { throw WorkflowError("Invalid file path.") }
        return try read(open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC), name: name, limit: limit)
    }

    static func read(_ fd: Int32, name: String, limit: Int) throws -> Data {
        let failure = WorkflowError("Cannot read \(name). Check that it is a regular, owned file without links.")
        guard fd >= 0 else { throw failure }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
            info.st_uid == getuid()
        else { throw failure }
        guard info.st_size <= limit else { throw WorkflowError("\(name) exceeds \(limit) bytes.") }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count == info.st_size else { throw failure }
        return bytes
    }

    static func decode(_ data: Data, name: String, limit: Int) throws -> String {
        guard let text = String(data: data, encoding: .utf8) else { throw WorkflowError("Save \(name) as UTF-8.") }
        try WorkflowText.check(text, limit: limit, field: name)
        return text
    }

    func publish(_ data: Data, as name: String, replace: Bool = false) throws -> Bool {
        try Self.requireLeaf(name)
        let temporary = ".write-\(UUID().uuidString)"
        let failure = WorkflowError("Could not save \(name). Check storage space and permissions.")
        let fd = openat(descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { unlinkat(descriptor, temporary, 0) }
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        guard renameatx_np(descriptor, temporary, descriptor, name, replace ? 0 : UInt32(RENAME_EXCL)) == 0 else {
            if !replace && errno == EEXIST { return false }
            throw failure
        }
        return true
    }

    func remove(_ name: String, matching expected: Data) throws {
        guard try read(name, limit: expected.count) == expected, unlinkat(descriptor, name, 0) == 0 else {
            throw WorkflowError.changed
        }
    }
}

extension WorkspaceStore {
    func directory(_ name: String, create: Bool) throws -> WorkflowDirectory? {
        let root = try root as NSString
        let parent = try WorkflowDirectory(
            name: root.lastPathComponent, under: root.deletingLastPathComponent, create: create)
        return try parent?.child(name, create: create)
    }
}

struct WorkflowMarkdown: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    var expanded = true
    var hasOpened = false

    func read() async throws -> [IssueBlock] {
        try await Task.detached { [url] in
            IssueBlock.markdown(try WorkflowDirectory.importMarkdown(url))
        }.value
    }
}

// Only the current attempt's declared filenames can supply drafts. They never supply accepted inputs.
struct WorkflowOutputFiles: Sendable, Equatable {
    let path: String
    let instructions: String
    private(set) var contents: [String: String] = [:]
    private(set) var problems: [String: String] = [:]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.instructions.utf8.elementsEqual(rhs.instructions.utf8) && lhs.problems == rhs.problems
            && lhs.contents.count == rhs.contents.count
            && lhs.contents.allSatisfy { name, value in rhs.contents[name]?.utf8.elementsEqual(value.utf8) == true }
    }

    init(in folder: WorkflowDirectory, names: [String]) throws {
        path = folder.path
        guard !folder.path.contains(where: \.isNewline), !folder.path.contains("`") else {
            throw WorkflowError("The result folder path cannot be included in a Markdown prompt.")
        }
        let destinations = names.map { "- `\(folder.path)/\($0).md`" }.joined(separator: "\n")
        instructions = """
            Save each finished result as UTF-8 Markdown at its exact path below (up to \(WorkflowText.resultLimit / 1024) KiB).
            Any no-edit instruction for this stage applies to the checkout. These reports go outside it.
            \(destinations)
            If you cannot write there, explain why and return the Markdown in your reply.
            """
        for name in names {
            let file = "\(name).md"
            do {
                guard let bytes = try folder.read(file, limit: WorkflowText.resultLimit) else { continue }
                contents[name] = try WorkflowDirectory.decode(bytes, name: file, limit: WorkflowText.resultLimit)
            } catch {
                problems[name] = error.localizedDescription
            }
        }
    }
}

struct WorkflowLibrary: Sendable {
    var folder: URL?
    var definitions: [WorkflowDefinition] = []
    var problems: [String] = []
}

struct WorkflowStore: Sendable {
    let support: WorkspaceStore
    let moveToTrash: @Sendable (URL) throws -> Void

    init(
        support: WorkspaceStore = WorkspaceStore(),
        moveToTrash: @escaping @Sendable (URL) throws -> Void = {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }
    ) {
        self.support = support
        self.moveToTrash = moveToTrash
    }

    func directory(_ name: String, create: Bool) throws -> WorkflowDirectory? {
        try support.directory(name, create: create)
    }

    // Prompts work without a writable library, a YAML definition or a saved run.
    func examples() -> [WorkflowStep: String] {
        let folder = try? directory("Workflows", create: false)
        var prompts: [WorkflowStep: String] = [:]
        for step in WorkflowStep.allCases {
            let file = step.template + ".md"
            if let text = try? folder?.text(file, limit: WorkflowText.sourceLimit) {
                prompts[step] = text
            } else if let url = Assets.bundle.url(
                forResource: step.template, withExtension: "md", subdirectory: "Workflows"),
                let text = try? String(contentsOf: url, encoding: .utf8)
            {
                prompts[step] = text.trimmingCharacters(in: .newlines)
            }
        }
        return prompts
    }

    func library(installMissing: Bool = false) throws -> WorkflowLibrary {
        guard let folder = try directory("Workflows", create: true) else { throw WorkflowError.damaged }
        var result = WorkflowLibrary(folder: URL(fileURLWithPath: folder.path, isDirectory: true))
        if folder.created || installMissing {
            do {
                try installExamples(in: folder)
            } catch {
                result.problems.append("Examples: \(error.localizedDescription) Try Install Missing Examples.")
            }
        }
        let names = try folder.names(limit: 128)
        var found: [String: [WorkflowDefinition]] = [:]
        for name in names where name.hasSuffix(".yaml") || name.hasSuffix(".yml") {
            do {
                guard name.wholeMatch(of: /[a-z][a-z0-9-]{0,47}\.ya?ml/) != nil else {
                    throw WorkflowError("Use a lowercase filename such as my-workflow.yaml.")
                }
                let definition = try WorkflowDefinition(
                    source: name, yaml: folder.text(name, limit: WorkflowText.sourceLimit)
                ) { prompt in
                    guard names.contains(prompt) else { throw WorkflowError("Missing \(prompt). Check letter case.") }
                    return try folder.text(prompt, limit: WorkflowText.sourceLimit)
                }
                found[definition.id, default: []].append(definition)
            } catch {
                result.problems.append("\(name): \(error.localizedDescription)")
            }
        }
        for (id, matches) in found {
            if matches.count == 1 {
                result.definitions.append(matches[0])
            } else {
                result.problems.append(
                    "Duplicate workflow ID \(id) in \(matches.map(\.source).joined(separator: ", ")).")
            }
        }
        result.definitions.sort { $0.id < $1.id }
        return result
    }

    private func installExamples(in folder: WorkflowDirectory) throws {
        guard let examples = Assets.bundle.url(forResource: "Workflows", withExtension: nil) else {
            throw LaunchError.resources
        }
        guard
            let bundle = try WorkflowDirectory(
                name: examples.lastPathComponent, under: physicalPath(examples.deletingLastPathComponent().path),
                create: false)
        else { throw LaunchError.resources }
        for name in try bundle.names(limit: 128) where name.hasSuffix(".yaml") || name.hasSuffix(".md") {
            guard let data = try bundle.read(name, limit: WorkflowText.sourceLimit) else { throw LaunchError.resources }
            _ = try folder.publish(data, as: name)
        }
    }
}
