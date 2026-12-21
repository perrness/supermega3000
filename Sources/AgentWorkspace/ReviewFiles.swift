import CryptoKit
import Darwin
import Foundation

struct ReviewBlob: Codable, Equatable, Sendable {
    let mode: String
    let oid: String

    var isRegular: Bool { mode == "100644" || mode == "100755" }

    static func parse(mode: Substring, oid: Substring) throws -> ReviewBlob? {
        guard oid.wholeMatch(of: /[0-9a-f]{40}(?:[0-9a-f]{24})?/) != nil else { throw WorkspaceError.uncertain }
        if mode == "000000", oid.allSatisfy({ $0 == "0" }) { return nil }
        guard ["100644", "100755", "120000", "160000"].contains(mode), oid.contains(where: { $0 != "0" }) else {
            throw WorkspaceError.uncertain
        }
        return ReviewBlob(mode: String(mode), oid: String(oid))
    }
}

enum ReviewLineEndings: String, Codable, Sendable {
    case raw, text, automatic

    private static let crlf = Data([13, 10])

    static func attributes(_ data: Data) throws -> [Data: Self] {
        var result: [Data: Self] = [:]
        for entry in try ReviewFile.records(data) {
            guard let tab = entry.firstIndex(of: 9), tab + 1 < entry.endIndex else {
                throw WorkspaceError.uncertain
            }
            let path = entry[(tab + 1)...]
            switch String(decoding: entry[..<tab], as: UTF8.self) {
            case "text", "text eol=lf", "text eol=crlf": result[path] = .text
            case "text=auto", "text=auto eol=lf", "text=auto eol=crlf": result[path] = .automatic
            default: break
            }
        }
        return result
    }

    func workingBytes(_ bytes: Data, index: Data? = nil) -> Data {
        guard self != .raw, let first = bytes.range(of: Self.crlf) else { return bytes }
        if self == .automatic {
            // A normalized auto candidate can match only an LF index blob. For an edited file,
            // inspect the index side too so a legacy CRLF blob or binary file keeps raw bytes.
            guard Self.isOrdinaryText(bytes, allowCRLF: true),
                index.map({ Self.isOrdinaryText($0, allowCRLF: false) }) ?? true
            else { return bytes }
        }
        var normalized = bytes
        let start = bytes.distance(from: bytes.startIndex, to: first.lowerBound)
        let length = normalized.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            var end = start
            for offset in start..<buffer.count {
                if buffer[offset] == 13, offset + 1 < buffer.count, buffer[offset + 1] == 10 { continue }
                buffer[end] = buffer[offset]
                end += 1
            }
            return end
        }
        normalized.removeLast(normalized.count - length)
        return normalized
    }

    private static func isOrdinaryText(_ bytes: Data, allowCRLF: Bool) -> Bool {
        guard let text = String(data: bytes, encoding: .utf8),
            (try? WorkflowText.check(text, limit: bytes.count, field: "File", allowEmpty: true)) != nil
        else { return false }
        return !bytes.indices.contains { index in
            bytes[index] == 13 && (!allowCRLF || index + 1 == bytes.endIndex || bytes[index + 1] != 10)
        }
    }
}

struct ReviewFile: Identifiable, Sendable {
    struct Stats: Equatable, Sendable {
        let added: Int
        let removed: Int
    }

    enum Group: String, Codable, CaseIterable, Sendable {
        case unstaged = "Unstaged"
        case staged = "Staged"
        case untracked = "Untracked"
        case committed = "Branch commits"
        case workingTree = "Branch and working tree"
        case omitted = "Not compared"

        var explanation: String {
            switch self {
            case .unstaged: "Index to working tree · git diff"
            case .staged: "HEAD to index · git diff --cached"
            case .untracked: "New files outside the index"
            case .committed: "Merge base to HEAD"
            case .workingTree: "Merge base to current working tree"
            case .omitted: "Entries that could not be compared"
            }
        }

        var before: String { self == .staged ? "HEAD" : "index" }
        var after: String { self == .staged ? "index" : "working tree" }
    }

    // The same path can have two different patches, and Swift String equality folds Unicode.
    struct Key: Codable, Hashable, Sendable {
        let group: Group
        let path: Data
    }

    var key: Key { Key(group: group, path: Data(name.utf8)) }

    func matches(_ other: Self) -> Bool {
        key == other.key && before == other.before && after == other.after && problem == other.problem
            && lineEndings == other.lineEndings && branch == other.branch && disk == other.disk
            && change == other.change && oldName.map { Data($0.utf8) } == other.oldName.map { Data($0.utf8) }
    }

