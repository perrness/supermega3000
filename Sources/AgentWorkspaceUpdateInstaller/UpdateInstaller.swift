import AgentWorkspaceUpdate
import AppKit
import Darwin
import MachO

@main
enum UpdateInstaller {
    @MainActor
    static func main() async {
        let arguments = CommandLine.arguments
        guard arguments.count == 7, let parent = pid_t(arguments[1]), parent > 1,
            let current = ReleaseVersion(arguments[2]), let expected = ReleaseVersion(arguments[3]), expected > current,
            let device = Int32(arguments[4]), let inode = UInt64(arguments[5]),
            let destination = enclosingBundle()
        else { return }

        let download = URL(fileURLWithPath: arguments[6], isDirectory: true)
        guard waitForExit(parent) else { return }

        let temporary = FileManager.default.temporaryDirectory
        let downloadIdentity = UpdateBundle.privateDirectoryIdentity(download, in: temporary,
            prefix: UpdateBundle.downloadPrefix)
        defer {
            if let downloadIdentity, UpdateBundle.privateDirectoryIdentity(download, in: temporary,
                prefix: UpdateBundle.downloadPrefix) == downloadIdentity
            {
                try? FileManager.default.removeItem(at: download)
            }
        }

        let parentDirectory = destination.deletingLastPathComponent()
        let lock = open(parentDirectory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard lock >= 0 else {
            showRecovery(nil)
            return
        }
        defer { close(lock) }
        // Serialize installers for the same destination directory.
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return }

        let identity = UpdateBundle.Identity(device: device, inode: inode)
        do {
            guard downloadIdentity != nil else { throw UpdateVerificationError.archive }
            try await install(download: download, destination: destination, identity: identity,
                current: current, expected: expected)
        } catch let error as RecoveryRequired {
            showRecovery(error.directory)
        } catch {
            guard (try? verifyDestination(destination, identity: identity, version: current)) != nil,
                (try? UpdateBundle.verifyCode(at: destination)) != nil,
                running(at: destination).isEmpty
            else {
                showRecovery(nil)
                return
            }
            if case .launched = await launch(destination, arguments: ["--agent-workspace-update-failed"]) { return }
            showRecovery(nil)
        }
    }

