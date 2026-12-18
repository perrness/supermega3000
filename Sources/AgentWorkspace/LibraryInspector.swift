import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class LibraryBrowser {
    private(set) var checkout: LibraryCheckout?
    private(set) var snapshot: LibrarySnapshot?
    @ObservationIgnored private var request = UUID()

    func results(for checkout: LibraryCheckout?) -> LibrarySnapshot? {
        self.checkout == checkout ? snapshot : nil
    }

    func refresh(checkout: LibraryCheckout?, reader: any LibraryReading) async {
        guard !Task.isCancelled else { return }
        if self.checkout != checkout {
            self.checkout = checkout
            snapshot = nil
        }
        let request = UUID()
        self.request = request
        let next = await Task.detached(priority: .utility) { reader.scan(checkout: checkout) }.value
        guard self.request == request, !Task.isCancelled else { return }
        if snapshot != next { snapshot = next }
    }
}

struct LibrarySelection {
    var file: WorkflowMarkdown?
    var entry: LibraryEntry.ID?
    var showingEntry = false
    var query = ""
    var collapsed: Set<LibraryGroup> = []
    var expandedSkills: Set<LibraryEntry.ID> = []
    var category: LibraryGroup?

    var searching: Bool { query.contains { !$0.isWhitespace } }

    func matches(_ candidate: LibraryEntry) -> Bool {
        (category == nil || candidate.group == category) && candidate.matches(query)
    }

    func shows(_ candidate: LibraryEntry) -> Bool {
        if searching { return true }
        return !collapsed.contains(candidate.group)
            && (candidate.parentSkill.map(expandedSkills.contains) ?? true)
    }

    func firstResult(in entries: [LibraryEntry]) -> LibraryEntry? {
        let visible = entries.filter { matches($0) && shows($0) }
        return visible.first(where: { $0.id == entry })
            ?? LibraryGroup.allCases.lazy.compactMap { group in visible.first(where: { $0.group == group }) }.first
    }

    func openedEntry(in entries: [LibraryEntry]) -> LibraryEntry? {
        guard showingEntry, let entry else { return nil }
        return entries.first { $0.id == entry }
    }

    mutating func prepareKeyboardOpen() -> Bool {
        // A discovered document needs a fresh scan after the inspector is recreated.
        // Keep its selection for Return while leaving search in place as results arrive.
        guard file?.expanded != true else { return false }
        showingEntry = false
        return true
    }

    mutating func open(_ entry: LibraryEntry) {
        file?.expanded = false
        self.entry = entry.id
        showingEntry = true
    }

    mutating func backToResults() {
        file?.expanded = false
        showingEntry = false
    }

    mutating func changeCheckout(to checkout: LibraryCheckout?) {
        if let entry, case .checkout(let previous) = entry.scope, previous != checkout {
            self.entry = nil
            showingEntry = false
        }
    }
}

struct LibraryInspector: View {
    let controller: WorkflowController
    let checkout: LibraryCheckout?
    let initialFolder: URL?
    var visible = true
    var reader: any LibraryReading = LibraryCatalog()
    @Binding var selection: LibrarySelection
    var keyboardFocusRequest: Binding<Bool> = .constant(false)
    var canChooseMarkdown: () -> Bool = { true }

    @Environment(\.scenePhase) private var phase
    @ViewState private var browser = LibraryBrowser()
    @ViewState private var revealSelection = UUID()
    @ViewState private var focusBack = false
    @ViewState private var refresh = UUID()
    @FocusState private var searchFocused: Bool

    private struct ScanRequest: Equatable {
        let checkout: LibraryCheckout?
        let active: Bool
        let refresh: UUID
    }