    let id = UUID()
    let group: Group
    let change: String
    let name: String
    var oldName: String?
    var before: ReviewBlob?
    var after: ReviewBlob?
    var problem: String?
    var stats: Stats?
    var lineEndings: ReviewLineEndings = .raw
    var branch: ReviewBranch?
    var disk: DiskSide?

    struct DiskSide: Codable, Equatable, Sendable {
        let version: ReviewBlob?
        let normalizeCRLF: Bool
        var verifyRenameSource = false
    }

    var beforeReference: String { branch.map { "commit " + $0.mergeBase } ?? group.before }
    var afterReference: String {
        branch.map { $0.includeWorkingTree ? "working tree" : "commit " + $0.head } ?? group.after
    }

    var special: String? {
        let modes = [before?.mode, after?.mode]
        if modes.contains("160000") { return "Submodule reference. Contents not inspected." }
        if modes.contains("120000") { return "Symbolic link. Target not opened; text preview omitted." }
        return nil
    }

    var label: String {
        (oldName.map { Self.display($0) + " → " } ?? "") + Self.display(name)
    }

    static func display(_ name: String) -> String {
        var result = ""
        for c in name.unicodeScalars {
            switch c.value {
            case 9: result += "\\t"
            case 10: result += "\\n"
            case 13: result += "\\r"
            case 92: result += "\\\\"
            case 0...31, 127...159, 0x200B...0x200F, 0x2028...0x202E, 0x2066...0x2069:
                result += "\\u{\(String(c.value, radix: 16))}"
            default: result.unicodeScalars.append(c)
            }
        }
        return result
    }

    static func records(_ data: Data) throws -> [Data] {
        if data.isEmpty { return [] }
        let fields = data.dropLast().split(separator: 0, maxSplits: 16_384, omittingEmptySubsequences: false)
        guard data.last == 0, fields.count <= 16_384, !fields.contains(where: \.isEmpty) else {
            throw WorkspaceError("Incomplete or too large Git listing (16,384 fields). Narrow the checkout.")
        }
        return fields
    }

    static func path(_ bytes: Data) throws -> String {
        guard let name = String(data: bytes, encoding: .utf8), !name.isEmpty,
            bytes.split(separator: 47, omittingEmptySubsequences: false).allSatisfy({
                !$0.isEmpty && ![".", "..", ".git"].contains(String(decoding: $0, as: UTF8.self).lowercased())
            })
        else { throw WorkspaceError("Incomplete review: unsupported path or filename encoding.") }
        return name
    }

    static func changes(_ data: Data, group: Group) throws -> [ReviewFile] {
        var fields = try records(data).makeIterator()
        var result: [ReviewFile] = []
        var statsIndex = 0
        while let raw = fields.next() {
            // --raw --numstat -z emits all raw entries, then statistics in the same order.
            // A rename has an empty path field followed by two separate NUL-terminated names.
            if raw.first != 58 {
                let parts = raw.split(separator: 9, maxSplits: 2, omittingEmptySubsequences: false)
                guard parts.count == 3, statsIndex < result.count else { throw WorkspaceError.uncertain }
                let file = result[statsIndex]
                if let old = file.oldName {
                    guard parts[2].isEmpty, fields.next() == Data(old.utf8), fields.next() == Data(file.name.utf8)
                    else { throw WorkspaceError.uncertain }
                } else if !parts[2].elementsEqual(file.name.utf8) {
                    throw WorkspaceError.uncertain
                }
                if parts[0] != Data("-".utf8) || parts[1] != Data("-".utf8) {
                    guard let added = UInt32(String(decoding: parts[0], as: UTF8.self)),
                        let removed = UInt32(String(decoding: parts[1], as: UTF8.self))
                    else { throw WorkspaceError.uncertain }
                    result[statsIndex].stats = Stats(added: Int(added), removed: Int(removed))
                }
                statsIndex += 1
                continue
            }
            let header = String(decoding: raw.dropFirst(), as: UTF8.self).split(separator: " ")
            guard statsIndex == 0, header.count == 5, let first = fields.next() else { throw WorkspaceError.uncertain }
            let before = try ReviewBlob.parse(mode: header[0], oid: header[2])
            let after = try ReviewBlob.parse(mode: header[1], oid: header[3])
            let code = header[4]
            var name = try path(first)
            var oldName: String?
            let change: String
            switch code {
            case "A": change = "Added"
            case "D": change = "Deleted"
            case "M": change = "Modified"
            case "T": change = "Type changed"
            case "U": change = "Conflict"
            default:
                guard code.wholeMatch(of: /R[0-9]{1,3}/) != nil, let second = fields.next() else {
                    throw WorkspaceError.uncertain
                }
                oldName = name
                name = try path(second)
                change = "Renamed"
            }
            result.append(
                ReviewFile(
                    group: group, change: change, name: name, oldName: oldName, before: before, after: after,
                    problem: code == "U" ? "Unresolved conflict. No single staged version." : nil))
        }
        guard statsIndex == result.count else { throw WorkspaceError.uncertain }
        return result
    }
}

