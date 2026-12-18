import AgentWorkspaceUpdate
import Foundation
import Testing

@testable import AgentWorkspace

@MainActor
struct UpdateControllerTests {
    @Test func rejectedQuitDiscardsTheUpdateAndDoesNotArmAnotherQuit() async throws {
        let directory = try UpdateBundle.privateDirectory(in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = try fixture(in: directory)
        let staged = try UpdateBundle.privateDirectory(in: directory, prefix: "candidate")
        let version = try #require(ReleaseVersion("0.2.0"))
        let prepared = PreparedUpdate(directory: staged, identity: .init(device: 0, inode: 0), version: version)
        let controller = UpdateController(bundle: bundle, latest: { _ in
            UpdateOffer(version: version, notes: "Notes", archiveSize: 1, signatureSize: 1)
        }, prepare: { _, _ in prepared }, requestQuit: {})
        #expect(controller.enabled)
        controller.check(manual: false)
        try await waitFor { !controller.working }
        #expect(controller.offer?.version == version)
        #expect(!controller.presentsDetails)
        controller.install()
        try await waitFor { controller.progress == "Waiting for Agent Workspace to quit…" }
        #expect(!controller.finishQuit(approved: false))
        #expect(!FileManager.default.fileExists(atPath: staged.path))
        #expect(controller.finishQuit(approved: true))
        #expect(controller.presentsDetails)
    }

    @Test func rejectingQuitWhilePreparingInvalidatesOnlyThatRequest() async throws {
        let directory = try UpdateBundle.privateDirectory(in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = try fixture(in: directory)
        let version = try #require(ReleaseVersion("0.2.0"))
        let first = try UpdateBundle.privateDirectory(in: directory, prefix: "first")
        let second = try UpdateBundle.privateDirectory(in: directory, prefix: "second")
        let identity = UpdateBundle.Identity(device: 0, inode: 0)
        let preparations = SuspendedPreparations()
        var quitRequests = 0
        let controller = UpdateController(bundle: bundle, latest: { _ in
            UpdateOffer(version: version, notes: "", archiveSize: 1, signatureSize: 1)
        }, prepare: { _, _ in await preparations.prepare() }, requestQuit: { quitRequests += 1 })

        controller.check(manual: false)
        try await waitFor { !controller.working }
        controller.install()
        try await waitFor { preparations.count == 1 }
        #expect(!controller.finishQuit(approved: false))
        #expect(!controller.working)
        #expect(controller.finishQuit(approved: true))
        controller.install()
        try await waitFor { preparations.count == 2 }

        preparations.complete(PreparedUpdate(directory: first, identity: identity, version: version))
        try await waitFor { !FileManager.default.fileExists(atPath: first.path) }
        #expect(quitRequests == 0)
        #expect(controller.progress == "Downloading and verifying update…")

        preparations.complete(PreparedUpdate(directory: second, identity: identity, version: version))
        try await waitFor { quitRequests == 1 }
        #expect(!controller.finishQuit(approved: false))
        #expect(!FileManager.default.fileExists(atPath: second.path))
    }

    @Test func successfulQuietChecksReplaceOldCheckMessagesAndKeepInstallErrors() async throws {
        let directory = try UpdateBundle.privateDirectory(in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = try fixture(in: directory)
        let version = try #require(ReleaseVersion("0.2.0"))
        let offer = UpdateOffer(version: version, notes: "New release", archiveSize: 1, signatureSize: 1)
        let calls = CheckCalls()
        let controller = UpdateController(bundle: bundle, latest: { _ in
            await calls.increment()
            switch await calls.count {
            case 1, 6: return nil
            case 3: throw UpdateProblem.request
            default: return offer
            }
        }, prepare: { _, _ in throw UpdateProblem.verification })

        controller.check(manual: true)
        try await waitFor { !controller.working }
        #expect(controller.message == "Agent Workspace is up to date.")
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
        controller.check(manual: false)
        try await waitFor { !controller.working }
        #expect(controller.message == UpdateProblem.verification.localizedDescription)
        controller.check(manual: true)
        try await waitFor { !controller.working }
        #expect(controller.message == "Agent Workspace is up to date.")
    }

    @Test func concurrentManualChecksCoalesceAndAQuietFailureStaysQuiet() async throws {
        let directory = try UpdateBundle.privateDirectory(in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = try fixture(in: directory)
        let calls = CheckCalls()
        let controller = UpdateController(bundle: bundle, latest: { _ in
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

    @Test func debugBundleMakesNoChecks() async throws {
        let directory = try UpdateBundle.privateDirectory(in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = try fixture(in: directory, release: false)
        let controller = UpdateController(bundle: bundle, latest: { _ in
            Issue.record("Debug builds must not check GitHub")
            return nil
        })
        controller.start(arguments: [])
        controller.check(manual: true)
        #expect(!controller.enabled)
        #expect(!controller.working)
        #expect(!controller.presentsDetails)
    }

    @MainActor
    private final class SuspendedPreparations {
        private var pending: [CheckedContinuation<PreparedUpdate, Never>] = []
        var count: Int { pending.count }

        func prepare() async -> PreparedUpdate {
            await withCheckedContinuation { pending.append($0) }
        }

        func complete(_ result: PreparedUpdate) {
            pending.removeFirst().resume(returning: result)
        }
    }

    private actor CheckCalls {
        private(set) var count = 0
        func increment() { count += 1 }
    }

    private func waitFor(_ ready: () -> Bool) async throws {
        for _ in 0..<100 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(ready(), "The update controller did not reach the expected state")
    }

    private func fixture(in directory: URL, release: Bool = true) throws -> Bundle {
        let url = directory.appending(path: UpdateRelease.bundleName, directoryHint: .isDirectory)
        let contents = url.appending(path: "Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": UpdateRelease.identifier, "CFBundlePackageType": "APPL",
            "CFBundleExecutable": UpdateRelease.executableName, "CFBundleVersion": "0.1.0",
            "CFBundleShortVersionString": "0.1.0", UpdateRelease.marker: release,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appending(path: "Info.plist"))
        return try #require(Bundle(url: url))
    }
}
