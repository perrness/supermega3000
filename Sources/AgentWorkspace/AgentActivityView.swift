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

struct AgentActivityView: View {
    static let privacy =
        "Hooks may receive prompts, tool inputs and replies. Only status, timestamps and IDs are kept on this Mac. "
        + "Provider IDs are hashed. No terminal input or workflow decisions."

    let session: WorkspaceSession
    let reading: AgentReading
    var compact = false
    @ViewState private var showingDetails = false

    private var attention: Bool {
        switch reading.state {
        case .signal(.permissionCheck), .signal(.permissionPrompt), .signal(.question), .signal(.error),
            .signal(.requestFailed):
            true
        default: false
        }
    }

    private var message: (title: String, detail: String) {
        switch reading.state {
        case .off:
            ("Activity off", "No Agent Workspace hooks for this session. Choose Observe activity on a new session.")
        case .unsupported:
            (
                "Hooks unavailable",
                "Could not confirm CLI version and options. Started without app hooks. "
                    + (session.program == .codex ? "Check Codex 0.177.4+ (0.x)." : "Check Copilot 1.0.126+ (1.x).")
            )
        case .unavailable:
            if session.observation == .hooks {
                (
                    "Unknown: unavailable",
                    "Cannot confirm the session or read a continuous hook record. "
                        + "Refresh Sessions. If this persists, check storage access and start a new session."
                )
            } else {
                (
                    "Hooks unavailable",
                    "No recognized hook setup. Check the app path and storage access before starting again."
                )
            }
        case .listening:
            ("Unknown: no events", "No supported session start yet. Check hook trust, policy and CLI settings.")
        case .previous:
            ("Unknown: earlier event", "The last event predates this observation. A fresh signal is needed.")
        case .stale:
            ("Unknown: stale", "The latest event is too old or the clock changed. Check the CLI directly.")
        case .problem(let problem):
            switch problem {
            case .invalid: ("Unknown", "A hook input was invalid, incomplete or too large.")
            case .missingStart: ("Unknown", "No matching session start. Check hook trust before a new launch.")
            case .sequence: ("Unknown", "Missing or conflicting events. Check the CLI for the current turn.")
            case .conflict: ("Unknown", "Provider session changed. Observation stopped for this pane.")
            case .ended: ("Unknown", "The provider session ended. The terminal can still be running.")
            case .limit: ("Unknown", "Reached the tracking limit. Observation stopped for this pane.")
            }
        case .signal(let kind):
            switch kind {
            case .start: ("Unknown: started", "SessionStart received. No evidence of work yet.")
            case .working: ("Working", "PreModelRequest: a main-turn model request started.")
            case .permissionCheck:
                ("Permission check", "PermissionRequest: the CLI checked access. It may not need an answer.")
            case .requestEnded:
                ("Unknown: request ended", "PostModelRequest: one request completed. No turn stop reported.")
            case .requestFailed: ("Request failed", "PostModelRequest: one request failed. The CLI may retry.")
            case .requestCancelled: ("Request cancelled", "PostModelRequest: one request was cancelled, not the task.")
            case .interrupted: ("Turn interrupted", "Interrupt: the active Codex turn was interrupted.")
            case .submitted: ("Prompt submitted", "userPromptSubmitted: the prompt may still be queued.")
            case .permissionPrompt: ("Permission requested", "Notification: check the CLI for a permission prompt.")
            case .question: ("Input requested", "Notification: check the CLI for a question.")
            case .error: ("Error reported", "errorOccurred: the CLI reported an error. It may recover.")
            case .stop:
                (
                    "Turn stop reported",
                    (session.program == .codex ? "Stop" : "agentStop")
                        + ": the agent may continue. Inspect the work or use Workflow > Results > Check Results."
                )
            case .end: ("Unknown", "Session ended.")
            }
        }
    }

    private var detail: String {
        let provider = session.program.rawValue
        guard session.observation == .hooks else {
            return "\(provider): \(message.detail) \(session.program.hookSetup)"
        }
        let scope = session.program == .codex ? "Turn hooks, local receipt time." : "Session hooks, no turn ID."
        let time =
            reading.observed.map { " Last accepted: \($0.formatted(date: .abbreviated, time: .standard))." } ?? ""
        return "\(provider): \(message.detail)\n\n\(scope)\(time) Partial; reports expire after 90 seconds. "
            + "Requests may already be answered. No workflow link or proof of success.\n\n"
            + "\(session.program.hookSetup) Start a new session without hooks to opt out."
    }

    var body: some View {
        HStack(spacing: 6) {
            Label(message.title, systemImage: attention ? "exclamationmark.bubble" : "waveform.path.ecg")
                .fontWeight(attention ? .semibold : .regular)
                .accessibilityHint(detail)
            if let date = reading.observed {
                Text(date, style: .time).monospacedDigit().foregroundStyle(.secondary)
            }
            if !compact {
                if session.observation == .hooks { Text("Partial hook reports").foregroundStyle(.secondary) }
                Spacer()
                Button("Activity Details") { showingDetails.toggle() }
                    .buttonStyle(.borderless)
                    .popover(isPresented: $showingDetails) {
                        Text(verbatim: detail).font(.callout).padding(16).frame(width: 330)
                    }
            }
        }
        .font(.caption)
        .help(detail)
    }
}