struct ReviewDisk {
    let version: ReviewBlob?
    let bytes: Data
    private static let missing = ReviewDisk(version: nil, bytes: Data())

    static func read(_ name: String, under path: String, limit: Int, hashLength: Int = 64) throws -> ReviewDisk {
        let filename = name as NSString
        let directory = filename.deletingLastPathComponent
        let leaf = filename.lastPathComponent
        let parent = open(
            directory.isEmpty ? path : path + "/" + directory, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        if parent < 0 && errno == ENOENT { return missing }
        guard parent >= 0 else { throw WorkspaceError.stale }
        defer { close(parent) }
        var info = stat()
        if fstatat(parent, leaf, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return missing }
            throw WorkspaceError.stale
        }
        let bytes: Data
        let mode: String
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            guard info.st_size <= limit else { throw ReviewPatch.tooLarge }
            let fd = openat(parent, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            bytes = try WorkflowDirectory.read(fd, name: "Working file", limit: Int(info.st_size))
            mode = info.st_mode & S_IXUSR == 0 ? "100644" : "100755"
        case S_IFLNK:
            var link = [CChar](repeating: 0, count: 4096)
            let count = readlinkat(parent, leaf, &link, link.count)
            guard count >= 0, count < link.count, count <= limit else { throw WorkspaceError.stale }
            bytes = Data(bytes: link, count: count)
            mode = "120000"
        default: throw WorkspaceError.stale
        }
        return ReviewDisk(version: ReviewBlob(mode: mode, oid: blobID(bytes, hashLength: hashLength)), bytes: bytes)
    }

    // Match the repository's blob ID only for comparison. The review fingerprint uses SHA-256.
    static func blobID(_ bytes: Data, hashLength: Int) -> String {
        let blob = Data("blob \(bytes.count)\0".utf8) + bytes
        return hashLength == 40
            ? Insecure.SHA1.hash(data: blob).map { String(format: "%02x", $0) }.joined()
            : WorkflowText.hash(blob)
    }

