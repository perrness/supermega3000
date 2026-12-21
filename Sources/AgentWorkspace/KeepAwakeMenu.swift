import SwiftUI

struct KeepAwakeMenu: View {
    let controller: KeepAwakeController
    let compact: Bool
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.colorScheme) private var appearance

    private var help: String {
        controller.problem?.message ?? "Keep Awake prevents idle system sleep. The display can still sleep and lock."
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1, paused: controller.deadline == nil)) { _ in
            let remaining = controller.remainingSeconds
            Menu {
                if let problem = controller.problem {
                    Text(problem.message)
                    Divider()
                }
                ForEach(KeepAwakeController.Choice.allCases, id: \.self) { choice in
                    Button {
                        controller.select(choice)
                    } label: {
                        if controller.choice == choice && controller.problem != .release {
                            Label(choice.title, systemImage: "checkmark")
                        } else {
                            Text(choice.title)
                        }
                    }
                }
            } label: {
                Label {
                    Text("Keep Awake")
                } icon: {
                    menuIndicator(remaining: remaining)
                }
                .labelStyle(.iconOnly)
            }
            .accessibilityLabel("Keep Awake")
            .accessibilityValue(accessibilityValue(remaining: remaining))
            .help(help)
        }
    }

    @ViewBuilder private func menuIndicator(remaining: Int?) -> some View {
        if let remaining {
            indicator("cup.and.saucer.fill", title: KeepAwakeController.countdown(remaining, compact: compact))
        } else if controller.problem != nil {
            indicator("exclamationmark.triangle", title: nil)
        } else if controller.choice == .untilQuit {
            indicator("cup.and.saucer.fill", title: compact ? "∞" : "Until Quit")
        } else {
            indicator("cup.and.saucer", title: nil)
        }
    }

    private func accessibilityValue(remaining: Int?) -> String {
        if let problem = controller.problem { return problem.message }
        if let remaining {
            return Duration.seconds(remaining).formatted(.units(width: .wide)) + " remaining"
        }
        return controller.choice.title
    }

    private func indicator(_ symbol: String, title: String?) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            if let title { Text(title).monospacedDigit() }
        }
        .foregroundStyle(
            controller.problem != nil
                ? Color.orange : controller.choice == .off ? Color.primary : theme.palette(for: appearance).accent)
    }
}
