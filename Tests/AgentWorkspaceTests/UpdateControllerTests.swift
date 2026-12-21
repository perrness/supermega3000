import AgentWorkspaceUpdate
import Foundation
import Testing

@testable import AgentWorkspace

@MainActor
struct UpdateControllerTests {
    @Test func restartWaitsForSheetDismissalAndRejectedQuitDiscardsTheUpdate() async throws {
        let directory = try UpdateBundle.privateDirectory(
            in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = try fixture(in: directory)
        let staged = try UpdateBundle.privateDirectory(in: directory, prefix: "candidate")
        let version = try #require(ReleaseVersion("0.2.0"))
        let prepared = PreparedUpdate(directory: staged, identity: .init(device: 0, inode: 0), version: version)
        let quits = ScheduledQuits()
        let controller = UpdateController(
            bundle: bundle,
            latest: { _ in
                UpdateOffer(version: version, notes: "Notes", archiveSize: 1, signatureSize: 1)
            }, prepare: { _, _, _ in prepared }, scheduleQuit: quits.schedule, requestQuit: quits.request)
        quits.onRequest = { [weak controller] in controller?.quitWillWaitForSave() }

        #expect(controller.enabled)
        #expect(controller.offer == nil)
        #expect(controller.versionLabel == "Version 0.1.0")
        controller.check(manual: true)
        try await waitFor { !controller.working }
        #expect(controller.offer?.version == version)
        #expect(controller.versionLabel == "Version 0.1.0")
        #expect(controller.presentsDetails)

        controller.install()
        try await waitFor { controller.progress == "Waiting for supermega3000 to quit…" }
        #expect(!controller.presentsDetails)
        #expect(quits.pending.isEmpty)
        #expect(quits.requests == 0)
        controller.showDetails()
        controller.check(manual: true)
        #expect(!controller.presentsDetails)

        controller.detailsDidDismiss()
        controller.detailsDidDismiss()
        try #require(quits.pending.count == 1)
        #expect(quits.requests == 0)
        quits.runNext()
        #expect(quits.requests == 1)
        #expect(controller.working)
        #expect(FileManager.default.fileExists(atPath: staged.path))
        controller.showDetails()
        controller.check(manual: true)
        #expect(!controller.presentsDetails)

        #expect(!controller.finishQuit(approved: false))
        #expect(!FileManager.default.fileExists(atPath: staged.path))
        #expect(controller.finishQuit(approved: true))
        #expect(!controller.working)
        #expect(controller.presentsDetails)
    }

    @Test func oneInstallRefreshesCachedVersionAndHandsOffLatestExactlyOnce() async throws {
        let files = FileManager.default
        let directory = try UpdateBundle.privateDirectory(
            in: files.temporaryDirectory.resolvingSymlinksInPath(), prefix: "update-test")
        defer { try? files.removeItem(at: directory) }
        let bundle = try fixture(in: directory, version: "0.6.0")
        let executables = bundle.bundleURL.appending(path: "Contents/MacOS")
        let staged = try UpdateBundle.privateDirectory(in: directory, prefix: "candidate")
        let handoffs = directory.appending(path: "handoffs")
        try files.createDirectory(at: executables, withIntermediateDirectories: true)
        try files.createDirectory(at: handoffs, withIntermediateDirectories: false)
        let executable = executables.appending(path: UpdateRelease.executableName)
        let installer = executables.appending(path: UpdateRelease.installerName)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
        try Data(
            """
            #!/bin/sh
            record="${0%/*}/../../../handoffs/$$.log"
            printf '%s\\n' "$@" > "$record.tmp" && /bin/mv "$record.tmp" "$record"
            """.utf8
        ).write(to: installer)
        for path in [executable, installer] {
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        }

        let identity = try UpdateBundle.destination(bundle.bundleURL)
        let installed = try #require(ReleaseVersion("0.6.0"))
        let cached = UpdateOffer(
            version: try #require(ReleaseVersion("0.7.0")), notes: "Old notes",
            archiveSize: 1, signatureSize: 1)
        let version = try #require(ReleaseVersion("0.9.0"))
        let latest = UpdateOffer(version: version, notes: "Latest notes", archiveSize: 15, signatureSize: 3)
        let prepared = PreparedUpdate(directory: staged, identity: identity, version: version)
        let quits = ScheduledQuits()
        let calls = CheckCalls()
        let preparations = SuspendedPreparations()
        let controller = UpdateController(
            bundle: bundle,
            latest: { current in
                #expect(current == installed)
                return await calls.next() == 1 ? cached : latest
            },
            prepare: { offer, _, progress in
                #expect(offer == latest)
                return await preparations.prepare(progress: progress)
            }, requestQuit: quits.request)
        quits.onRequest = { [weak controller] in
            #expect(controller?.finishQuit(approved: true) == true)
        }

        controller.check(manual: true)
        try await waitFor { !controller.working }
        #expect(controller.offer == cached)
        controller.install()
        controller.install()
        try await waitFor { preparations.count == 1 }
        #expect(controller.offer == latest)
        #expect(controller.preparationProgress == .downloading(received: 0, total: 18))
        preparations.report(.downloading(received: 15, total: 18))
        try await waitFor { controller.preparationProgress == .downloading(received: 15, total: 18) }
        preparations.report(.verifying)
        try await waitFor { controller.preparationProgress == .verifying }
        preparations.report(.preparing)
        try await waitFor { controller.preparationProgress == .preparing }
        preparations.complete(prepared)
        try await waitFor { controller.progress == "Waiting for supermega3000 to quit…" }
        #expect(!controller.presentsDetails)
        #expect(quits.requests == 0)
        controller.detailsDidDismiss()
        controller.detailsDidDismiss()

        try await waitFor {
            (try? files.contentsOfDirectory(atPath: handoffs.path).contains { $0.hasSuffix(".log") }) == true
        }
        let logs = try files.contentsOfDirectory(atPath: handoffs.path)
        try #require(logs.count == 1)
        let log = handoffs.appending(path: try #require(logs.first))
        let args = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(
            args == [
                String(ProcessInfo.processInfo.processIdentifier), "0.6.0", "0.9.0",
                String(identity.device), String(identity.inode), staged.path,
            ])
        #expect(quits.requests == 1)
        #expect(await calls.count == 2)
        #expect(!controller.working)
        #expect(!controller.presentsDetails)
        #expect(controller.message == nil)
        #expect(files.fileExists(atPath: staged.path))

        // A second handoff would fail without the installer.
        try files.removeItem(at: installer)
        #expect(controller.finishQuit(approved: true))
        #expect(files.fileExists(atPath: staged.path))
    }

    @Test func progressOnlyAdvancesWithinARequest() {
        let downloading = UpdatePreparationProgress.downloading(received: 15, total: 18)
        let finishedDownload = UpdatePreparationProgress.downloading(received: 18, total: 18)
        let verifying = UpdatePreparationProgress.verifying
        let preparing = UpdatePreparationProgress.preparing

        #expect(downloading.canAdvance(to: finishedDownload))
        #expect(!downloading.canAdvance(to: .downloading(received: 7, total: 18)))
        #expect(!downloading.canAdvance(to: downloading))
        #expect(!downloading.canAdvance(to: .downloading(received: 16, total: 19)))
        #expect(!downloading.canAdvance(to: .downloading(received: 19, total: 18)))
        #expect(downloading.canAdvance(to: verifying))
        #expect(downloading.canAdvance(to: preparing))
        #expect(verifying.canAdvance(to: preparing))
        #expect(!verifying.canAdvance(to: finishedDownload))
        #expect(!preparing.canAdvance(to: finishedDownload))
        #expect(!preparing.canAdvance(to: verifying))
    }

    @Test(arguments: [true, false])
    func installRefreshWithNoNewReleaseOrAnErrorDoesNotPrepare(_ fails: Bool) async throws {
        let directory = try UpdateBundle.privateDirectory(
            in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = try fixture(in: directory)
        let cached = UpdateOffer(
            version: try #require(ReleaseVersion("0.7.0")), notes: "Cached",
            archiveSize: 1, signatureSize: 1)
        let calls = CheckCalls()
        let controller = UpdateController(
            bundle: bundle,
            latest: { _ in
                if await calls.next() == 1 { return cached }
                if fails { throw UpdateProblem.request }
                return nil
            },
            prepare: { _, _, _ in
                Issue.record("An unconfirmed offer must never download")
                throw UpdateProblem.download
            }, scheduleQuit: { _ in Issue.record("An unconfirmed offer must never schedule quit") })
        controller.check(manual: true)
        try await waitFor { !controller.working }
        #expect(controller.offer == cached)
        controller.install()
        try await waitFor { !controller.working }
        #expect(controller.offer == (fails ? cached : nil))
        #expect(
            controller.message == (fails ? UpdateProblem.request.localizedDescription : "supermega3000 is up to date."))
        #expect(controller.preparationProgress == nil)
        #expect(controller.presentsDetails)
    }

    @Test func cancelingDuringRefreshLeavesTheRetryInControl() async throws {
        let directory = try UpdateBundle.privateDirectory(
            in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = try fixture(in: directory)
        let cached = UpdateOffer(
            version: try #require(ReleaseVersion("0.7.0")), notes: "Cached",
            archiveSize: 1, signatureSize: 1)
        let stale = UpdateOffer(
            version: try #require(ReleaseVersion("0.8.0")), notes: "Canceled",
            archiveSize: 4, signatureSize: 1)
        let latest = UpdateOffer(
            version: try #require(ReleaseVersion("0.9.0")), notes: "Current",
            archiveSize: 6, signatureSize: 2)
        let calls = CheckCalls()
        let refreshes = SuspendedRefreshes()
        let controller = UpdateController(
            bundle: bundle,
            latest: { _ in
                if await calls.next() == 1 { return cached }
                return await refreshes.wait()
            },
            prepare: { offer, _, _ in
                #expect(offer == latest)
                throw UpdateProblem.download
            })

        controller.check(manual: true)
        try await waitFor { !controller.working }
        controller.install()
        try await waitFor { refreshes.count == 1 }
        #expect(controller.progress == "Checking for the latest release…")
        #expect(!controller.finishQuit(approved: false))
        controller.install()
        try await waitFor { refreshes.count == 2 }
        refreshes.complete(stale)
        refreshes.complete(latest)
        try await waitFor { !controller.working && refreshes.cancellations.count == 2 }
        #expect(controller.offer == latest)
        #expect(controller.message == UpdateProblem.download.localizedDescription)
        #expect(refreshes.cancellations[stale.version.description] == true)
        #expect(refreshes.cancellations[latest.version.description] == false)
    }

    @Test func rejectingQuitWhilePreparingInvalidatesOnlyThatRequest() async throws {
        let directory = try UpdateBundle.privateDirectory(
            in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = try fixture(in: directory)
        let version = try #require(ReleaseVersion("0.2.0"))
        let first = try UpdateBundle.privateDirectory(in: directory, prefix: "first")
        let second = try UpdateBundle.privateDirectory(in: directory, prefix: "second")
        let identity = UpdateBundle.Identity(device: 0, inode: 0)
        let preparations = SuspendedPreparations()
        let quits = ScheduledQuits()
        let controller = UpdateController(
            bundle: bundle,
            latest: { _ in
                UpdateOffer(version: version, notes: "", archiveSize: 1, signatureSize: 1)
            }, prepare: { _, _, progress in await preparations.prepare(progress: progress) },
            scheduleQuit: quits.schedule, requestQuit: quits.request)
        quits.onRequest = { [weak controller] in controller?.quitWillWaitForSave() }

        controller.check(manual: false)
        try await waitFor { !controller.working }
        controller.install()
        try await waitFor { preparations.count == 1 }
        #expect(!controller.finishQuit(approved: false))
        #expect(!controller.working)
        #expect(controller.finishQuit(approved: true))
        controller.presentsDetails = false
        controller.install()
        try await waitFor { preparations.count == 2 }

        preparations.report(.preparing)
        preparations.report(.downloading(received: 1, total: 2), index: 1)
        try await waitFor { controller.preparationProgress == .downloading(received: 1, total: 2) }
        preparations.complete(PreparedUpdate(directory: first, identity: identity, version: version))
        try await waitFor { !FileManager.default.fileExists(atPath: first.path) }
        #expect(quits.pending.isEmpty)
        #expect(controller.progress == "Downloading update…")

        preparations.complete(PreparedUpdate(directory: second, identity: identity, version: version))
        try await waitFor { quits.pending.count == 1 }
        #expect(quits.requests == 0)
        quits.runNext()
        #expect(quits.requests == 1)
        #expect(!controller.finishQuit(approved: false))
        #expect(!FileManager.default.fileExists(atPath: second.path))
    }

    @Test func staleScheduledQuitCannotConsumeARetry() async throws {
        let directory = try UpdateBundle.privateDirectory(
            in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = try fixture(in: directory)
        let version = try #require(ReleaseVersion("0.2.0"))
        let first = try UpdateBundle.privateDirectory(in: directory, prefix: "first")
        let second = try UpdateBundle.privateDirectory(in: directory, prefix: "second")
        let identity = UpdateBundle.Identity(device: 0, inode: 0)
        let preparations = SuspendedPreparations()
        let quits = ScheduledQuits()
        let controller = UpdateController(
            bundle: bundle,
            latest: { _ in
                UpdateOffer(version: version, notes: "", archiveSize: 1, signatureSize: 1)
            }, prepare: { _, _, _ in await preparations.prepare() }, scheduleQuit: quits.schedule,
            requestQuit: quits.request)
        quits.onRequest = { [weak controller] in controller?.quitWillWaitForSave() }

        controller.check(manual: false)
        try await waitFor { !controller.working }
        controller.install()
        try await waitFor { preparations.count == 1 }
        preparations.complete(PreparedUpdate(directory: first, identity: identity, version: version))
        try await waitFor { quits.pending.count == 1 }
        #expect(!controller.finishQuit(approved: false))
        #expect(!FileManager.default.fileExists(atPath: first.path))

        controller.install()
        try await waitFor { preparations.count == 1 }
        preparations.complete(PreparedUpdate(directory: second, identity: identity, version: version))
        try await waitFor { controller.progress == "Waiting for supermega3000 to quit…" }
        controller.detailsDidDismiss()
        try #require(quits.pending.count == 2)
        quits.runNext()
        #expect(quits.requests == 0)
        #expect(controller.working)
        #expect(FileManager.default.fileExists(atPath: second.path))

        quits.runNext()
        #expect(quits.requests == 1)
        #expect(!controller.finishQuit(approved: false))
        #expect(!FileManager.default.fileExists(atPath: second.path))
    }

    @Test func ignoredQuitAndFailedHandoffLeaveTheUpdateRetryable() async throws {
        let directory = try UpdateBundle.privateDirectory(
            in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = try fixture(in: directory)
        let version = try #require(ReleaseVersion("0.2.0"))
        let preparations = SuspendedPreparations()
        let quits = ScheduledQuits()
        let controller = UpdateController(
            bundle: bundle,
            latest: { _ in
                UpdateOffer(version: version, notes: "", archiveSize: 1, signatureSize: 1)
            }, prepare: { _, _, _ in await preparations.prepare() }, scheduleQuit: quits.schedule,
            requestQuit: quits.request)

        controller.check(manual: true)
        try await waitFor { !controller.working }
        for attempt in 1...3 {
            let staged = try UpdateBundle.privateDirectory(in: directory, prefix: "candidate")
            controller.install()
            try await waitFor { preparations.count == 1 }
            preparations.complete(
                PreparedUpdate(directory: staged, identity: .init(device: 0, inode: 0), version: version))
            try await waitFor { controller.progress == "Waiting for supermega3000 to quit…" }
            controller.detailsDidDismiss()
            try #require(quits.pending.count == 1)
            quits.runNext()
            #expect(quits.requests == attempt)
            #expect(!controller.working)
            #expect(controller.presentsDetails)
            #expect(controller.message == UpdateProblem.restart.localizedDescription)
            #expect(!FileManager.default.fileExists(atPath: staged.path))
            #expect(controller.finishQuit(approved: true))

            quits.onRequest = { [weak controller] in
                guard let controller else { return }
                #expect(!controller.finishQuit(approved: true))
            }
        }
    }

    @Test func successfulQuietChecksReplaceOldCheckMessagesAndKeepInstallErrors() async throws {
        let directory = try UpdateBundle.privateDirectory(
            in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = try fixture(in: directory)
        let version = try #require(ReleaseVersion("0.2.0"))
        let offer = UpdateOffer(version: version, notes: "New release", archiveSize: 1, signatureSize: 1)
        let calls = CheckCalls()
        let controller = UpdateController(
            bundle: bundle,
            latest: { _ in
                await calls.increment()
                switch await calls.count {
                case 1, 7: return nil
                case 3: throw UpdateProblem.request
                default: return offer
                }
            }, prepare: { _, _, _ in throw UpdateProblem.verification },
            scheduleQuit: { _ in
                Issue.record("Failed verification must not schedule a restart")
            })

        controller.check(manual: true)
        try await waitFor { !controller.working }
        #expect(controller.message == "supermega3000 is up to date.")
        controller.presentsDetails = false
        controller.check(manual: false)
        try await waitFor { !controller.working }
        #expect(controller.offer == offer)
        #expect(controller.message == nil)
        #expect(!controller.presentsDetails)

        controller.check(manual: true)
        try await waitFor { !controller.working }
        #expect(controller.message == UpdateProblem.request.localizedDescription)
        controller.check(manual: false)
        try await waitFor { !controller.working }
        #expect(controller.message == nil)

        controller.install()
        try await waitFor { !controller.working }
        #expect(controller.message == UpdateProblem.verification.localizedDescription)
        #expect(controller.presentsDetails)
        controller.check(manual: false)
        try await waitFor { !controller.working }
        #expect(controller.message == UpdateProblem.verification.localizedDescription)
        controller.check(manual: true)
        try await waitFor { !controller.working }
        #expect(controller.message == "supermega3000 is up to date.")
    }

    @Test func concurrentManualChecksCoalesceAndAQuietFailureStaysQuiet() async throws {
        let directory = try UpdateBundle.privateDirectory(
            in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = try fixture(in: directory)
        let calls = CheckCalls()
        let controller = UpdateController(
            bundle: bundle,
            latest: { _ in
                await calls.increment()
                try await Task.sleep(for: .milliseconds(50))
                throw UpdateProblem.request
            })
        controller.check(manual: false)
        try await waitFor { !controller.working }
        #expect(controller.message == nil)
        #expect(!controller.presentsDetails)
        controller.check(manual: false)
        controller.check(manual: true)
        controller.check(manual: true)
        try await waitFor { !controller.working }
        #expect(await calls.count == 2)
        #expect(controller.presentsDetails)
        #expect(controller.message == UpdateProblem.request.localizedDescription)
    }

    @Test(arguments: ["0.1", "0.1.0"])
    func debugBundleMakesNoChecks(version: String) async throws {
        let directory = try UpdateBundle.privateDirectory(
            in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = try fixture(in: directory, release: false, version: version)
        let controller = UpdateController(
            bundle: bundle,
            latest: { _ in
                Issue.record("Debug builds must not check GitHub")
                return nil
            })
        controller.start(arguments: [])
        controller.check(manual: true)
        #expect(!controller.enabled)
        #expect(controller.versionLabel == "Version \(version) (development)")
        #expect(controller.installedVersion == nil)
        #expect(!controller.working)
        #expect(!controller.presentsDetails)
    }

    @Test(arguments: [nil, "  \n"])
    func missingOrBlankVersionShowsDevelopmentBuild(version: String?) throws {
        let directory = try UpdateBundle.privateDirectory(
            in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = try fixture(in: directory, release: false, version: version)
        let controller = UpdateController(bundle: bundle)
        #expect(!controller.enabled)
        #expect(controller.versionLabel == "Development build")
    }

    @MainActor
    private final class ScheduledQuits {
        private(set) var pending: [@MainActor @Sendable () -> Void] = []
        private(set) var requests = 0
        var onRequest: (() -> Void)?

        func schedule(_ action: @escaping @MainActor @Sendable () -> Void) {
            pending.append(action)
        }

        func request() {
            requests += 1
            onRequest?()
        }

        func runNext() {
            pending.removeFirst()()
        }
    }

    @MainActor
    private final class SuspendedPreparations {
        private struct Request {
            let continuation: CheckedContinuation<PreparedUpdate, Never>
            let progress: @Sendable (UpdatePreparationProgress) -> Void
        }
        private var pending: [Request] = []
        var count: Int { pending.count }

        func prepare(progress: @escaping @Sendable (UpdatePreparationProgress) -> Void = { _ in }) async
            -> PreparedUpdate
        {
            await withCheckedContinuation { pending.append(Request(continuation: $0, progress: progress)) }
        }

        func report(_ progress: UpdatePreparationProgress, index: Int = 0) {
            pending[index].progress(progress)
        }

        func complete(_ result: PreparedUpdate) {
            pending.removeFirst().continuation.resume(returning: result)
        }
    }

    @MainActor
    private final class SuspendedRefreshes {
        private var pending: [CheckedContinuation<UpdateOffer, Never>] = []
        private(set) var cancellations: [String: Bool] = [:]
        var count: Int { pending.count }

        func wait() async -> UpdateOffer {
            let offer = await withCheckedContinuation { pending.append($0) }
            cancellations[offer.version.description] = Task.isCancelled
            return offer
        }

        func complete(_ offer: UpdateOffer) {
            pending.removeFirst().resume(returning: offer)
        }
    }

    private actor CheckCalls {
        private(set) var count = 0
        func increment() { count += 1 }
        func next() -> Int {
            increment()
            return count
        }
    }

    private func waitFor(_ ready: () -> Bool) async throws {
        for _ in 0..<100 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(ready(), "The update controller did not reach the expected state")
    }

    private func fixture(in directory: URL, release: Bool = true, version: String? = "0.1.0") throws -> Bundle {
        let url = directory.appending(path: UpdateRelease.bundleName, directoryHint: .isDirectory)
        let contents = url.appending(path: "Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var info: [String: Any] = [
            "CFBundleIdentifier": UpdateRelease.identifier, "CFBundlePackageType": "APPL",
            "CFBundleExecutable": UpdateRelease.executableName, "CFBundleVersion": version ?? "0.1.0",
        ]
        if let version { info["CFBundleShortVersionString"] = version }
        if release { info[UpdateRelease.marker] = true }
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appending(path: "Info.plist"))
        return try #require(Bundle(url: url))
    }
}
