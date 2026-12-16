import SwiftUI

struct RunningSessionRow<Actions: View>: View {
    let session: WorkspaceSession
    let reading: AgentReading
    let reportingTab: TerminalTab?
    private var program: Program { reportingTab?.agent?.program ?? session.program }
    let folder: String
    let issueKey: String?
    let branch: String?
    let connection: String
    let attachedHere: Bool
    let rename: (String) -> Void
    @ViewBuilder let actions: () -> Actions
    @Environment(\.backgroundProminence) private var prominence
    @ViewState private var hovering = false
    @ViewState private var renaming = false
    @ViewState private var draft = ""
    @FocusState private var naming: Bool

    private var symbol: String {
        switch program {
        case .shell: "terminal"
        case .codex: "chevron.left.forwardslash.chevron.right"
        case .copilot: "sparkles"
        }
    }

    @ViewBuilder private var activity: some View {
        if program != .shell || reading.state == .unavailable {
            AgentActivityView(session: session, reading: reading, reportingTab: reportingTab)
        }
    }

    private func title(_ name: String, icon: Bool = true) -> some View {
        HStack(spacing: 4) {
            Group {
                if icon { Label(name, systemImage: symbol) } else { Text(verbatim: name) }
            }
            .truncationMode(.middle)
            .accessibilityLabel(session.customName.map { "\($0) (\(program.title))" } ?? program.title)
            .help(session.customName.map { "\($0) (\(program.title))" } ?? program.title)
            Button("Rename Session", systemImage: "pencil", action: editName)
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Rename Session")
                .opacity(hovering || prominence == .increased ? 1 : 0)
        }
    }

    private func heading(_ name: String, icon: Bool = true) -> some View {
        HStack(spacing: 4) {
            title(name, icon: icon)
            Spacer(minLength: 0)
            activity
        }
    }

    private var heading: some View {
        let name = session.customName ?? program.title
        let short = session.customName == nil && program == .copilot ? "Copilot" : name
        return ViewThatFits(in: .horizontal) {
            heading(name)
            if short != name { heading(short) }
            if session.customName == nil { heading(short, icon: false) }
            VStack(alignment: .leading, spacing: 4) {
                title(name)
                activity
            }
        }
        .labelStyle(.titleAndIcon)
        .font(.callout.weight(.semibold))
    }

    private func editName() {
        draft = session.customName ?? ""
        renaming = true
    }

    private func saveName(_ name: String) {
        renaming = false
        if name != (session.customName ?? "") { rename(name) }
    }

    private var nameEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Session name").font(.headline)
                Spacer()
                Text("\(session.program.title) · \(session.id.uuidString.prefix(6))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            TextField("Session name", text: $draft, prompt: Text(session.program.title))
                .textFieldStyle(.roundedBorder).disableAutocorrection(true)
                .focused($naming).onAppear { naming = true }
                .onSubmit { saveName(draft) }
                .onExitCommand { renaming = false }
            HStack {
                if session.customName != nil {
                    Button("Use Default") { saveName("") }.buttonStyle(.borderless)
                }
                Spacer()
                Button("Cancel") { renaming = false }.keyboardShortcut(.cancelAction)
                Button("Save") { saveName(draft) }.buttonStyle(.borderedProminent)
            }
        }
        .padding(14).frame(width: 300)
    }

    private func branchLabel(_ name: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.triangle.branch")
            Text(verbatim: name).truncationMode(.middle)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Branch: \(name)")
        .help(name)
    }

    private func location(inlineBranch: String? = nil) -> some View {
        HStack(spacing: 5) {
            if !session.task.isRepository {
                Text(verbatim: issueKey ?? session.task.shortLabel)
                    .fontWeight(.semibold).monospacedDigit()
                    .layoutPriority(2)
                Text("·").foregroundStyle(.secondary)
            }
            Text(verbatim: folder)
                .truncationMode(.middle)
                .help(session.directory.path)
                .layoutPriority(1)
            if let inlineBranch { branchLabel(inlineBranch).padding(.leading, 3) }
            if let step = session.workflowStep {
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 3) {
                        Image(systemName: "pin.fill")
                        Text(step.title)
                    }
                    Image(systemName: "pin.fill")
                }
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(.quaternary, in: Capsule())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Workflow: \(step.title)")
                .help("Workflow: \(step.title)")
            }
        }
    }

    private var context: some View {
        ViewThatFits(in: .horizontal) {
            if let branch { location(inlineBranch: branch) }
            VStack(alignment: .leading, spacing: 4) {
                location()
                if let branch { branchLabel(branch) }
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
            .layoutPriority(1)
            Divider().frame(height: 9)
            Text(verbatim: String(session.id.uuidString.prefix(6)))
                .font(.system(.caption2, design: .monospaced)).fixedSize()
            Spacer(minLength: 0)
            if let date = reading.observed {
                ViewThatFits(in: .horizontal) {
                    Text(date, style: .time).monospacedDigit()
                    Color.clear.frame(width: 0, height: 0)
                }
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    var body: some View {
        let tint = prominence == .increased ? Color.white : reading.indicator.tint
        VStack(alignment: .leading, spacing: 4) {
            heading
            context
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
                .padding(.vertical, 7)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Rename Session", editName)
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Rename Session...", systemImage: "pencil", action: editName)
            actions()
        }
        .popover(isPresented: $renaming, arrowEdge: .trailing) { nameEditor }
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
            .fill(tint.opacity(moving ? 0.24 : 0.8))
            .frame(width: working ? 4 : 3)
            .overlay {
                if moving {
                    GeometryReader { bounds in
                        let length = bounds.size.height * 0.36
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [tint.opacity(0), tint, tint, .white, tint, tint, tint.opacity(0)],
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