    static func scan(
        path: String, index: Data, attributes: [Data: ReviewLineEndings], intent: Data, others: Data,
        files: inout [ReviewFile], capturing: Set<Data> = [], includeWorkingPaths: Bool = false, hashLength: Int? = nil,
        indexBytes: ((ReviewBlob) throws -> Data)? = nil
    ) throws -> (digest: String, captured: [Data: ReviewBlob], workingPaths: Set<Data>) {
        var captured: [Data: ReviewBlob] = [:]
        var workingPaths: Set<Data> = []
        var budget = 128 * 1024 * 1024
        var digest = SHA256()
        var pending = Set(try ReviewFile.records(intent))
        let conflicts = Set(files.filter { $0.group == .staged && $0.problem != nil }.map { Data($0.name.utf8) })
        func fingerprintPath(_ path: Data) {
            var length = UInt32(path.count).bigEndian
            withUnsafeBytes(of: &length) { digest.update(bufferPointer: $0) }
            digest.update(data: path)
        }
        func compare(_ name: String, with before: ReviewBlob?, untracked: Bool, lineEndings: ReviewLineEndings = .raw)
            throws
        {
            let key = Data(name.utf8)
            fingerprintPath(key)
            var observed: ReviewDisk?
            defer {
                if let observed {
                    digest.update(data: Data([1]))
                    digest.update(data: Data((observed.version?.mode ?? "000000").utf8))
                    digest.update(data: Data(SHA256.hash(data: observed.bytes)))
                } else {
                    digest.update(data: Data([0]))
                }
            }
            do {
                let length = hashLength ?? before?.oid.count ?? 64
                let disk = try read(name, under: path, limit: min(budget, 16 * 1024 * 1024), hashLength: length)
                guard disk.version != nil || before != nil else { throw WorkspaceError.changed }
                observed = disk
                if includeWorkingPaths, disk.version?.isRegular == true { workingPaths.insert(key) }
                if capturing.contains(key) { captured[key] = disk.version }
                budget -= disk.bytes.count
                guard before != disk.version else { return }
                let effectiveEndings = disk.version?.isRegular == true ? lineEndings : .raw
                if let before, before.mode == disk.version?.mode {
                    let comparison = effectiveEndings.workingBytes(disk.bytes)
                    if comparison.count != disk.bytes.count,
                        before.oid == blobID(comparison, hashLength: before.oid.count)
                    {
                        return
                    }
                }
                let change: String
                if untracked {
                    change = "Untracked"
                } else if before == nil {
                    change = "Intent to add"
                } else {
                    change = disk.version == nil ? "Deleted" : "Modified"
                }
                var stats: ReviewFile.Stats?
                if before == nil, disk.version?.mode != "120000", !disk.bytes.contains(0) {
                    let count = disk.bytes.count { $0 == 10 } + (disk.bytes.isEmpty || disk.bytes.last == 10 ? 0 : 1)
                    stats = ReviewFile.Stats(added: count, removed: 0)
                }
                var file = ReviewFile(
                    group: untracked ? .untracked : .unstaged, change: change, name: name,
                    before: before, after: disk.version, stats: stats, lineEndings: effectiveEndings)
                if let indexBytes {
                    var normalized = disk.bytes
                    if effectiveEndings == .automatic, let before {
                        if effectiveEndings.workingBytes(disk.bytes) != disk.bytes {
                            normalized = try effectiveEndings.workingBytes(disk.bytes, index: indexBytes(before))
                        }
                    } else {
                        normalized = effectiveEndings.workingBytes(disk.bytes)
                    }
                    let normalize = normalized != disk.bytes
                    if normalize, let version = disk.version {
                        file.after = ReviewBlob(mode: version.mode, oid: blobID(normalized, hashLength: length))
                    }
                    file.disk = ReviewFile.DiskSide(version: disk.version, normalizeCRLF: normalize)
                }
                files.append(file)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                observed = nil
                files.append(
                    ReviewFile(
                        group: untracked ? .untracked : .omitted, change: "Not read", name: name,
                        problem: "Unsafe, missing, special or oversized entry. Limits: 16 MiB per file, 128 MiB total.")
                )
            }
        }

        for entry in try ReviewFile.records(index) {
            try Task.checkCancellation()
            guard let tab = entry.firstIndex(of: 9) else { throw WorkspaceError.uncertain }
            let fields = String(decoding: entry[..<tab], as: UTF8.self).split(separator: " ")
            let bytes = entry[(tab + 1)...]
            let name = try ReviewFile.path(bytes)
            guard fields.count == 4, let blob = try ReviewBlob.parse(mode: fields[1], oid: fields[2]) else {
                throw WorkspaceError.uncertain
            }
            if fields[3] != "0" {
                guard conflicts.contains(bytes) else { throw WorkspaceError.uncertain }
                fingerprintPath(bytes)
                digest.update(data: Data([2]))
            } else if fields[0] != "H" || blob.mode == "160000" {
                fingerprintPath(bytes)
                digest.update(data: Data([3]))
                files.append(
                    ReviewFile(
                        group: .omitted, change: "Not compared", name: name, before: blob,
                        problem: blob.mode == "160000"
                            ? "Submodule working tree not inspected."
                            : "Hidden index flags. Disk comparison unavailable."))
            } else {
                try compare(
                    name, with: pending.remove(bytes) == nil ? blob : nil, untracked: false,
                    lineEndings: blob.isRegular ? attributes[bytes, default: .raw] : .raw)
            }
        }
        guard pending.isEmpty else { throw WorkspaceError.changed }
        for bytes in try ReviewFile.records(others) {
            try Task.checkCancellation()
            if bytes.last == 47 {
                fingerprintPath(bytes)
                digest.update(data: Data([4]))
                files.append(
                    ReviewFile(
                        group: .untracked, change: "Directory", name: try ReviewFile.path(bytes.dropLast()),
                        problem: "Nested checkout or collapsed directory. Contents not inspected."))
            } else {
                try compare(try ReviewFile.path(bytes), with: nil, untracked: true)
            }
        }
        return (digest.finalize().map { String(format: "%02x", $0) }.joined(), captured, workingPaths)
    }
}
