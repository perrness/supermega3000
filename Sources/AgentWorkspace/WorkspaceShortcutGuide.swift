import SwiftUI

enum ContextShortcut {
    static let previousFile = WorkspaceShortcut(.upArrow, [.option, .command], label: "↑")
    static let nextFile = WorkspaceShortcut(.downArrow, [.option, .command], label: "↓")
    static let markViewed = WorkspaceShortcut(.return, [.shift, .command], label: "↩")
    static let wrap = WorkspaceShortcut("z", .option)
    static let find = WorkspaceShortcut("f")
    static let nextMatch = WorkspaceShortcut("g")
    static let previousMatch = WorkspaceShortcut("g", [.shift, .command])
    static let refreshReview = WorkspaceShortcut("r")
    static let reviewActions = WorkspaceShortcut("l", [.shift, .command])
    static let insertReference = WorkspaceShortcut("l")
    static let latestMain = WorkspaceShortcut("n", [.shift, .command])
    static let cut = WorkspaceShortcut("x")
    static let copy = WorkspaceShortcut("c")
    static let paste = WorkspaceShortcut("v")
    static let selectAll = WorkspaceShortcut("a")
    static let closeWindow = WorkspaceShortcut("w")
    static let terminalNewline = WorkspaceShortcut(.return, .shift, label: "↩")
}

extension View {
    func workspaceShortcut(_ shortcut: WorkspaceShortcut?) -> some View {
        keyboardShortcut(shortcut.map { KeyboardShortcut($0.key, modifiers: $0.modifiers) })
    }
}

struct WorkspaceShortcutGuide: View {
    struct Row: Identifiable {
        let title: String
        let keys: String
        let detail: String
        var id: String { title }

        init(_ title: String, _ keys: String, _ detail: String = "") {
            self.title = title
            self.keys = keys
            self.detail = detail
        }

        init(_ command: WorkspaceCommand, _ detail: String = "") {
            self.init(command.title, command.hint, detail)
        }

        init(_ title: String, _ shortcut: WorkspaceShortcut, _ detail: String = "") {
            self.init(title, shortcut.label, detail)
        }

        static func numbers(_ kind: WorkspaceCommand.Kind, _ detail: String) -> Self {
            let first = WorkspaceCommand.numbered(kind, kind.numbers.lowerBound).hint
            return Row("Go to numbered \(kind.rawValue.lowercased())", "\(first)–\(kind.numbers.upperBound)", detail)
        }
    }

    let dismiss: () -> Void
    @ViewState private var query = ""
    @ViewState private var scrollIndex = 0

