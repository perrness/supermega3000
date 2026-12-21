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
        guard await ParentExit.wait(for: parent) else { return }

        let temporary = FileManager.default.temporaryDirectory
        let downloadIdentity = UpdateBundle.privateDirectoryIdentity(
            download, in: temporary,
            prefix: UpdateBundle.downloadPrefix)
        defer {
            if let downloadIdentity,
                UpdateBundle.privateDirectoryIdentity(
                    download, in: temporary,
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

        let progress = InstallationPanel(bundle: destination, version: expected)
        let identity = UpdateBundle.Identity(device: device, inode: inode)
        do {
            guard downloadIdentity != nil else { throw UpdateVerificationError.archive }
            try await install(
                download: download, destination: destination, identity: identity,
                current: current, expected: expected, progress: progress)
            progress.dismiss()
        } catch let error as RecoveryRequired {
            progress.dismiss()
            showRecovery(error.directory)
        } catch {
            progress.dismiss()
            guard (try? await verifyInstalledApp(destination, identity: identity, version: current)) != nil,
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

    private struct RecoveryRequired: Error {
        let directory: URL
    }

    @MainActor
    private static func install(
        download: URL, destination: URL, identity: UpdateBundle.Identity,
        current: ReleaseVersion, expected: ReleaseVersion, progress: InstallationPanel
    ) async throws {
        let archive = try await verifiedArchive(
            download: download, destination: destination,
            identity: identity, current: current, expected: expected)

        progress.show("Preparing the new app…")
        let stage = try UpdateBundle.privateDirectory(
            in: destination.deletingLastPathComponent(),
            prefix: UpdateBundle.replacementPrefix)
        var preserveStage = false
        defer { if !preserveStage { try? FileManager.default.removeItem(at: stage) } }

        let extracted = stage.appending(path: "extracted", directoryHint: .isDirectory)
        let replacement = try await stageReplacement(archive, in: stage, extracted: extracted, expected: expected)
        progress.show("Installing the new version…")
        let replacementIdentity = try UpdateBundle.destination(replacement)
        try verifyDestination(destination, identity: identity, version: current)
        guard running(at: destination).isEmpty else { throw UpdateVerificationError.destination }
        try UpdateBundle.exchange(destination, replacement)
        // The extraction directory now holds the previous app. Keep it until the new app acknowledges launch.
        preserveStage = true
        progress.show("Opening supermega3000…")
        let result = await launch(destination, arguments: ["--agent-workspace-update-ack", stage.lastPathComponent])
        let outcome: InstallerRecovery.LaunchOutcome
        switch result {
        case .launched(let application):
            progress.show("Waiting for supermega3000 to finish opening…")
            if await acknowledged(application, in: stage) {
                outcome = .acknowledged
            } else {
                outcome = application.isTerminated ? .terminatedBeforeAcknowledgement : .runningUnacknowledged
            }
        case .failed:
            outcome = .failed
        case .timedOut:
            outcome = .timedOut
        }

        let decision = InstallerRecovery.resolve(outcome) {
            progress.show("Restoring the previous version…")
            try verifyDestination(destination, identity: replacementIdentity, version: expected)
            try verifyDestination(replacement, identity: identity, version: current)
            guard running(at: destination).isEmpty else { throw UpdateVerificationError.destination }
            try UpdateBundle.exchange(destination, replacement)
        }
        switch decision {
        case .installed:
            preserveStage = false
        case .restoredPreviousVersion:
            preserveStage = false
            throw UpdateVerificationError.bundle
        case .manualRecovery:
            throw RecoveryRequired(directory: extracted)
        }
    }

    @concurrent
    private static func verifyInstalledApp(
        _ destination: URL, identity: UpdateBundle.Identity, version: ReleaseVersion
    ) async throws {
        try verifyDestination(destination, identity: identity, version: version)
        try UpdateBundle.verifyCode(at: destination)
    }

    @concurrent
    private static func verifiedArchive(
        download: URL, destination: URL, identity: UpdateBundle.Identity,
        current: ReleaseVersion, expected: ReleaseVersion
    ) async throws -> Data {
        try await verifyInstalledApp(destination, identity: identity, version: current)
        let archive = try UpdateBundle.readFile(
            download.appending(path: expected.archiveName),
            limit: UpdateRelease.archiveLimit)
        let signature = try UpdateBundle.readFile(
            download.appending(path: expected.signatureName),
            limit: UpdateRelease.signatureLimit)
        try UpdateRelease.verify(archive: archive, signature: signature)
        return archive
    }

    @concurrent
    private static func stageReplacement(
        _ archive: Data, in stage: URL, extracted: URL, expected: ReleaseVersion
    ) async throws -> URL {
        let zip = stage.appending(path: expected.archiveName)
        try archive.write(to: zip, options: [.atomic])
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: false)
        let replacement = try UpdateBundle.extract(zip, into: extracted)
        guard try UpdateBundle.version(at: replacement) == expected else { throw UpdateVerificationError.bundle }
        try UpdateBundle.verifyCode(at: replacement)
        return replacement
    }

    private static func verifyDestination(_ bundle: URL, identity: UpdateBundle.Identity, version: ReleaseVersion)
        throws
    {
        guard try UpdateBundle.destination(bundle) == identity, try UpdateBundle.version(at: bundle) == version else {
            throw UpdateVerificationError.destination
        }
    }

    @MainActor
    private static func running(at bundle: URL) -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            $0.processIdentifier != getpid() && !$0.isTerminated
                && $0.bundleURL?.resolvingSymlinksInPath().path == bundle.path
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
            if (try? UpdateBundle.readFile(directory.appending(path: "launched"), limit: 32)) == expected {
                return true
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    @MainActor
    private static func showRecovery(_ directory: URL?) {
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.activate()
        let alert = NSAlert()
        alert.messageText = "supermega3000 could not restart"
        alert.informativeText =
            directory.map {
                "Your previous app is still in \($0.path). Quit supermega3000, then restore it with Finder."
            } ?? "Open supermega3000 again in Finder. If it still cannot open, reinstall the release you were using."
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
                    do { try await Task.sleep(for: .seconds(20)) } catch { return }
                    finish(.timedOut)
                }
            }
        }
    }
}
