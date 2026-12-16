import SwiftUI

extension Program {
    var hookSetup: String {
        switch self {
        case .codex:
            "Adds local hooks for this launch only, without the daemon. Review them in /hooks."
        case .copilot:
            "Loads a local hook plugin for this launch only. Your CLI permissions still apply."
        case .shell: ""
        }
    }
}

extension AgentReading.Indicator {
    var badge: (title: String, symbol: String)? {
        switch self {
        case .working: ("Working", "waveform")
        case .attention: ("Needs attention", "exclamationmark.bubble.fill")
        case .done: ("Done", "checkmark.circle.fill")
        case .quiet: nil
        }
    }

    var tint: Color {
        switch self {
        case .working: .blue
        case .attention: .orange
        case .done: .teal
        case .quiet: .secondary
        }
    }
}

struct AgentActivityView: View {
    static let privacy =
        "Hooks may receive prompts, replies, tool inputs and outputs. Only status, times and IDs are kept on this Mac. "
        + "Provider IDs are hashed. No terminal input or workflow decisions."

    let session: WorkspaceSession
    let reading: AgentReading
    var compact = false
    @Environment(\.backgroundProminence) private var prominence
    @ViewState private var showingDetails = false

    private typealias Message = (title: String, symbol: String, detail: String)

    private func report(_ kind: AgentEvent.Kind) -> String {
        switch kind {
        case .start: "SessionStart reported that the CLI started. No work has been reported yet."
        case .submitted: "The CLI received a prompt. It may still be queued."
        case .processing: "Copilot prepared the prompt for the model (userPromptTransformed)."
        case .working: "Codex started a model request (PreModelRequest)."
        case .toolUse: "Codex started a tool call (PreToolUse)."
        case .toolResult: "A tool returned a result (PostToolUse)."
        case .toolFailed: "A tool failed (postToolUseFailure). Copilot may retry."
        case .permissionCheck: "Codex checked access (PermissionRequest). It may not need an answer."
        case .permissionPrompt: "Copilot reported a permission prompt. Check the terminal."
        case .question:
            "Check the terminal for a question (\(session.program == .codex ? "PreToolUse" : "Notification"))."
        case .inputReturned: "Copilot's input dialog returned a result (postToolUse)."
        case .requestEnded: "Codex finished one model request (PostModelRequest). A turn can include several requests."
        case .requestFailed: "A model request failed (PostModelRequest). Codex may retry."
        case .requestCancelled: "Codex cancelled a model request (PostModelRequest). Check the turn in the terminal."
        case .interrupted: "The Codex turn was interrupted (Interrupt)."
        case .error: "Copilot reported an error (errorOccurred). It may recover."
        case .stop:
            "The CLI reported the end of a turn (\(session.program == .codex ? "Stop" : "agentStop")). "
                + "Check the result in the terminal. Other hooks may continue the turn."
        case .end: "The provider session ended. The terminal can still be running."
        }
    }

    private var message: Message {
        switch reading.state {
        case .off:
            ("Hooks off", "eye.slash", "Choose Observe activity on a new session to see reports.")
        case .unsupported:
            (
                "Unsupported", "bolt.slash",
                "Could not confirm CLI version and options. Started without app hooks. "
                    + (session.program == .codex ? "Check Codex 0.177.4+ (0.x)." : "Check Copilot 1.0.126+ (1.x).")
            )
        case .unavailable:
            if session.observation == .hooks {
                (
                    "Signal lost", "antenna.radiowaves.left.and.right.slash",
                    "Cannot confirm the session or read a continuous hook record. "
                        + "Refresh Sessions. If this persists, check storage access and start a new session."
                )
            } else {
                (
                    "Hooks unavailable", "bolt.slash",
                    "No recognized hook setup. Check the app path and storage access before starting again."
                )
            }
        case .listening:
            (
                "Listening", "antenna.radiowaves.left.and.right",
                "No events yet. Check hook trust, policy and CLI settings."
            )
        case .previous:
            (
                "Waiting for update", "clock",
                "Waiting for a new report after observation resumed."
                    + (reading.history.map { "\n\nPrevious report\n" + report($0) } ?? "")
            )
        case .future:
            ("Check clock", "clock", "The report is dated in the future. Check the clock and wait for a new report.")
        case .problem(let problem):
            switch problem {
            case .invalid:
                ("Invalid report", "exclamationmark.circle", "A hook input was invalid, incomplete or too large.")
            case .missingStart:
                ("Start missed", "clock", "Waiting for a session start or a new prompt. Check hook trust.")
            case .sequence:
                ("Out of sync", "arrow.triangle.2.circlepath", "Missing or conflicting events. Check the CLI.")
            case .conflict: ("Session changed", "bolt.slash", "The provider session changed. Observation stopped.")
            case .ended: ("Session ended", "stop.circle", report(.end))
            case .limit:
                ("Limit reached", "bolt.slash", "Reached the tracking limit. Observation stopped for this pane.")
            }
        case .signal(let kind):
            if let badge = reading.indicator.badge {
                (badge.title, badge.symbol, report(kind))
            } else if kind == .submitted {
                ("Prompt sent", "paperplane.fill", report(kind))
            } else {
                ("Listening", "antenna.radiowaves.left.and.right", report(kind))
            }
        }
    }

    private func detail(_ message: Message) -> String {
        let provider = session.program.rawValue
        guard session.observation == .hooks else {
            return "\(provider) · \(message.detail) \(session.program.hookSetup)"
        }
        let scope = session.program == .codex ? "Turn hooks, local receipt time." : "Session hooks, no turn ID."
        let time =
            reading.observed.map { " Last report at \($0.formatted(date: .abbreviated, time: .standard))." } ?? ""
        return "\(provider) · \(message.detail)\n\n\(scope)\(time) "
            + "Status follows hook reports. A missed report can leave it out of date.\n\n"
            + "\(session.program.hookSetup) Start a new session without hooks to opt out."
    }

    var body: some View {
        let message = message
        let detail = detail(message)
        let color = prominence == .increased ? Color.white : reading.indicator.tint
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: message.symbol).foregroundStyle(color)
                if !compact || reading.indicator != .quiet { Text(message.title) }
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(color.opacity(0.13), in: Capsule())
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(message.title)
            .accessibilityHint(detail)
            if !compact {
                if let date = reading.observed {
                    ViewThatFits(in: .horizontal) {
                        Text("Last hook at \(date, style: .time)")
                        Text(date, style: .time)
                        Color.clear.frame(width: 0, height: 0)
                    }
                    .monospacedDigit().foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button {
                    showingDetails.toggle()
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Label("Activity Details", systemImage: "info.circle")
                        Image(systemName: "info.circle")
                    }
                }
                .accessibilityLabel("Activity Details")
                .buttonStyle(.borderless).layoutPriority(1)
                .popover(isPresented: $showingDetails) {
                    Text(verbatim: detail).font(.callout).padding(16).frame(width: 330)
                }
            }
        }
        .font(.caption)
        .help(detail)
    }
}