    private static func enclosingBundle() -> URL? {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buffer, &size) == 0,
            let path = buffer.withUnsafeBufferPointer({ String(validatingCString: $0.baseAddress!) })
        else { return nil }
        let executable = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let macOS = executable.deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        let bundle = contents.deletingLastPathComponent()
        guard executable.lastPathComponent == UpdateRelease.installerName, macOS.lastPathComponent == "MacOS",
            contents.lastPathComponent == "Contents", bundle.lastPathComponent == UpdateRelease.bundleName
        else { return nil }
        return bundle
    }

    private static func waitForExit(_ parent: pid_t) -> Bool {
        // A child that starts after its parent has exited is already reparented.
        guard getppid() == parent else { return getppid() == 1 }
        let queue = kqueue()
        guard queue >= 0 else { return false }
        defer { close(queue) }
        var event = kevent(ident: UInt(parent), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
            fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
        guard kevent(queue, &event, 1, nil, 0, nil) == 0 else { return errno == ESRCH && getppid() != parent }
        if getppid() != parent { return true }
        var timeout = timespec(tv_sec: 60, tv_nsec: 0)
        return kevent(queue, nil, 0, &event, 1, &timeout) == 1 && event.fflags & UInt32(NOTE_EXIT) != 0
    }

    private struct RecoveryRequired: Error {
        let directory: URL
    }

    @MainActor
    private static func install(
        download: URL, destination: URL, identity: UpdateBundle.Identity,
        current: ReleaseVersion, expected: ReleaseVersion
    ) async throws {
        try verifyDestination(destination, identity: identity, version: current)
        try UpdateBundle.verifyCode(at: destination)
        let archive = try UpdateBundle.readFile(download.appending(path: expected.archiveName),
            limit: UpdateRelease.archiveLimit)
        let signature = try UpdateBundle.readFile(download.appending(path: expected.signatureName),
            limit: UpdateRelease.signatureLimit)
        try UpdateRelease.verify(archive: archive, signature: signature)

        let stage = try UpdateBundle.privateDirectory(in: destination.deletingLastPathComponent(),
            prefix: UpdateBundle.replacementPrefix)
        var preserveStage = false
        defer { if !preserveStage { try? FileManager.default.removeItem(at: stage) } }

        let zip = stage.appending(path: expected.archiveName)
        try archive.write(to: zip, options: [.atomic])
        let extracted = stage.appending(path: "extracted", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: false)
        let replacement = try UpdateBundle.extract(zip, into: extracted)
        guard try UpdateBundle.version(at: replacement) == expected else { throw UpdateVerificationError.bundle }
        try UpdateBundle.verifyCode(at: replacement)
        let replacementIdentity = try UpdateBundle.destination(replacement)
        try verifyDestination(destination, identity: identity, version: current)
        guard running(at: destination).isEmpty else { throw UpdateVerificationError.destination }
        try UpdateBundle.exchange(destination, replacement)
        // The extraction directory now holds the previous app. Keep it until the new app acknowledges launch.
        preserveStage = true
        let result = await launch(destination, arguments: ["--agent-workspace-update-ack", stage.lastPathComponent])
        switch result {
        case .launched(let application):
            if await acknowledged(application, in: stage) {
                preserveStage = false
                return
            }
            // A running app with no acknowledgement may already own user work.
            guard application.isTerminated else { throw RecoveryRequired(directory: extracted) }
        case .failed:
            break
        case .timedOut:
            // Launch Services can still open this path after our wait ended.
            throw RecoveryRequired(directory: extracted)
        }
        do {
            try verifyDestination(destination, identity: replacementIdentity, version: expected)
            try verifyDestination(replacement, identity: identity, version: current)
            guard running(at: destination).isEmpty else { throw UpdateVerificationError.destination }
            try UpdateBundle.exchange(destination, replacement)
        } catch {
            throw RecoveryRequired(directory: extracted)
        }
        preserveStage = false
        throw UpdateVerificationError.bundle
    }

    private static func verifyDestination(_ bundle: URL, identity: UpdateBundle.Identity, version: ReleaseVersion) throws {
        guard try UpdateBundle.destination(bundle) == identity, try UpdateBundle.version(at: bundle) == version else {
            throw UpdateVerificationError.destination
        }
    }

    @MainActor
    private static func running(at bundle: URL) -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            !$0.isTerminated && $0.bundleURL?.resolvingSymlinksInPath().path == bundle.path
        }
    }

    @MainActor
    private static func launch(_ bundle: URL, arguments: [String]) async -> LaunchResult {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = arguments
        configuration.createsNewApplicationInstance = true
        let request = LaunchRequest()
        NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { application, _ in
            request.finish(application.map(LaunchResult.launched) ?? .failed)
        }
        return await request.result()
    }

    @MainActor
    private static func acknowledged(_ application: NSRunningApplication, in directory: URL) async -> Bool {
        let expected = Data(String(application.processIdentifier).utf8)
        for _ in 0..<120 {
            if application.isTerminated { return false }
            if (try? UpdateBundle.readFile(directory.appending(path: "launched"), limit: 32)) == expected { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    @MainActor
    private static func showRecovery(_ directory: URL?) {
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.activate()
        let alert = NSAlert()
        alert.messageText = "Agent Workspace could not restart"
        alert.informativeText = directory.map {
            "Your previous app is still in \($0.path). Quit Agent Workspace, then restore it with Finder."
        } ?? "Open Agent Workspace again in Finder. If it still cannot open, reinstall the release you were using."
        if let directory {
            alert.addButton(withTitle: "Show Previous App")
            alert.addButton(withTitle: "Close")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.activateFileViewerSelecting([directory.appending(path: UpdateRelease.bundleName)])
            }
        } else {
            alert.runModal()
        }
    }
}

// The system open request may outlive the wait. Keep its completion from
// resuming a caller twice, and resolve the wait even without a callback.
private enum LaunchResult: Sendable {
    case launched(NSRunningApplication), failed, timedOut
}

private final class LaunchRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<LaunchResult, Never>?
    private var completion: LaunchResult?
    private var timeout: Task<Void, Never>?

    func finish(_ result: LaunchResult) {
        lock.lock()
        defer { lock.unlock() }
        guard completion == nil else { return }
        completion = result
        timeout?.cancel()
        continuation?.resume(returning: result)
        continuation = nil
    }

    func result() async -> LaunchResult {
        await withCheckedContinuation { continuation in
            lock.lock()
            defer { lock.unlock() }
            if let completion {
                continuation.resume(returning: completion)
            } else {
                self.continuation = continuation
                timeout = Task {
                    do { try await Task.sleep(for: .seconds(20)) }
                    catch { return }
                    finish(.timedOut)
                }
            }
        }
    }
}
