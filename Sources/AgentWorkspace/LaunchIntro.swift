import SwiftUI

@MainActor @Observable
final class LaunchIntro {
    enum Phase { case entering, holding, fading, finished }

    private(set) var phase = Phase.entering
    var isVisible: Bool { phase != .finished }

    func dismiss() {
        guard isVisible else { return }
        phase = .finished
    }

    func play(
        reduceMotion: Bool, sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async {
        guard phase == .entering else { return }
        do {
            if reduceMotion {
                try await sleep(.milliseconds(500))
            } else {
                // Give the first still frame a moment before starting the wordmark motion.
                try await sleep(.milliseconds(75))
                guard phase == .entering else { return }
                phase = .holding
                try await sleep(.milliseconds(1125))
                guard phase == .holding else { return }
                phase = .fading
                try await sleep(.milliseconds(280))
            }
            dismiss()
        } catch {
            // A recreated presentation task should reveal the workspace after cancellation.
            dismiss()
        }
    }
}

struct LaunchIntroView: View {
    let intro: LaunchIntro
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.workspaceTheme) private var theme

    var body: some View {
        Button(action: intro.dismiss) {
            GeometryReader { window in
                let size = window.size
                let settled = intro.phase != .entering
                let landscapeHeight = min(size.width * 0.30, size.height * 0.48)
                ZStack(alignment: .bottom) {
                    WorkspaceCanvas(surface: .launch)
                    WorkspaceLandscape(width: size.width, height: landscapeHeight)
                    WorkspaceWordmark(
                        size: min(132, size.width * 0.107, size.height * 0.24),
                        glint: reduceMotion ? nil : settled ? 1.25 : -0.25
                    )
                    .padding(.horizontal, 32)
                    .scaleEffect(reduceMotion || settled ? 1 : 0.89)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.65), value: settled)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .offset(y: theme.landscape == nil ? 0 : -landscapeHeight * 0.23)
                }
                .opacity(intro.phase == .fading ? 0 : 1)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: intro.phase == .fading)
                .contentShape(Rectangle())
            }
            .contentShape(Rectangle())
            .ignoresSafeArea()
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .accessibilityLabel("Skip supermega3000 intro")
        .task { await intro.play(reduceMotion: reduceMotion) }
    }
}