    private var snapshot: LibrarySnapshot? { browser.results(for: checkout) }
    private var document: LibraryDocument? {
        if let file = selection.file, file.expanded { return .manual(file.url, file.id) }
        return selection.openedEntry(in: snapshot?.entries ?? []).map(LibraryDocument.entry)
    }
    private var filtered: [LibraryEntry] { snapshot?.entries.filter { selection.matches($0) } ?? [] }
    private var searching: Bool { selection.searching }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let document {
                LibraryReader(
                    document: document, reader: reader, visible: visible, focusBack: $focusBack,
                    back: back, close: close, reloadManual: {
                        if let file = selection.file { selection.file = WorkflowMarkdown(url: file.url) }
                    }
                ) { url, id, opened in
                    // Redisplaying a session's file cannot reorder or repopulate a cleared list.
                    guard selection.file?.id == id, selection.file?.hasOpened == false else { return }
                    if opened { selection.file?.hasOpened = true }
                    controller.updateRecentMarkdown(url, opened: opened)
                }
            } else {
                results
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { WorkspaceCanvas(surface: .sidebar) }
        .task(id: ScanRequest(checkout: checkout, active: visible && phase == .active, refresh: refresh)) {
            guard visible && phase == .active else { return }
            while !Task.isCancelled {
                await browser.refresh(checkout: checkout, reader: reader)
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
        .task(id: visible && keyboardFocusRequest.wrappedValue) {
            guard visible, keyboardFocusRequest.wrappedValue else { return }
            keyboardFocusRequest.wrappedValue = false
            if selection.prepareKeyboardOpen() {
                searchFocused = true
            } else {
                focusBack = true
            }
        }
        .onChange(of: checkout, initial: true) { selection.changeCheckout(to: checkout) }
        .onChange(of: selection.category) {
            if let category = selection.category { selection.collapsed.remove(category) }
        }
        .onChange(of: snapshot) {
            guard let snapshot, let selected = selection.entry,
                !snapshot.entries.contains(where: { $0.id == selected }) else { return }
            selection.entry = nil
            selection.showingEntry = false
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Label("Library", systemImage: "books.vertical")
                .font(.headline)
                .symbolRenderingMode(.hierarchical)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            Button("Refresh Library", systemImage: "arrow.clockwise") { refresh = UUID() }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
                .help("Refresh Library")
            Menu("Recent", systemImage: "clock") {
                if controller.recentMarkdown.isEmpty {
                    Text("No recent Markdown")
                } else {
                    ForEach(controller.recentMarkdown, id: \.path) { url in
                        let folder = (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
                        Button { openManual(url) } label: {
                            Text(verbatim: "\(url.lastPathComponent)  (\(folder))")
                        }
                        .help(url.path)
                    }
                    Divider()
                    Button("Clear Recent Markdown") { controller.clearRecentMarkdown() }
                }
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help("Open recent Markdown from any repository")
            Button("Open Markdown…", systemImage: "doc.text") { chooseFile() }
                .help("Open a local Markdown file")
        }
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background { WorkspaceBanner() }
    }

    private var results: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                        TextField("Search Library", text: $selection.query)
                            .textFieldStyle(.plain)
                            .focused($searchFocused)
                            .onSubmit {
                                if let entry = selection.firstResult(in: snapshot?.entries ?? []) { open(entry) }
                            }
                        if !selection.query.isEmpty {
                            Button("Clear Search", systemImage: "xmark.circle.fill") { selection.query = ""; searchFocused = true }
                                .labelStyle(.iconOnly).buttonStyle(.borderless)
                        }
                    }
                    .padding(7)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 7))
                    Menu("Filter Library", systemImage: "line.3.horizontal.decrease.circle") {
                        Picker("Category", selection: $selection.category) {
                            Text("All categories").tag(nil as LibraryGroup?)
                            ForEach(LibraryGroup.allCases, id: \.self) { group in
                                Label(group.rawValue, systemImage: group.symbol).tag(Optional(group))
                            }
                        }
                    }
                    .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
                    .foregroundStyle(selection.category == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                    .help(selection.category?.rawValue ?? "Filter by category")
                }
                HStack(spacing: 6) {
                    let label = checkout.map { "Personal and \(($0.path as NSString).lastPathComponent)" } ?? "Personal Library"
                    Label { Text(verbatim: label) } icon: {
                        Image(systemName: checkout == nil ? "person.crop.circle" : "folder")
                    }
                    .lineLimit(1).truncationMode(.middle)
                    .help(checkout?.path ?? "Personal skills, subagents and instructions")
                    Spacer(minLength: 0)
                    if let category = selection.category {
                        Button {
                            selection.category = nil
                        } label: {
                            Label(category.rawValue, systemImage: "xmark.circle.fill")
                                .padding(.horizontal, 5).padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 4))
                        .accessibilityLabel("Clear \(category.rawValue) filter")
                        .help("Clear category filter")
                        .fixedSize()
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            Divider()
            if let file = selection.file {
                HStack {
                    Button { selection.file?.expanded = true } label: {
                        Label { Text(verbatim: file.url.lastPathComponent).lineLimit(1) } icon: {
                            Image(systemName: "doc.text")
                        }
                    }
                    .buttonStyle(.link).help(file.url.path)
                    Spacer()
                    Button("Close Markdown", systemImage: "xmark.circle.fill") { selection.file = nil }
                        .buttonStyle(.borderless).labelStyle(.iconOnly).help("Close Markdown")
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                Divider()
            }
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 12) {
                        if let snapshot {
                            if !snapshot.warnings.isEmpty { partialResults(snapshot.warnings) }
                            if snapshot.entries.isEmpty {
                                status("No documents found", symbol: "books.vertical",
                                    detail: "Add agent files or project notes in a supported location, or open Markdown.")
                            } else if filtered.isEmpty {
                                status(searching ? "No matches" : "No documents in this category",
                                    symbol: "magnifyingglass", detail: searching
                                        ? "Try a title, path, source or provider." : "Choose another category to browse.")
                            } else {
                                groups(filtered)
                            }
                        } else {
                            ProgressView("Loading Library…").controlSize(.small).padding(20)
                        }
                    }
                    .padding(10)
                }
                .task(id: revealSelection) {
                    if let selected = selection.entry { scroll.scrollTo(selected, anchor: .center) }
                }
            }
            .frame(maxHeight: .infinity)
        }
    }

    private func groups(_ entries: [LibraryEntry]) -> some View {
        // Lay out all group headers so scrollTo can reach a selection in any group.
        VStack(spacing: 10) {
            ForEach(LibraryGroup.allCases, id: \.self) { group in
                let files = entries.filter { $0.group == group }
                if !files.isEmpty {
                    let count = searching ? files.count : files.count(where: { $0.parentSkill == nil })
                    VStack(spacing: 0) {
                        if searching {
                            heading(group, count: count, showChevron: false)
                        } else {
                            Button {
                                if !selection.collapsed.insert(group).inserted { selection.collapsed.remove(group) }
                            } label: {
                                heading(group, count: count, showChevron: true)
                            }
                            .buttonStyle(.plain)
                            .accessibilityValue(selection.collapsed.contains(group) ? "Collapsed" : "Expanded")
                        }
                        if searching || !selection.collapsed.contains(group) {
                            let referenceCounts = Dictionary(grouping: files.compactMap(\.parentSkill), by: { $0 })
                            LazyVStack(spacing: 1) {
                                ForEach(files.filter { selection.shows($0) }) { entry in
                                    HStack(spacing: 0) {
                                        row(entry)
                                        if !searching, let references = referenceCounts[entry.id] {
                                            skillDisclosure(entry, count: references.count)
                                        }
                                    }
                                    .id(entry.id)
                                }
                            }
                            .padding(3)
                        }
                    }
                    .background(.background.opacity(0.42), in: RoundedRectangle(cornerRadius: 8))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    private func heading(_ group: LibraryGroup, count: Int, showChevron: Bool) -> some View {
        HStack(spacing: 7) {
            if showChevron {
                Image(systemName: selection.collapsed.contains(group) ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold)).frame(width: 10)
            }
            Image(systemName: group.symbol).foregroundStyle(.tint).accessibilityHidden(true)
            Text(group.rawValue).font(.callout.weight(.semibold))
            Spacer()
            Text(count, format: .number).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 9).padding(.vertical, 8)
        .background(.quaternary.opacity(0.4))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(group.rawValue), \(count)")
        .accessibilityAddTraits(.isHeader)
    }

    private func skillDisclosure(_ entry: LibraryEntry, count: Int) -> some View {
        let expanded = selection.expandedSkills.contains(entry.id)
        return Button {
            if !selection.expandedSkills.insert(entry.id).inserted { selection.expandedSkills.remove(entry.id) }
        } label: {
            HStack(spacing: 4) {
                Text(count, format: .number).monospacedDigit()
                Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .semibold))
            }
            .font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, 7).padding(.vertical, 5)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain).padding(.trailing, 3)
        .accessibilityLabel("\(entry.title), \(count) related documents")
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        .help(expanded ? "Hide related documents" : "Show related documents")
    }

    private func row(_ entry: LibraryEntry) -> some View {
        Button { open(entry) } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: entry.parentSkill == nil ? "doc.text" : "arrow.turn.down.right")
                    .font(.callout).foregroundStyle(.secondary).frame(width: 14)
                VStack(alignment: .leading, spacing: 3) {
                    let owner = searching ? entry.parentSkill.map {
                        (($0.path as NSString).deletingLastPathComponent as NSString).lastPathComponent
                    } : nil
                    Text(verbatim: owner.map { "\($0) / \(entry.title)" } ?? entry.title)
                        .font(.callout.weight(.medium))
                    Text(verbatim: "\(entry.source) · \(entry.relativePath)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.leading, entry.parentSkill == nil ? 7 : 22)
            .padding(.trailing, 6).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(selection.entry == entry.id ? Color.accentColor.opacity(0.17) : .clear,
            in: RoundedRectangle(cornerRadius: 5))
        .accessibilityAddTraits(selection.entry == entry.id ? .isSelected : [])
        .help(entry.id.path)
    }

    private func partialResults(_ warnings: [String]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Label("Some locations could not be scanned", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Retry") { refresh = UUID() }.buttonStyle(.link)
            }
            DisclosureGroup("Scan details") {
                ForEach(warnings, id: \.self) { warning in
                    Text(verbatim: warning).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .font(.caption).padding(9)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
    }

    private func status(_ title: String, symbol: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol).font(.callout.weight(.semibold))
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
    }

    private func chooseFile() {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.resolvesAliases = false
        panel.directoryURL = selection.file?.url.deletingLastPathComponent() ?? initialFolder
        panel.message = "Choose a local UTF-8 Markdown file (up to \(WorkflowText.resultLimit / 1024) KiB)."
        panel.beginSheetModal(for: window) { result in
            if result == .OK, let url = panel.url, canChooseMarkdown() { openManual(url) }
        }
    }

    private func openManual(_ url: URL) {
        selection.showingEntry = false
        selection.file = WorkflowMarkdown(url: url)
        focusBack = true
    }

    private func open(_ entry: LibraryEntry) {
        searchFocused = false
        selection.open(entry)
        focusBack = true
    }

    private func back() {
        selection.backToResults()
        revealSelection = UUID()
    }

    private func close() {
        if selection.file?.expanded == true { selection.file = nil } else { selection.entry = nil }
        selection.showingEntry = false
    }
}

private enum LibraryDocument: Equatable, Sendable {
    case entry(LibraryEntry)
    case manual(URL, UUID)

    var title: String {
        switch self {
        case .entry(let entry): entry.title
        case .manual(let url, _): url.lastPathComponent
        }
    }

    var path: String {
        switch self {
        case .entry(let entry): entry.id.path
        case .manual(let url, _): url.path
        }
    }

    var source: String {
        switch self {
        case .entry(let entry): entry.source
        case .manual: "Opened Markdown"
        }
    }

    var isTOML: Bool {
        if case .entry(let entry) = self { return entry.isTOML }
        return false
    }
}

private struct LibraryReader: View {
    let document: LibraryDocument
    let reader: any LibraryReading
    let visible: Bool
    @Binding var focusBack: Bool
    let back: () -> Void
    let close: () -> Void
    let reloadManual: () -> Void
    let onManualRead: (URL, UUID, Bool) -> Void

    private struct Request: Equatable {
        let document: LibraryDocument
        let reload: UUID
    }

    @ViewState private var reload = UUID()
    @ViewState private var state: (Request, Result<LibraryContent, Error>)?
    @ViewState private var showSource = false
    @FocusState private var backFocused: Bool
    private var request: Request { Request(document: document, reload: reload) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button("Back to Library", systemImage: "chevron.left", action: back)
                    .buttonStyle(.borderless)
                    .focusable().focused($backFocused)
                    .onKeyPress(keys: [.return, .escape]) { _ in
                        back()
                        return .handled
                    }
                    .task(id: focusBack) {
                        if focusBack {
                            backFocused = true
                            focusBack = false
                        }
                    }
                Spacer()
                if !document.isTOML {
                    Toggle("Source", isOn: $showSource).toggleStyle(.button)
                        .help("Show Markdown source")
                }
                Button("Reload Document", systemImage: "arrow.clockwise") { reloadDocument() }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Reload from disk")
                Button("Close Document", systemImage: "xmark.circle.fill", action: close)
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Close Document")
            }
            .controlSize(.small).padding(.horizontal, 12).padding(.vertical, 9)
            Divider()
            readerContent
                .frame(maxHeight: .infinity)
                .background { WorkspaceCanvas() }
                .defaultScrollAnchor(.top)
        }
        .task(id: visible ? request : nil) {
            guard visible else { return }
            let current = request
            let result = await Task.detached(priority: .userInitiated) { [reader] in
                Result { try LibraryContent(document: current.document, reader: reader) }
            }.value
            guard !Task.isCancelled, current == request else { return }
            state = (current, result)
            if case .manual(let url, let id) = current.document {
                onManualRead(url, id, (try? result.get()) != nil)
            }
        }
    }

    @ViewBuilder private var readerContent: some View {
        let result = state.flatMap { $0.0 == request ? $0.1 : nil }
        let formatted = !showSource && !document.isTOML
        if case .success(let content) = result, formatted, !content.blocks.isEmpty {
            LibraryMarkdownList(blocks: content.blocks) {
                header
                frontMatter(content.metadata)
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    header
                    switch result {
                    case .success(let content):
                        if formatted {
                            frontMatter(content.metadata)
                            Text("No visible Markdown content.")
                                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        } else {
                            monospace(content.raw)
                        }
                    case .failure(let error):
                        Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                            .textSelection(.enabled)
                        Button("Retry") { reloadDocument() }
                    case nil:
                        ProgressView("Opening document…").controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }
        }
    }

    @ViewBuilder private var header: some View {
        Text(verbatim: document.title).font(.title2.weight(.semibold))
            .textSelection(.enabled).accessibilityAddTraits(.isHeader)
        Text(document.source).font(.caption.weight(.medium)).foregroundStyle(.tint)
        Text(verbatim: (document.path as NSString).abbreviatingWithTildeInPath)
            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        Divider()
    }

    @ViewBuilder private func frontMatter(_ metadata: String?) -> some View {
        if let metadata {
            monospace(metadata)
                .padding(9).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel("Front matter")
        }
    }

    private func reloadDocument() {
        if case .manual = document { reloadManual() }
        reload = UUID()
    }

    @ViewBuilder private func monospace(_ text: String) -> some View {
        if LibraryTextView.prefersNativeText(text) {
            LibraryTextView(content: .wrapped(text))
        } else {
            Text(verbatim: text).font(.system(.callout, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }
}

private struct LibraryMarkdownList<Header: View>: View {
    let blocks: [IssueBlock]
    @ViewBuilder let header: () -> Header
    @ViewState private var showsBlocks = false

    var body: some View {
        let issueBody = IssueBody(blocks: blocks)
        List {
            row {
                VStack(alignment: .leading, spacing: 11, content: header)
                    .padding(.top, 14).padding(.bottom, 11)
            }
            if showsBlocks {
                ForEach(blocks.indices, id: \.self) { index in
                    row {
                        issueBody.row(at: index, replacingContent: LibraryTextView.replacement)
                            .textSelection(.enabled)
                            .padding(.bottom, index == blocks.count - 1 ? 14 : 0)
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        // Mount the header first to avoid reentrant AppKit table layout when the rows are added.
        .onAppear { showsBlocks = true }
    }

    private func row<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            // Together with the native list gutter, this matches the reader's 14-point margin.
            .listRowInsets(EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

private struct LibraryContent: Equatable, Sendable {
    let raw: String
    let metadata: String?
    let blocks: [IssueBlock]

    static func == (lhs: Self, rhs: Self) -> Bool {
        // A normalization-only edit still needs to refresh the mounted Source view.
        lhs.raw.utf8.elementsEqual(rhs.raw.utf8) && lhs.metadata == rhs.metadata && lhs.blocks == rhs.blocks
    }

    init(document: LibraryDocument, reader: any LibraryReading) throws {
        switch document {
        case .entry(let entry): raw = try reader.read(entry)
        case .manual(let url, _): raw = try reader.readMarkdown(url)
        }
        if document.isTOML {
            metadata = nil
            blocks = []
        } else {
            var lines = raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            if lines.first == "---", let end = lines.dropFirst().firstIndex(where: { $0 == "---" || $0 == "..." }) {
                metadata = lines[1..<end].joined(separator: "\n")
                lines.removeFirst(end + 1)
                blocks = IssueBlock.markdown(lines.joined(separator: "\n"))
            } else {
                metadata = nil
                blocks = IssueBlock.markdown(raw)
            }
        }
    }
}
