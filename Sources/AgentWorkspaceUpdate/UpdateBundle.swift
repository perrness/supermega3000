import Darwin
import Foundation

package struct UpdateBundle {
    package struct Identity: Equatable {
        package let device: Int32
        package let inode: UInt64

        package init(device: Int32, inode: UInt64) {
            self.device = device
            self.inode = inode
        }
    }

    package static func destination(_ bundle: URL) throws -> Identity {
        guard bundle.lastPathComponent == UpdateRelease.bundleName,
            bundle.standardizedFileURL.path == bundle.resolvingSymlinksInPath().path,
            access(bundle.deletingLastPathComponent().path, W_OK | X_OK) == 0
        else { throw UpdateVerificationError.destination }
        var info = stat()
        guard lstat(bundle.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
            throw UpdateVerificationError.destination
        }
        return Identity(device: info.st_dev, inode: info.st_ino)
    }

    package static func version(at bundle: URL) throws -> ReleaseVersion {
        let infoURL = bundle.appending(path: "Contents/Info.plist")
        let executable = bundle.appending(path: "Contents/MacOS/\(UpdateRelease.executableName)")
        let installer = bundle.appending(path: "Contents/MacOS/\(UpdateRelease.installerName)")
        guard bundle.lastPathComponent == UpdateRelease.bundleName,
            isPhysicalFile(infoURL), isPhysicalFile(executable), isPhysicalFile(installer),
            FileManager.default.isExecutableFile(atPath: executable.path),
            FileManager.default.isExecutableFile(atPath: installer.path),
            let data = try? readFile(infoURL, limit: 256 * 1024),
            let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let version = UpdateRelease.version(in: info)
        else { throw UpdateVerificationError.bundle }
        return version
    }

    package static func verifyCode(at bundle: URL) throws {
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", bundle.path])
    }

    package static func extract(_ archive: URL, into directory: URL) throws -> URL {
        try run("/usr/bin/ditto", ["-x", "-k", archive.path, directory.path], timeout: 90)
        let items = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        guard items.count == 1, let bundle = items.first, (try? destination(bundle)) != nil else {
            throw UpdateVerificationError.archive
        }
        return bundle
    }

    package static func privateDirectory(in parent: URL, prefix: String) throws -> URL {
        var template = Array(parent.appending(path: prefix + ".XXXXXX").path.utf8CString)
        let path = template.withUnsafeMutableBufferPointer { buffer -> String? in
            guard let created = mkdtemp(buffer.baseAddress!) else { return nil }
            return String(cString: created)
        }
        guard let path else { throw UpdateVerificationError.destination }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    package static func readFile(_ url: URL, limit: Int) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw UpdateVerificationError.archive }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_size > 0, info.st_size <= limit,
            let data = try handle.read(upToCount: limit + 1), data.count == info.st_size
        else { throw UpdateVerificationError.archive }
        return data
    }

    private static func isPhysicalFile(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
            && url.standardizedFileURL.path == url.resolvingSymlinksInPath().path
    }

    private static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 20) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin"]
        guard let result = try? CommandOutput(process, timeout: timeout, limit: 64 * 1024), result.status == 0 else {
            throw UpdateVerificationError.bundle
        }
    }
}

extension UpdateBundle {
    package static let downloadPrefix = "agent-workspace-download"
    package static let replacementPrefix = ".agent-workspace-update"

    package static func privateDirectoryIdentity(_ url: URL, in parent: URL, prefix: String) -> Identity? {
        let name = url.lastPathComponent
        let suffix = name.dropFirst(prefix.count + 1)
        guard name.hasPrefix(prefix + "."), suffix.utf8.count == 6,
            suffix.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }),
            url.deletingLastPathComponent().resolvingSymlinksInPath().path == parent.resolvingSymlinksInPath().path
        else { return nil }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            info.st_mode & 0o777 == 0o700, info.st_uid == getuid()
        else { return nil }
        return Identity(device: info.st_dev, inode: info.st_ino)
    }

    package static func exchange(_ first: URL, _ second: URL) throws {
        guard renameatx_np(AT_FDCWD, first.path, AT_FDCWD, second.path, UInt32(RENAME_SWAP)) == 0 else {
            throw UpdateVerificationError.destination
        }
    }

    package static func acknowledgeLaunch(bundle: URL, directoryName: String) {
        guard !directoryName.contains("/") else { return }
        let parent = bundle.deletingLastPathComponent()
        let directory = parent.appending(path: directoryName, directoryHint: .isDirectory)
        guard privateDirectoryIdentity(directory, in: parent, prefix: replacementPrefix) != nil else { return }
        try? Data(String(getpid()).utf8).write(to: directory.appending(path: "launched"), options: [.atomic])
    }
}
