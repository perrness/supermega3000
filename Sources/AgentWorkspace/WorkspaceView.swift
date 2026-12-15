import SwiftUI

// Select the property wrapper on SDKs whose Command Line Tools omit the @State macro plugin.
private typealias ViewState<Value> = SwiftUI.State<Value>

private struct LocalTask: Identifiable, Hashable {
    let id: String
    let title: String

    static let examples = [
        LocalTask(id: "LOCAL-01", title: "Explore the codebase"),
        LocalTask(id: "LOCAL-02", title: "Investigate a bug"),
        LocalTask(id: "LOCAL-03", title: "Try a change"),
    ]
}

struct WorkspaceView: View {
    @Bindable var terminal: TerminalController
    @ViewState private var selection = LocalTask.examples.first
    @ViewState private var confirmStop = false

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section("Local placeholders") {
                    ForEach(LocalTask.examples) { task in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(task.id).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text(task.title).lineLimit(2)
                        }
                        .padding(.vertical, 5)
                        .tag(task)
                    }
                }
            }
            .navigationTitle("Agent Workspace")
            .navigationSplitViewColumnWidth(min: 185, ideal: 230, max: 320)
        } detail: {
            VStack(spacing: 0) {
                controls
                Divider()
                if let error = terminal.errorMessage { errorBar(error) }
                TerminalView(terminal: terminal)
                    .overlay {
                        if terminal.phase == .idle || terminal.phase == .starting {
                            emptyTerminal
                        }
                    }
                Divider()
                statusBar
            }
            .navigationTitle(selection?.title ?? "Workspace")
            .frame(minWidth: 630, minHeight: 420)
        }
        .confirmationDialog("Stop this session?", isPresented: $confirmStop) {
            Button("Stop Session", role: .destructive) { Task { await terminal.stop() } }
        } message: {
            Text("This ends the tmux session for all attached terminals. Close the window instead to keep it running.")
        }
    }

    private var controls: some View {
        HStack(spacing: 14) {
            Button(action: chooseFolder) {
                Label(terminal.directory.path(percentEncoded: false), systemImage: "folder")
                    .lineLimit(1).truncationMode(.middle)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("o")
            .help("Choose working directory")
            .disabled(terminal.busy)
            Spacer(minLength: 0)
            Picker("Program", selection: $terminal.program) {
                ForEach(Program.allCases, id: \.self) { program in
                    Text(program.rawValue).tag(program)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .disabled(terminal.busy)
            if terminal.phase == .attached || terminal.phase == .stopping {
                Button("Stop", systemImage: "stop.fill", role: .destructive) { confirmStop = true }
                    .disabled(terminal.phase == .stopping)
            } else {
                Button("Start", systemImage: "play.fill") { Task { await terminal.start() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!terminal.canStart)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var emptyTerminal: some View {
        VStack(spacing: 10) {
            if terminal.phase == .starting {
                ProgressView().controlSize(.small)
                Text("Starting \(terminal.program.rawValue)...")
            } else {
                Image(systemName: "terminal").font(.system(size: 32, weight: .light))
                Text("Start \(terminal.program.rawValue)").font(.headline)
                Text("Choose a working directory, then press Command-Return.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            switch terminal.phase {
            case .attached:
                Label("Attached", systemImage: "terminal")
                Text("Option-drag to select")
                Text("Closing detaches")
            case .disconnected:
                Text("Client disconnected")
            case .stopping:
                Text("Stopping...")
            case .starting:
                Text("Starting...")
            case .idle:
                Text(terminal.size == nil ? "Loading terminal..." : "Ready")
            }
            Spacer()
            if let launch = terminal.launch {
                Button(terminal.phase == .attached ? "Copy Attach Command" : "Copy Last Attach Command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(launch.attachCommand, forType: .string)
                }
                .buttonStyle(.borderless)
                .help("Use in another terminal while the tmux session exists")
            }
            if let size = terminal.size {
                Text("\(size.columns) x \(size.rows)").monospacedDigit()
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .frame(height: 30)
    }

    private func errorBar(_ message: String) -> some View {
        HStack {
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.primary)
            Spacer()
            if terminal.needsReload {
                Button("Reload Terminal") { terminal.reload() }
            } else {
                Button("Dismiss", systemImage: "xmark") { terminal.errorMessage = nil }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
            }
        }
        .padding(12)
        .background(.orange.opacity(0.12))
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = terminal.directory
        panel.prompt = "Choose"
        guard let window = NSApp.keyWindow else { return }
        panel.beginSheetModal(for: window) { result in
            if result == .OK, let url = panel.url { terminal.directory = url }
        }
    }
}
