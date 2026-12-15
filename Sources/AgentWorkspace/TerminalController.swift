import Foundation
import Observation

@MainActor
@Observable
final class TerminalController {
    enum Phase {
        case idle, starting, attached, stopping, disconnected
    }

    var program: Program = .shell
    var directory = FileManager.default.homeDirectoryForCurrentUser
    private(set) var phase = Phase.idle
    private(set) var size: TerminalSize?
    private(set) var launch: TerminalLaunch?
    private(set) var needsReload = false
    var errorMessage: String?

    @ObservationIgnored weak var display: TerminalDisplay?
    @ObservationIgnored private var client: PTYClient?

    var busy: Bool { phase == .starting || phase == .attached || phase == .stopping }
    var canStart: Bool { !busy && size != nil && !needsReload && Assets.tmux != nil }

    init() {
        if Assets.page == nil || Assets.tmux == nil {
            errorMessage = LaunchError.resources.localizedDescription
        }
    }

    func start() async {
        guard canStart, let config = Assets.tmux else { return }
        phase = .starting
        errorMessage = nil
        let program = program
        let folder = directory
        do {
            let launch = try await Task.detached(priority: .userInitiated) {
                try TerminalLaunch(program: program, directory: folder)
            }.value
            guard let display, phase == .starting else { throw LaunchError.resources }
            try await display.prepare(for: program)
            guard let size, phase == .starting else { throw LaunchError.resources }
            client = try PTYClient(
                process: launch.client(config: config), size: size,
                render: { [weak self] bytes in
                    guard let display = self?.display else { throw LaunchError.resources }
                    try await display.render(bytes)
                },
                completion: { [weak self] result in self?.clientExited(result) })
            self.launch = launch
            phase = .attached
        } catch {
            guard phase == .starting else { return }
            phase = .idle
            errorMessage = error.localizedDescription
        }
    }

    func stop() async {
        guard phase == .attached, let launch else { return }
        phase = .stopping
        do {
            try await Task.detached { try launch.stop() }.value
        } catch {
            guard phase == .stopping else { return }
            phase = .attached
            errorMessage = error.localizedDescription
        }
    }

    func detach() {
        client?.detach()
        client = nil
        phase = .disconnected
    }

    func send(_ bytes: Data) {
        client?.send(bytes)
    }

    func resize(to newSize: TerminalSize) {
        guard size != newSize else { return }
        size = newSize
        client?.resize(to: newSize)
    }

    func rendererFailed() {
        detach()
        size = nil
        needsReload = true
        errorMessage = "The terminal display stopped. An existing tmux session may still be running."
    }

    func reload() {
        needsReload = false
        errorMessage = nil
        phase = .idle
        display?.loadTerminal()
    }

    private func clientExited(_ result: Result<Int32, Error>) {
        client = nil
        if phase == .stopping {
            launch = nil
            phase = .idle
            return
        }
        phase = .disconnected
        switch result {
        case .success(let status) where status != 0:
            errorMessage = "The tmux client exited with status \(status). Check the terminal output."
        case .failure(let error):
            errorMessage = "Terminal disconnected: \(error.localizedDescription)"
        default:
            break
        }
    }
}
