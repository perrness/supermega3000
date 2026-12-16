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
    var tint: Color {
        switch self {
        case .working: .blue
        case .attention: .orange
        case .done: .teal
        case .failed: .red
        case .paused: .purple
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

    private func signal(_ kind: AgentEvent.Kind) -> Message {
        switch kind {
        case .start: ("Started", "power", "SessionStart: the CLI started. No work has been reported yet.")
        case .submitted:
            ("Prompt sent", "paperplane.fill", "The CLI received a prompt. It may still be queued.")
        case .processing:
            ("Processing", "waveform", "userPromptTransformed: Copilot prepared a prompt for the model.")
        case .working: ("Working", "waveform", "PreModelRequest: Codex started a model request.")
        case .toolUse: ("Using tool", "hammer.fill", "PreToolUse: Codex is starting a tool call.")
        case .toolResult:
            ("Tool activity", "hammer.fill", "PostToolUse: a tool returned a result. The turn may continue.")
        case .toolFailed:
            ("Tool failed", "exclamationmark.triangle.fill", "postToolUseFailure: a tool failed. Copilot may retry.")
        case .permissionCheck:
            ("Access check", "lock.fill", "PermissionRequest: Codex checked access. It may not need an answer.")
        case .permissionPrompt:
            ("Needs approval", "hand.raised.fill", "Copilot reported a permission prompt. Check the terminal.")
        case .question:
            (
                "Needs input", "questionmark.bubble.fill",
                (session.program == .codex ? "PreToolUse" : "Notification") + ": check the terminal for a question."
            )
        case .inputReturned:
            ("Input returned", "bubble.left", "postToolUse: Copilot's input dialog returned a result.")
        case .requestEnded:
            ("Model replied", "text.bubble", "PostModelRequest: one request completed, not necessarily the turn.")
        case .requestFailed:
            ("Request failed", "exclamationmark.triangle.fill", "PostModelRequest: a request failed. Codex may retry.")
        case .requestCancelled:
            ("Call cancelled", "xmark.circle", "PostModelRequest: one request was cancelled, not the task.")
        case .interrupted: ("Interrupted", "pause.circle.fill", "Interrupt: the active Codex turn was interrupted.")
        case .error:
            (
                "Error reported", "exclamationmark.triangle.fill",
                "errorOccurred: Copilot reported an error. It may recover."
            )
        case .stop:
            (
                "Turn done", "checkmark.circle.fill",
                (session.program == .codex ? "Stop" : "agentStop")
                    + ": the CLI reported a turn ending. Other hooks may continue it. Inspect the work in the terminal."
            )
        case .end: ("Session ended", "stop.circle", "The provider session ended. The terminal can still be running.")
        }
    }

    private var message: Message {
        if let history = reading.history {
            let report = signal(history)
            let reason = reading.state == .stale ? "Over 90 seconds old." : "From an earlier observation."
            return ("Last: \(report.title)", report.symbol, "\(reason) Not a live status. \(report.detail)")
        }
        return switch reading.state {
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
        case .previous, .stale:
            ("No fresh signal", "clock", "Check the clock and wait for another hook report.")
        case .problem(let problem):
            switch problem {
            case .invalid:
                ("Invalid report", "exclamationmark.circle", "A hook input was invalid, incomplete or too large.")
            case .missingStart:
                ("Start missed", "clock", "Waiting for a session start or a new prompt. Check hook trust.")
            case .sequence:
                ("Out of sync", "arrow.triangle.2.circlepath", "Missing or conflicting events. Check the CLI.")
            case .conflict: ("Session changed", "bolt.slash", "The provider session changed. Observation stopped.")
            case .ended: signal(.end)
            case .limit:
                ("Limit reached", "bolt.slash", "Reached the tracking limit. Observation stopped for this pane.")
            }
        case .signal(let kind): signal(kind)
        }
    }

    private func detail(_ message: Message) -> String {
        let provider = session.program.rawValue
        guard session.observation == .hooks else {
            return "\(provider): \(message.detail) \(session.program.hookSetup)"
        }
        let scope = session.program == .codex ? "Turn hooks, local receipt time." : "Session hooks, no turn ID."
        let time =
            reading.observed.map { " Last accepted: \($0.formatted(date: .abbreviated, time: .standard))." } ?? ""
        return "\(provider): \(message.detail)\n\n\(scope)\(time) Partial reports become history after 90 seconds. "
            + "Requests may already be answered. No workflow link or proof of success.\n\n"
            + "\(session.program.hookSetup) Start a new session without hooks to opt out."
    }

    var body: some View {
        let message = message
        let detail = detail(message)
        let color = prominence == .increased ? Color.white : reading.indicator.tint
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: message.symbol).foregroundStyle(color)
                Text(message.title)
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
