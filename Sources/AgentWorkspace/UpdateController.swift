import AgentWorkspaceUpdate
import AppKit
import Observation

@MainActor
@Observable
final class UpdateController {
    private enum Activity: Equatable {
        case checking, refreshing, preparing, dismissingDetails(UUID), scheduledQuit(UUID), awaitingQuit
    }

    private let bundle: URL
    private let installed: ReleaseVersion?
    private let latest: @Sendable (ReleaseVersion) async throws -> UpdateOffer?
    private let prepare:
        @Sendable (UpdateOffer, URL, @escaping @Sendable (UpdatePreparationProgress) -> Void) async throws ->
            PreparedUpdate
    private let scheduleQuit: (@escaping @MainActor @Sendable () -> Void) -> Void
    private let requestQuit: () -> Void
    private var periodic: Task<Void, Never>?
    private var activity: Activity?
    private var reportsCheckResult = false
    private var preparation: UUID?
    private var preparationTask: Task<Void, Never>?
    private var prepared: PreparedUpdate?
    private(set) var offer: UpdateOffer?
    private(set) var preparationProgress: UpdatePreparationProgress?
    private var checkMessage: String?
    private var installMessage: String?
    var message: String? { installMessage ?? checkMessage }
    var presentsDetails = false
    let versionLabel: String

    init(
        bundle: Bundle = .main,
        latest: @escaping @Sendable (ReleaseVersion) async throws -> UpdateOffer? = UpdateClient().latest,
        prepare:
            @escaping @Sendable (UpdateOffer, URL, @escaping @Sendable (UpdatePreparationProgress) -> Void) async throws
            -> PreparedUpdate = UpdateClient().prepare,
        scheduleQuit: @escaping (@escaping @MainActor @Sendable () -> Void) -> Void = { action in
            // AppKit's termination loop can service the asynchronous workflow save from here.
            RunLoop.main.perform { MainActor.assumeIsolated { action() } }
        },
        requestQuit: @escaping () -> Void = { NSApp.terminate(nil) }
    ) {
        self.bundle = bundle.bundleURL
        let info = bundle.infoDictionary ?? [:]
        let installed = UpdateRelease.version(in: info)
        self.installed = installed
        if let installed {
            versionLabel = "Version \(installed)"
        } else if let version = (info["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !version.isEmpty
        {
            versionLabel = "Version \(version) (development)"
        } else {
            versionLabel = "Development build"
        }
        self.latest = latest
        self.prepare = prepare
        self.scheduleQuit = scheduleQuit
        self.requestQuit = requestQuit
    }

    var enabled: Bool { installed != nil }
    var installedVersion: String? { installed?.description }
    var working: Bool { activity != nil }
    var canShowDetails: Bool {
        switch activity {
        case .dismissingDetails, .scheduledQuit, .awaitingQuit: false
        case nil, .checking, .refreshing, .preparing: true
        }
    }

    var progress: String? {
        switch activity {
        case .checking: "Checking for updates…"
        case .refreshing: "Checking for the latest release…"
        case .preparing:
            switch preparationProgress {
            case .downloading, nil: "Downloading update…"
            case .verifying: "Verifying update…"
            case .preparing: "Preparing to restart…"
            }
        case .dismissingDetails, .scheduledQuit, .awaitingQuit: "Waiting for supermega3000 to quit…"
        case nil: nil
        }
    }

    func start(arguments: [String]) {
        guard enabled else { return }
        if arguments.count == 3, arguments[1] == "--agent-workspace-update-ack" {
            UpdateBundle.acknowledgeLaunch(bundle: bundle, directoryName: arguments[2])
        } else if arguments.contains("--agent-workspace-update-failed") {
            showRestartError()
        }
        periodic = Task { [weak self] in
            while self != nil && !Task.isCancelled {
                self?.check(manual: false)
                do { try await Task.sleep(for: .seconds(6 * 60 * 60)) } catch { return }
            }
        }
    }

    func showDetails() {
        guard canShowDetails else { return }
        presentsDetails = true
    }

    func check(manual: Bool) {
        guard let installed, canShowDetails else { return }
        if manual {
            presentsDetails = true
            if activity == nil || activity == .checking {
                reportsCheckResult = true
                checkMessage = nil
                installMessage = nil
            }
        }
        guard activity == nil else { return }
        activity = .checking
        Task {
            defer {
                activity = nil
                reportsCheckResult = false
            }
            do {
                offer = try await latest(installed)
                checkMessage = reportsCheckResult && offer == nil ? "supermega3000 is up to date." : nil
            } catch {
                if reportsCheckResult { checkMessage = error.localizedDescription }
            }
        }
    }

    func install() {
        guard activity == nil, let installed, offer != nil else { return }
        let request = UUID()
        preparation = request
        activity = .refreshing
        installMessage = nil
        checkMessage = nil
        preparationTask = Task {
            do {
                let latestOffer = try await latest(installed)
                guard preparation == request else { return }
                offer = latestOffer
                guard let latestOffer else {
                    endPreparation()
                    activity = nil
                    checkMessage = "supermega3000 is up to date."
                    return
                }
                activity = .preparing
                preparationProgress = .downloading(received: 0, total: latestOffer.downloadSize)
                let result = try await prepare(latestOffer, bundle) { [weak self] progress in
                    Task { @MainActor in self?.report(progress, for: request) }
                }
                guard preparation == request else {
                    result.discard()
                    return
                }
                endPreparation()
                prepared = result
                if presentsDetails {
                    activity = .dismissingDetails(request)
                    presentsDetails = false
                } else {
                    scheduleRestart(request)
                }
            } catch {
                guard preparation == request else { return }
                endPreparation()
                activity = nil
                installMessage = error.localizedDescription
            }
        }
    }

    private func report(_ progress: UpdatePreparationProgress, for request: UUID) {
        guard preparation == request, activity == .preparing,
            preparationProgress?.canAdvance(to: progress) == true
        else { return }
        preparationProgress = progress
    }

    private func endPreparation() {
        preparation = nil
        preparationTask = nil
        preparationProgress = nil
    }

    func detailsDidDismiss() {
        guard case let .dismissingDetails(request) = activity else { return }
        scheduleRestart(request)
    }

    func quitWillWaitForSave() {
        if prepared != nil { activity = .awaitingQuit }
    }

    private func scheduleRestart(_ request: UUID) {
        activity = .scheduledQuit(request)
        // SwiftUI can call onDismiss before AppKit detaches the sheet.
        scheduleQuit { [weak self] in
            guard let self, activity == .scheduledQuit(request) else { return }
            requestQuit()
            guard activity == .scheduledQuit(request) else { return }
            prepared?.discard()
            prepared = nil
            activity = nil
            showRestartError()
        }
    }

    func finishQuit(approved: Bool) -> Bool {
        if preparation != nil {
            preparationTask?.cancel()
            endPreparation()
            activity = nil
            if !approved { showCanceledInstall() }
            return approved
        }
        guard let prepared, let installed else { return approved }
        self.prepared = nil
        activity = nil
        guard approved else {
            prepared.discard()
            showCanceledInstall()
            return false
        }
        do {
            try prepared.handOff(from: bundle, installed: installed)
            return true
        } catch {
            prepared.discard()
            showRestartError()
            return false
        }
    }

    private func showRestartError() {
        installMessage = UpdateProblem.restart.localizedDescription
        presentsDetails = true
    }

    private func showCanceledInstall() {
        installMessage = "The update was canceled. Install and Restart when you’re ready to quit."
        presentsDetails = true
    }
}
