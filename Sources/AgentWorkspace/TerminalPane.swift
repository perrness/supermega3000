import Foundation
import Observation

// One lifetime for the renderer and its PTY. Moving a pane keeps both. Replacing
// it creates a new ID so a late Ghostty message can never reach the next client.
@MainActor
@Observable
final class TerminalPane: Identifiable {
    let id = UUID()
    let sessionID: UUID?
    let needsReload: Bool
    let failure: String?
    var directReviewAgent: TerminalProcessScanner.Identity?
    private(set) var phase: TerminalController.Phase
    private(set) var size: TerminalSize?
    @ObservationIgnored weak var display: TerminalDisplay?
    @ObservationIgnored private var client: PTYClient?

    init(sessionID: UUID? = nil, connecting: Bool = false, needsReload: Bool = false, failure: String? = nil) {
        self.sessionID = sessionID
        self.needsReload = needsReload
        self.failure = failure
        phase = connecting ? .connecting : .idle
    }

    func attach(
        _ process: Process, size: TerminalSize, render: @escaping (Data) async throws -> Void,
        completion: @escaping (Result<Int32, Error>) -> Void
    ) throws {
        client = try PTYClient(process: process, size: self.size ?? size, render: render, completion: completion)
        phase = .attached
    }

    func resize(to newSize: TerminalSize) {
        guard size != newSize else { return }
        size = newSize
        client?.resize(to: newSize)
    }

    func send(_ bytes: Data) {
        client?.send(bytes)
    }

    func detach() {
        client?.detach()
        client = nil
        display?.releaseKeyboard()
        display = nil
        phase = .idle
    }
}
