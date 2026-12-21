import SwiftUI

struct RepositoryQuickOpenSheet: View {
    let recent: [LocalRepository]
    let open: (LocalRepository) -> Void
    let browse: () -> Void
    let dismiss: () -> Void

    @ViewState private var index: RepositoryQuickOpen.Index
    @ViewState private var results: [LocalRepository]
    @ViewState private var query = ""
    @ViewState private var manualSelection: String?
    @ViewState private var pendingOpen = false
    @ViewState private var finishing = false
    @ViewState private var folders: [String]
    @ViewState private var scannedFolders: [String]?
    @ViewState private var scan = RepositoryQuickOpen.Scan()
    @ViewState private var showFolders = false

    init(
        recent: [LocalRepository], folders: [String] = RepositoryQuickOpen.folders(),
        open: @escaping (LocalRepository) -> Void,
        browse: @escaping () -> Void, dismiss: @escaping () -> Void
    ) {
        self.recent = recent
        self.open = open
        self.browse = browse
        self.dismiss = dismiss
        let index = RepositoryQuickOpen.Index(recent: recent, discovered: [])
        _folders = ViewState(initialValue: folders)
        _index = ViewState(initialValue: index)
        _results = ViewState(initialValue: index.results(for: ""))
    }

    private var scanning: Bool { scannedFolders != folders && !folders.isEmpty }
    private var searchText: Binding<String> {
        Binding(
            get: { query },
            set: { value in
                pendingOpen = false
                query = value
                manualSelection = nil
                results = index.results(for: value)
            })
    }

    private func selection(in results: [LocalRepository]) -> LocalRepository? {
        results.first { $0.path == manualSelection } ?? results.first
    }

    var body: some View {
        let selected = selection(in: results)
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Open Repository").font(.headline).accessibilityAddTraits(.isHeader)
                Text("Resume the latest terminal or start a shell in a trusted main checkout.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ShortcutSearchField(
                text: searchText, placeholder: "Search repository names and paths", handleKey: handleKey)
            ScrollViewReader { scroll in
                ScrollView {
                    if results.isEmpty {
                        if scanning {
                            ProgressView("Searching folders…").frame(maxWidth: .infinity).padding(36)
                        } else if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            ContentUnavailableView(
                                "No Repositories", systemImage: "folder",
                                description: Text("Add a search folder or select a checkout with Browse."))
                        } else {
                            ContentUnavailableView.search(text: query)
                        }
                    } else {
                        LazyVStack(spacing: 2) {
                            ForEach(results, id: \.path) { repository in
                                repositoryRow(repository, selected: selected?.path == repository.path)
                            }
                        }
                    }
                }
                .onChange(of: selected?.path) { _, path in
                    if let path { scroll.scrollTo(path) }
                }
            }
            if scannedFolders == folders && scan.incomplete {
                Label("Some search folders could not be read completely.", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if showFolders { folderList }
            Divider()
            HStack {
                Button("Search Folders", systemImage: showFolders ? "chevron.down" : "chevron.right") {
                    pendingOpen = false
                    showFolders.toggle()
                }
                .buttonStyle(.borderless)
                Spacer()
                if scanning && !results.isEmpty { ProgressView().controlSize(.small) }
                Text(pendingOpen ? "Waiting for search results…" : "↑ ↓  Select     ↩  Open")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Browse…") { finish(browse) }
                    .help("Select a main checkout without opening a terminal")
                Button("Cancel") { finish(dismiss) }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 610, height: 415)
        .onChange(of: recent) { rebuildIndex() }
        .onDisappear { pendingOpen = false }
        .task(id: folders) {
            let requested = folders
            let worker = Task.detached(priority: .userInitiated) { try RepositoryQuickOpen.discover(in: requested) }
            let result = await withTaskCancellationHandler {
                await worker.result
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, requested == folders, case .success(let scan) = result else { return }
            self.scan = scan
            scannedFolders = requested
            rebuildIndex()
            if pendingOpen {
                pendingOpen = false
                if let selected = selection(in: results) { finish { open(selected) } }
            }
        }
    }

    private func repositoryRow(_ repository: LocalRepository, selected: Bool) -> some View {
        Button {
            finish { open(repository) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "folder").foregroundStyle(.secondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: repository.name).fontWeight(.medium).lineLimit(1)
                    Text(verbatim: repository.path).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 7).padding(.horizontal, 9)
            .background(selected ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .id(repository.path)
        .help(repository.path)
    }

    private var folderList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Search one level inside each folder.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Add Folder…", action: addFolder)
            }
            if folders.isEmpty {
                Text("Searching recent repositories only.").font(.caption).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    ForEach(folders, id: \.self) { path in
                        HStack {
                            Text(verbatim: path).font(.caption).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("Remove \(path)", systemImage: "minus.circle") {
                                updateFolders(folders.filter { $0 != path })
                            }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                        }
                    }
                }
                .frame(height: min(CGFloat(folders.count) * 22, 88))
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
    }

    private func addFolder() {
        pendingOpen = false
        guard let window = NSApp.keyWindow, window.sheetParent != nil, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Add Search Folder"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let path = panel.url?.path, !folders.contains(path) else { return }
            updateFolders(folders + [path])
        }
    }

    private func updateFolders(_ paths: [String]) {
        pendingOpen = false
        RepositoryQuickOpen.saveFolders(paths)
        scannedFolders = nil
        folders = paths
        rebuildIndex()
    }

    private func rebuildIndex() {
        index = RepositoryQuickOpen.Index(
            recent: recent, discovered: scannedFolders == folders ? scan.repositories : [])
        results = index.results(for: query)
    }

    private func finish(_ action: () -> Void) {
        guard !finishing else { return }
        finishing = true
        pendingOpen = false
        action()
    }

    private func handleKey(_ selector: Selector) -> Bool {
        let entries = results
        let selected = selection(in: entries)
        switch selector {
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
            pendingOpen = false
            let current = entries.firstIndex { $0.path == selected?.path }
            let direction: WorkspaceCommand.Direction =
                selector == #selector(NSResponder.moveUp(_:)) ? .previous : .next
            manualSelection = direction.item(in: entries, current: current)?.path
        case #selector(NSResponder.insertNewline(_:)):
            let typed = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let manuallySelected = manualSelection != nil && manualSelection == selected?.path
            if scanning && (selected == nil || (typed && !manuallySelected)) {
                if !finishing { pendingOpen = true }
            } else if let selected {
                finish { open(selected) }
            }
        case #selector(NSResponder.moveLeft(_:)), #selector(NSResponder.moveRight(_:)):
            pendingOpen = false
            return false
        case #selector(NSResponder.cancelOperation(_:)):
            finish(dismiss)
        default:
            return false
        }
        return true
    }
}
