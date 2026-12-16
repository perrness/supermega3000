import SwiftUI

struct RunningSessionRow: View {
    let session: WorkspaceSession
    let reading: AgentReading
    let context: String
    let connection: String
    let attachedHere: Bool
    @Environment(\.backgroundProminence) private var prominence

    private var symbol: String {
        switch session.program {
        case .shell: "terminal"
        case .codex: "chevron.left.forwardslash.chevron.right"
        case .copilot: "sparkles"
        }
    }

    @ViewBuilder private var activity: some View {
        if session.program != .shell {
            AgentActivityView(session: session, reading: reading, compact: true)
        }
    }

    private func heading(_ name: String, icon: Bool = true) -> some View {
        HStack(spacing: 4) {
            Group {
                if icon { Label(name, systemImage: symbol) } else { Text(name) }
            }
            .accessibilityLabel(session.program.rawValue)
            Spacer(minLength: 0)
            activity
        }
    }

    private var heading: some View {
        let name = session.program.rawValue
        let short = session.program == .copilot ? "Copilot" : name
        return ViewThatFits(in: .horizontal) {
            heading(name)
            if short != name { heading(short) }
            heading(short, icon: false)
            VStack(alignment: .leading, spacing: 4) {
                Label(name, systemImage: symbol)
                activity
            }
        }
        .labelStyle(.titleAndIcon)
        .font(.callout.weight(.semibold))
    }

    private var location: some View {
        HStack(spacing: 4) {
            Text(verbatim: context)
                .truncationMode(session.task.isRepository ? .middle : .tail)
                .help("\(context)\n\(session.directory.path)")
            if let step = session.workflowStep {
                Spacer(minLength: 0)
                HStack(spacing: 3) {
                    Image(systemName: "pin.fill")
                    Text(step.title)
                }
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(.quaternary, in: Capsule())
                .fixedSize()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Workflow: \(step.title)")
            }
        }
        .font(.caption)
    }

    private var metadata: some View {
        HStack(spacing: 5) {
            Image(systemName: attachedHere ? "circle.fill" : "circle")
                .font(.system(size: 6)).accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                Text(connection)
                if attachedHere {
                    Text(session.clients > 1 ? "Here + \(session.clients - 1)" : "Here")
                }
            }
            .accessibilityLabel(connection)
            Divider().frame(height: 9)
            Text(verbatim: String(session.id.uuidString.prefix(6)))
                .font(.system(.caption2, design: .monospaced)).fixedSize()
            Spacer(minLength: 0)
            if let date = reading.observed {
                ViewThatFits(in: .horizontal) {
                    Text(date, style: .time).monospacedDigit()
                    Color.clear.frame(width: 0, height: 0)
                }
                .layoutPriority(1)
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    var body: some View {
        let tint = prominence == .increased ? Color.white : reading.indicator.tint
        VStack(alignment: .leading, spacing: 4) {
            heading
            location
            metadata
        }
        .lineLimit(1)
        .foregroundStyle(prominence == .increased ? Color.white : .primary)
        .padding(.vertical, 7).padding(.horizontal, 10)
        .background(
            LinearGradient(
                colors: [tint.opacity(0.11), tint.opacity(0.03)], startPoint: .leading, endPoint: .trailing),
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay(alignment: .leading) {
            SessionRail(tint: tint, working: reading.indicator == .working)
                .frame(width: 3).padding(.vertical, 7)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .padding(.vertical, 2)
    }
}

private struct SessionRail: View {
    let tint: Color
    let working: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let moving = working && !reduceMotion && scenePhase != .background
        Capsule()
            .fill(tint.opacity(moving ? 0.3 : 0.8))
            .overlay {
                if moving {
                    GeometryReader { bounds in
                        let length = bounds.size.height * 0.4
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [tint.opacity(0), tint, .white, tint, tint.opacity(0)],
                                    startPoint: .top, endPoint: .bottom)
                            )
                            .frame(height: length)
                            .shadow(color: tint, radius: 3)
                            .phaseAnimator([false, true]) { light, down in
                                light.offset(y: down ? bounds.size.height - length : 0)
                            } animation: { _ in
                                .easeInOut(duration: 1.3)
                            }
                    }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
