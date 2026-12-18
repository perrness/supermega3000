import SwiftUI

struct RunningSessionLabel {
    let session: WorkspaceSession
    let reportingTab: TerminalTab?
    let issueKey: String?

    var program: Program { reportingTab?.agent?.program ?? session.program }
    var name: String { session.customName ?? program.title }
    var nameAndProgram: String { session.customName.map { "\($0) (\(program.title))" } ?? program.title }
    var task: String? { session.task.isRepository ? nil : (issueKey ?? session.task.shortLabel) }
}

struct RunningSessionRow<Actions: View>: View {
    let session: WorkspaceSession
    let reading: AgentReading
    let reportingTab: TerminalTab?
    private var labels: RunningSessionLabel { RunningSessionLabel(session: session, reportingTab: reportingTab, issueKey: issueKey) }
    private var program: Program { labels.program }
    let folder: String
    let issueKey: String?
    let branch: String?
    let connection: String
    let attachedHere: Bool
    var sessionActivity: SessionActivity? = nil
    let rename: (String) -> Void
    @ViewBuilder let actions: () -> Actions
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.workspacePalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var hovering = false
    @ViewState private var renaming = false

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
            .accessibilityLabel(labels.nameAndProgram)
            .help(labels.nameAndProgram)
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
        let name = labels.name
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

    private func editName() { renaming = true }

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
            if let task = labels.task {
                Text(verbatim: task)
                    .fontWeight(.semibold).monospacedDigit()
                    .layoutPriority(2)
                Text("·").foregroundStyle(.secondary)
            }
            Text(verbatim: folder)
                .truncationMode(.middle)
                .help(session.directory.path)
                .layoutPriority(1)
            if let inlineBranch { branchLabel(inlineBranch).padding(.leading, 3) }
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
        let working = reading.indicator == .working
        let tint = prominence == .increased ? Color.white : reading.indicator.tint(in: palette)
        let card = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 4) {
                heading
                context
                metadata
            }
            .accessibilityElement(children: .combine)
            if let sessionActivity, !sessionActivity.specialists.isEmpty || !sessionActivity.apps.isEmpty
                || !sessionActivity.reviewLocations.isEmpty {
                SessionActivityButton(session: session, activity: sessionActivity)
            }
        }
        .lineLimit(1)
        .foregroundStyle(prominence == .increased ? Color.white : .primary)
        .padding(.vertical, 7).padding(.horizontal, 10)
        .background {
            card.fill(.primary.opacity(hovering ? 0.08 : 0.035))
            if working {
                card.fill(palette.spectrum.opacity(0.12))
            } else {
                card.fill(LinearGradient(colors: [tint.opacity(0.10), .clear],
                    startPoint: .leading, endPoint: .trailing))
            }
        }
        .overlay {
            if working {
                WorkingOutline()
            } else {
                card.strokeBorder(tint.opacity(hovering ? 0.5 : 0.22), lineWidth: 1)
                    .overlay(alignment: .leading) {
                        Capsule().fill(tint.opacity(0.85)).frame(width: 3).padding(.vertical, 9)
                    }
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: hovering)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Rename Session", editName)
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Rename Session...", systemImage: "pencil", action: editName)
            actions()
        }
        .popover(isPresented: $renaming, arrowEdge: .trailing) {
            SessionNameEditor(session: session, rename: rename) { renaming = false }
        }
        .padding(.vertical, 2)
    }
}


struct SessionNameEditor: View {
    let session: WorkspaceSession
    let rename: (String) -> Void
    let dismiss: () -> Void
    @ViewState private var draft = ""
    @FocusState private var naming: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Session name").font(.headline)
                Spacer()
                Text("\(session.program.title) · \(session.id.uuidString.prefix(6))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            TextField("Session name", text: $draft, prompt: Text(session.program.title))
                .textFieldStyle(.roundedBorder).disableAutocorrection(true)
                .focused($naming).onAppear {
                    draft = session.customName ?? ""
                    naming = true
                }
                .onSubmit { saveName(draft) }
                .onExitCommand(perform: dismiss)
            HStack {
                if session.customName != nil {
                    Button("Use Default") { saveName("") }.buttonStyle(.borderless)
                }
                Spacer()
                Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
                Button("Save") { saveName(draft) }.buttonStyle(.borderedProminent)
            }
        }
        .padding(14).frame(width: 300)
    }

    private func saveName(_ name: String) {
        dismiss()
        if name != (session.customName ?? "") { rename(name) }
    }
}