    private let groups: [(String, [Row])] = [
        (
            "Workspace",
            [
                Row(
                    .palette,
                    "Find actions and jump to any running session, available terminal tab, task or loaded issue. Use ↑ and ↓ to select, Return to run, or Escape to cancel."
                ),
                Row(.guide, "Open this guide from the Help menu."),
                Row(
                    .openRepository,
                    "Search by name or path. Press Return to resume the latest repository terminal or start a shell."),
                Row(.newSession), Row(.launch, "When a task is ready to launch."),
                Row(.resume, "When the selected session is detached outside Review."),
                Row(.refresh, "Outside Review."), Row(.review, "Open Review or go back to the terminal."),
                Row(
                    .library,
                    "Open Library and focus its search, or hide Library and return focus to the active terminal. From Review, open Library alongside the terminal."
                ),
                Row(
                    "Run Skill", WorkspaceCommand.palette.hint,
                    "Search for Run Skill, then search by skill name and preview the prompt."),
                Row(
                    "Analyze Project", WorkspaceCommand.palette.hint,
                    "Open Project Health. Use ⇧⌘Return to prepare an audit and ⌃⌘I to import the JSON report."),
                Row("Show or Hide Sidebar", "⌃⌘S", "Use the macOS View menu to toggle the sidebar."),
            ]
        ),
        (
            "Terminal tabs",
            [
                Row(.focus, "Send keyboard input to the active terminal. In Review this reveals the session panel."),
                Row(.newTab),
                Row.numbers(.tab, "Tabs are numbered from left to right in the active shell session."),
                Row(
                    .cycle(.tab, .previous),
                    "Use the arrow shortcut on any keyboard layout. The bracket shortcut is shown for a US keyboard."),
                Row(
                    .cycle(.tab, .next),
                    "Use the arrow shortcut on any keyboard layout. The bracket shortcut is shown for a US keyboard."),
            ]
        ),
        (
            "Running sessions",
            [
                Row.numbers(
                    .session,
                    "Running sessions are numbered in sidebar order. A session already on screen keeps its pane."),
                Row(.cycle(.session, .previous)), Row(.cycle(.session, .next)),
            ]
        ),
        (
            "Split panes",
            [
                Row(.split),
                Row.numbers(.pane, "Use the numbers in the split pane headers. Empty panes can be selected."),
                Row(.cycle(.pane, .previous)), Row(.cycle(.pane, .next)),
                Row(
                    "Change pane count or close the active pane", WorkspaceCommand.palette.hint,
                    "Search for Show 2 Panes, Show 3 Panes, Show 4 Panes or Close Active Pane. Closing a pane leaves its session running."
                ),
            ]
        ),
        (
            "Manage sessions and tabs",
            [
                Row(
                    "Close Tab, Stop Session, Restart Session", WorkspaceCommand.palette.hint,
                    "Find the action in the command menu. Each asks for confirmation."),
                Row(
                    "Refresh, resume or detach a session", WorkspaceCommand.palette.hint,
                    "Search for the action. Detaching leaves the session running."),
                Row(
                    "Rename Session and Copy Attach Command", WorkspaceCommand.palette.hint,
                    "Search by action name when a session is selected."),
                Row(
                    "Keep Awake", WorkspaceCommand.palette.hint,
                    "Search for Keep Awake and choose a duration, Until Quit, or Off."),
            ]
        ),
        (
            "Review",
            [
                Row("Refresh uncommitted changes", ContextShortcut.refreshReview, "Uses ⌘R while Review is open."),
                Row("Previous file", ContextShortcut.previousFile), Row("Next file", ContextShortcut.nextFile),
                Row("Mark viewed and advance", ContextShortcut.markViewed, "Advance to the next unviewed change."),
                Row("Toggle line wrapping", ContextShortcut.wrap), Row("Find in displayed lines", ContextShortcut.find),
                Row("Next match", ContextShortcut.nextMatch), Row("Previous match", ContextShortcut.previousMatch),
                Row(
                    "Open Review Actions", ContextShortcut.reviewActions,
                    "Focus the review code table and select lines."),
                Row(
                    "Add selected references to Chat", ContextShortcut.insertReference,
                    "Insert paths and line numbers without submitting."),
            ]
        ),
        (
            "Git",
            [
                Row(
                    "Show or Hide Git Options", WorkspaceCommand.palette.hint,
                    "Available when preparing to launch a terminal."),
                Row(
                    "Use Latest Main", ContextShortcut.latestMain,
                    "Available in the Git launch options when the checkout has a main branch and origin."),
            ]
        ),
        (
            "Editing and terminal input",
            [
                Row("Cut", ContextShortcut.cut, "When editing text."),
                Row("Copy", ContextShortcut.copy, "In the terminal, drag to select text, then press ⌘C."),
                Row("Paste Text", ContextShortcut.paste), Row("Select All", ContextShortcut.selectAll),
                Row(
                    "Paste an image in Codex or Copilot", "⌃V", "With an image copied, use the agent’s paste shortcut."),
                Row("Click or drag in a terminal app", "⌥ + Click or Drag"),
                Row(
                    "Insert a newline in agent chat", ContextShortcut.terminalNewline,
                    "When Codex or Copilot has the terminal foreground."),
                Row(
                    "Close Window", ContextShortcut.closeWindow,
                    "Detaches this window’s terminals so the sessions can be resumed."),
            ]
        ),
    ]

    var body: some View {
        let words = query.split(whereSeparator: \.isWhitespace)
        let matches = groups.map { group, rows in
            (
                group,
                rows.filter { row in
                    let text = "\(group) \(row.title) \(row.detail) \(row.keys)"
                    return words.allSatisfy { text.localizedStandardContains(String($0)) }
                }
            )
        }.filter { !$0.1.isEmpty }
        let rows = matches.flatMap(\.1)
        return VStack(alignment: .leading, spacing: 12) {
            Text("Keyboard Shortcuts").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            ShortcutSearchField(text: $query, placeholder: "Search keyboard shortcuts") { selector in
                handleKey(selector, count: rows.count)
            }
            ScrollViewReader { scroll in
                ScrollView {
                    if matches.isEmpty {
                        ContentUnavailableView.search(text: query)
                    } else {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(matches, id: \.0) { group, rows in
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(verbatim: group).font(.headline).accessibilityAddTraits(.isHeader)
                                    ForEach(rows) { row in
                                        guideRow(row).id(row.id)
                                    }
                                }
                            }
                        }
                    }
                }
                .onChange(of: scrollIndex) {
                    if rows.indices.contains(scrollIndex) { scroll.scrollTo(rows[scrollIndex].id) }
                }
                .onChange(of: query) {
                    scrollIndex = 0
                    if let row = rows.first { scroll.scrollTo(row.id, anchor: .top) }
                }
            }
            HStack {
                Spacer()
                Button("Done", action: dismiss).keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 630, height: 510)
    }

    private func guideRow(_ row: Row) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: row.title).fontWeight(.medium)
                if !row.detail.isEmpty {
                    Text(verbatim: row.detail).font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text(verbatim: row.keys).font(.callout.monospaced())
        }
        .accessibilityElement(children: .combine)
    }

    private func handleKey(_ selector: Selector, count: Int) -> Bool {
        let offset: Int
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)):
            dismiss()
            return true
        case #selector(NSResponder.insertNewline(_:)):
            return true
        case #selector(NSResponder.moveUp(_:)): offset = -1
        case #selector(NSResponder.moveDown(_:)): offset = 1
        case #selector(NSResponder.pageUp(_:)): offset = -8
        case #selector(NSResponder.pageDown(_:)): offset = 8
        default: return false
        }
        scrollIndex = min(max(0, scrollIndex + offset), max(0, count - 1))
        return true
    }

}
