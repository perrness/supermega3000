import AgentWorkspaceUpdate
import Observation
import SwiftUI

@MainActor
@Observable
final class UpdateController {
    private enum Activity: Equatable {
        case checking, preparing, dismissingDetails(UUID), scheduledQuit(UUID), awaitingQuit
    }

    private let bundle: URL
    private let installed: ReleaseVersion?
    private let latest: @Sendable (ReleaseVersion) async throws -> UpdateOffer?
    private let prepare: @Sendable (UpdateOffer, URL) async throws -> PreparedUpdate
    private let scheduleQuit: (@escaping @MainActor @Sendable () -> Void) -> Void
    private let requestQuit: () -> Void
    private var periodic: Task<Void, Never>?
    private var activity: Activity?
    private var reportsCheckResult = false
    private var preparation: UUID?
    private var prepared: PreparedUpdate?
    private(set) var offer: UpdateOffer?
    private var checkMessage: String?
    private var installMessage: String?
    var message: String? { installMessage ?? checkMessage }
    var presentsDetails = false
    let versionLabel: String

    init(
        bundle: Bundle = .main,
        latest: @escaping @Sendable (ReleaseVersion) async throws -> UpdateOffer? = UpdateClient().latest,
        prepare: @escaping @Sendable (UpdateOffer, URL) async throws -> PreparedUpdate = UpdateClient().prepare,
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
            .trimmingCharacters(in: .whitespacesAndNewlines), !version.isEmpty {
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
        case nil, .checking, .preparing: true
        }
    }

    var progress: String? {
        switch activity {
        case .checking: "Checking for updates…"
        case .preparing: "Downloading and verifying update…"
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
                do { try await Task.sleep(for: .seconds(6 * 60 * 60)) }
                catch { return }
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
        guard activity == nil, let offer else { return }
        let request = UUID()
        preparation = request
        activity = .preparing
        installMessage = nil
        checkMessage = nil
        Task {
            do {
                let result = try await prepare(offer, bundle)
                guard preparation == request else {
                    result.discard()
                    return
                }
                preparation = nil
                prepared = result
                if presentsDetails {
                    activity = .dismissingDetails(request)
                    presentsDetails = false
                } else {
                    scheduleRestart(request)
                }
            } catch {
                guard preparation == request else { return }
                preparation = nil
                activity = nil
                installMessage = error.localizedDescription
            }
        }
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
            preparation = nil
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

struct UpdateDetailsSheet: View {
    @Bindable var updates: UpdateController

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(updates.offer.map { "supermega3000 \($0.version.description)" } ?? "supermega3000 Updates")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if let offer = updates.offer {
                if let installed = updates.installedVersion {
                    Text("Installed: \(installed)   •   Download: \(offer.archiveSize.formatted(.byteCount(style: .file)))")
                        .foregroundStyle(.secondary)
                }
                ScrollView {
                    Text(verbatim: offer.notes.isEmpty ? "No release notes were provided." : offer.notes)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 100, idealHeight: 200, maxHeight: 280)
                .accessibilityLabel("Release Notes")
            }
            if let progress = updates.progress {
                ProgressView(progress)
                    .controlSize(.small)
            }
            if let message = updates.message {
                Text(message)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(updates.offer == nil ? "Close" : "Later") { updates.presentsDetails = false }
                    .keyboardShortcut(.cancelAction)
                    .disabled(updates.working && updates.offer != nil)
                if updates.message != nil {
                    Button("Check Again") { updates.check(manual: true) }
                        .disabled(updates.working)
                }
                if updates.offer != nil {
                    Button("Install and Restart") { updates.install() }
                        .buttonStyle(.borderedProminent)
                        .disabled(updates.working)
                }
            }
        }
        .padding(24)
        .frame(width: 480)
        .interactiveDismissDisabled(updates.working && updates.offer != nil)
    }
}
