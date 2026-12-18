import AgentWorkspaceUpdate
import Observation
import SwiftUI

@MainActor
@Observable
final class UpdateController {
    private enum Activity { case checking, preparing, quitting }

    private let bundle: URL
    private let installed: ReleaseVersion?
    private let latest: @Sendable (ReleaseVersion) async throws -> UpdateOffer?
    private let prepare: @Sendable (UpdateOffer, URL) async throws -> PreparedUpdate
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

    init(
        bundle: Bundle = .main,
        latest: @escaping @Sendable (ReleaseVersion) async throws -> UpdateOffer? = UpdateClient().latest,
        prepare: @escaping @Sendable (UpdateOffer, URL) async throws -> PreparedUpdate = UpdateClient().prepare,
        requestQuit: @escaping () -> Void = { NSApp.terminate(nil) }
    ) {
        self.bundle = bundle.bundleURL
        installed = bundle.infoDictionary.flatMap(UpdateRelease.version)
        self.latest = latest
        self.prepare = prepare
        self.requestQuit = requestQuit
    }

    var enabled: Bool { installed != nil }
    var installedVersion: String? { installed?.description }
    var working: Bool { activity != nil }
    var progress: String? {
        switch activity {
        case .checking: "Checking for updates…"
        case .preparing: "Downloading and verifying update…"
        case .quitting: "Waiting for Agent Workspace to quit…"
        case nil: nil
        }
    }

    func start(arguments: [String]) {
        guard enabled else { return }
        if arguments.count == 3, arguments[1] == "--agent-workspace-update-ack" {
            UpdateBundle.acknowledgeLaunch(bundle: bundle, directoryName: arguments[2])
        } else if arguments.contains("--agent-workspace-update-failed") {
            installMessage = UpdateProblem.restart.localizedDescription
            presentsDetails = true
        }
        periodic = Task { [weak self] in
            while self != nil && !Task.isCancelled {
                self?.check(manual: false)
                do { try await Task.sleep(for: .seconds(6 * 60 * 60)) }
                catch { return }
            }
        }
    }

    func check(manual: Bool) {
        guard let installed else { return }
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
                checkMessage = reportsCheckResult && offer == nil ? "Agent Workspace is up to date." : nil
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
                activity = .quitting
                requestQuit()
            } catch {
                guard preparation == request else { return }
                preparation = nil
                activity = nil
                installMessage = error.localizedDescription
            }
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
            installMessage = UpdateProblem.restart.localizedDescription
            presentsDetails = true
            return false
        }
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
            Text(updates.offer.map { "Agent Workspace \($0.version.description)" } ?? "Agent Workspace Updates")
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
