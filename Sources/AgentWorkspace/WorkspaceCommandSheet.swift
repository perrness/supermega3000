import SwiftUI

enum WorkspaceIntent: Equatable {
    case command(WorkspaceCommand)
    case repositorySession(WorkspaceTask)
    case launch(TerminalController.LaunchRequest)
    case session(UUID)
    case sessionAction(WorkspaceCommand, UUID, pane: UUID)
    case task(WorkspaceTask)
    case taskAction(WorkspaceCommand, WorkspaceTask, pane: UUID)
    case pane(UUID)
    case paneAction(WorkspaceCommand, UUID)
    case tab(session: UUID, id: UInt32, pane: UUID)
    case closeTab(session: UUID, id: UInt32, pane: UUID)
}

struct WorkspaceCommandEntry: Identifiable {
    enum ID: Hashable {
        case command(WorkspaceCommand), session(UUID), task(WorkspaceTask), pane(UUID), tab(UUID, UInt32)
    }

    let id: ID
    let intent: WorkspaceIntent
    let title: String
    let detail: String
    var shortcut = ""

    static func sessionDestination(_ labels: RunningSessionLabel, branch: String?, position: Int) -> Self {
        let session = labels.session
        let detail = [labels.task, session.directory.path, branch, String(session.id.uuidString.prefix(6))]
            .compactMap { $0 }.joined(separator: " · ")
        return Self(
            id: .session(session.id), intent: .session(session.id),
            title: "Go to Session · \(labels.nameAndProgram)", detail: detail,
            shortcut: position <= 9 ? WorkspaceCommand.numbered(.session, position).hint : "")
    }

    static func matching(_ query: String, in entries: [Self]) -> [Self] {
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return entries }
        let phrase = words.joined(separator: " ")
        var exact: [Self] = [], destinations: [Self] = [], actions: [Self] = []
        for entry in entries {
            let alias: String
            if case .command(let command) = entry.id { alias = command.searchAlias } else { alias = "" }
            let text = "\(entry.title) \(entry.detail) \(entry.shortcut) \(alias)"
            guard words.allSatisfy({ text.localizedStandardContains(String($0)) }) else { continue }
            if entry.title.localizedStandardCompare(phrase) == .orderedSame
                || alias.localizedStandardCompare(phrase) == .orderedSame
            {
                exact.append(entry)
            } else if case .command = entry.id {
                actions.append(entry)
            } else {
                destinations.append(entry)
            }
        }
        return exact + destinations + actions
    }

    static func current(_ selection: Self?, in entries: [Self]) -> Self? {
        guard let selection else { return nil }
        return entries.first { $0.id == selection.id && $0.intent == selection.intent }
    }
}

struct WorkspaceCommandSheet: View {
    let entries: [WorkspaceCommandEntry]
    let run: (WorkspaceCommandEntry) -> Void
    let dismiss: () -> Void
    @ViewState private var query = ""
    @ViewState private var selected: WorkspaceCommandEntry?

    private var results: [WorkspaceCommandEntry] { WorkspaceCommandEntry.matching(query, in: entries) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Command Menu").font(.headline).accessibilityAddTraits(.isHeader)
            ShortcutSearchField(
                text: $query, placeholder: "Search commands, sessions, tabs, issues and tasks",
                handleKey: handleKey)
            ScrollViewReader { scroll in
                ScrollView {
                    if results.isEmpty {
                        ContentUnavailableView.search(text: query)
                    } else {
                        LazyVStack(spacing: 2) {
                            ForEach(results) { entry in
                                Button {
                                    run(entry)
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(verbatim: entry.title).fontWeight(.medium)
                                                .lineLimit(2).truncationMode(.tail)
                                            if !entry.detail.isEmpty {
                                                Text(verbatim: entry.detail).font(.caption).foregroundStyle(.secondary)
                                                    .lineLimit(1).truncationMode(.middle)
                                            }
                                        }
                                        Spacer()
                                        Text(verbatim: entry.shortcut)
                                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                                    }
                                    .padding(.vertical, 7).padding(.horizontal, 9)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        selected?.id == entry.id && selected?.intent == entry.intent
                                            ? Color.accentColor.opacity(0.18) : .clear,
                                        in: RoundedRectangle(cornerRadius: 6)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(
                                    selected?.id == entry.id && selected?.intent == entry.intent ? .isSelected : []
                                )
                                .id(entry.id)
                            }
                        }
                    }
                }
                .onChange(of: selected?.id) { _, id in
                    if let id { scroll.scrollTo(id) }
                }
            }
            HStack {
                Text("↑ ↓  Select     ↩  Run").foregroundStyle(.secondary).font(.caption)
                Spacer()
                Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 610, height: 400)
        .onChange(of: query, initial: true) { selected = results.first }
    }

    private func handleKey(_ selector: Selector) -> Bool {
        let entries = results
        switch selector {
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
            let current = entries.firstIndex { $0.id == selected?.id && $0.intent == selected?.intent }
            let direction: WorkspaceCommand.Direction =
                selector == #selector(NSResponder.moveUp(_:)) ? .previous : .next
            selected = direction.item(in: entries, current: current)
        case #selector(NSResponder.insertNewline(_:)):
            if let entry = WorkspaceCommandEntry.current(selected, in: entries) { run(entry) }
        case #selector(NSResponder.cancelOperation(_:)):
            dismiss()
        default:
            return false
        }
        return true
    }
}

// The AppKit editing delegate sees semantic keys after text input handling, so
// ordinary field editing, shortcuts and IME stay with the field editor.
struct ShortcutSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    var handleKey: (Selector) -> Bool = { _ in false }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var field: ShortcutSearchField

        init(_ field: ShortcutSearchField) { self.field = field }

        func controlTextDidChange(_ notification: Notification) {
            if let search = notification.object as? NSTextField { field.text = search.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            return field.handleKey(commandSelector)
        }
    }

    final class Field: NSTextField {
        private var claimedFocus = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard !claimedFocus, let window else { return }
            claimedFocus = true
            window.initialFirstResponder = self
            window.makeFirstResponder(self)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let view = Field()
        view.placeholderString = placeholder
        view.isBezeled = true
        view.bezelStyle = .roundedBezel
        view.isEditable = true
        view.isSelectable = true
        view.lineBreakMode = .byTruncatingTail
        view.usesSingleLineMode = true
        view.isAutomaticTextCompletionEnabled = false
        view.delegate = context.coordinator
        view.setAccessibilityLabel(placeholder)
        return view
    }

    func updateNSView(_ view: Field, context: Context) {
        context.coordinator.field = self
        if view.stringValue != text { view.stringValue = text }
    }
}
