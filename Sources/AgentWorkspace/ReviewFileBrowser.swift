import SwiftUI

struct ReviewFileBrowser {
    struct Section: Identifiable {
        let id: ReviewFile.Group
        let files: [ReviewFile]
        let stats: ReviewFile.Stats?
    }

    private var sources: [(root: String, files: [ReviewFile])] = []
    private(set) var sections: [String: [Section]] = [:]
    private(set) var matches: [(root: String, file: ReviewFile)] = []
    private(set) var fileCount = 0
    var query = "" { didSet { filter() } }
    var selection: UUID?

    var index: Int? { matches.firstIndex { $0.file.id == selection } }
    var current: ReviewFile? { index.map { matches[$0].file } }
    var root: String? { index.map { matches[$0].root } }

    func shows(_ root: String) -> Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sections[root]?.isEmpty == false
    }

    mutating func load(_ sources: [(root: String, files: [ReviewFile])]) {
        self.sources = sources
        filter()
    }

    mutating func step(_ delta: Int) {
        guard let index, matches.indices.contains(index + delta) else { return }
        selection = matches[index + delta].file.id
    }

    private mutating func filter() {
        let previous = index.map { matches[$0] }
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        sections = [:]
        matches = []
        fileCount = 0
        for (root, files) in sources {
            let name = ReviewFile.display((root as NSString).lastPathComponent)
            let filtered = files.filter {
                search.isEmpty || (name + "/" + $0.label).localizedCaseInsensitiveContains(search)
            }
            let groups = Self.group(filtered)
            sections[root] = groups
            for group in groups { matches.append(contentsOf: group.files.map { (root, $0) }) }
            fileCount += Set(filtered.map { Data($0.name.utf8) }).count
        }
        if let previous,
            let same = matches.first(where: {
                $0.root == previous.root && $0.file.group == previous.file.group
                    && $0.file.name.utf8.elementsEqual(previous.file.name.utf8)
            })
        {
            selection = same.file.id
        } else {
            selection =
                matches.first(where: {
                    $0.file.problem == nil && $0.file.special == nil && $0.file.before?.oid != $0.file.after?.oid
                })?.file.id ?? matches.first?.file.id
        }
    }

    private static func group(_ files: [ReviewFile]) -> [Section] {
        let groups = Dictionary(grouping: files, by: \.group)
        return ReviewFile.Group.allCases.compactMap { group in
            guard let items = groups[group] else { return nil }
            let counts = items.compactMap(\.stats)
            let total =
                counts.count != items.count
                ? nil
                : ReviewFile.Stats(
                    added: counts.reduce(0) { $0 + $1.added }, removed: counts.reduce(0) { $0 + $1.removed })
            return Section(id: group, files: items, stats: total)
        }
    }
}

struct ReviewLineCounts: View {
    let stats: ReviewFile.Stats

    var body: some View {
        HStack(spacing: 5) {
            Text("+\(stats.added)").foregroundStyle(.green)
            Text("−\(stats.removed)").foregroundStyle(.red)
        }
        .font(.caption.monospacedDigit().weight(.medium)).fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(stats.added) additions, \(stats.removed) deletions")
    }
}

struct ReviewFileSidebar: View {
    @Bindable var controller: ReviewController
    let catalog: WorkspaceCatalog
    @Binding var area: ReviewArea

    var body: some View {
        let browser = controller.browser
        let visible = controller.comparisons.filter { browser.shows($0.id) }
        let visit = controller.visit
        VStack(spacing: 0) {
            HStack {
                Text("Files changed").font(.headline)
                Spacer()
                Text("\(browser.fileCount)").monospacedDigit().foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14).padding(.top, 12)
            repositoryMenu(visit: visit)
                .padding(.horizontal, 14).padding(.top, 8)
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter files", text: $controller.browser.query)
                    .textFieldStyle(.plain).disableAutocorrection(true)
                if !browser.query.isEmpty {
                    Button("Clear filter", systemImage: "xmark.circle.fill") { controller.browser.query = "" }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            .padding(7).background(.quaternary, in: RoundedRectangle(cornerRadius: 7)).padding(12)
            Divider()
            ScrollViewReader { list in
                List(
                    selection: Binding(
                        get: { area == .changes ? controller.browser.selection : nil },
                        set: { id in
                            guard let id, id != controller.browser.selection || area != .changes else { return }
                            controller.browser.selection = id
                            area = .changes
                        })
                ) {
                    ForEach(visible) { comparison in
                        if controller.comparisons.count > 1 {
                            repositoryRow(comparison, visit: visit).selectionDisabled()
                        }
                        ForEach(browser.sections[comparison.id] ?? []) { group in
                            Section {
                                ForEach(group.files) { file in
                                    fileRow(file).tag(file.id).id(file.id)
                                }
                            } header: {
                                HStack {
                                    Text("\(title(group.id)) (\(group.files.count))")
                                    Spacer()
                                    if let stats = group.stats { ReviewLineCounts(stats: stats) }
                                }
                                .padding(.trailing, 8).help(group.id.rawValue)
                            }
                        }
                    }
                }
                .task(id: browser.selection) {
                    guard let file = browser.selection else { return }
                    await Task.yield()
                    if !Task.isCancelled { list.scrollTo(file) }
                }
            }
            // Inserting repository headers above a selected row can reenter AppKit's list delegate.
            .id(visible.map(\.id))
            Divider()
            Text("Only committed changes are part of the branch. Staged and working files are local.")
                .font(.caption).foregroundStyle(.secondary).padding(12)
        }
        .background(.bar)
    }

    private func repositoryMenu(visit: UUID) -> some View {
        let included = Set(controller.comparisons.map(\.id))
        let roots = catalog.repositories.filter { !included.contains($0.path) }
        let trees = catalog.worktrees.filter { !included.contains($0.path) }
        return HStack {
            Menu("Add Repository", systemImage: "folder.badge.plus") {
                Button("Choose Folders...") { choose(visit: visit) }
                if !roots.isEmpty {
                    Section("Repositories") {
                        ForEach(roots, id: \.path) { repo in
                            Button {
                                add([repo.url], visit: visit)
                            } label: {
                                Text(verbatim: ReviewFile.display(repo.path))
                            }
                        }
                    }
                }
                if !trees.isEmpty {
                    Section("Saved Worktrees") {
                        ForEach(trees) { tree in
                            Button {
                                add([tree.url], visit: visit)
                            } label: {
                                Text(verbatim: ReviewFile.display(tree.path))
                            }
                        }
                    }
                }
            }
            .menuStyle(.borderlessButton).fixedSize().disabled(controller.busy)
            Spacer()
            if included.count > 1 { Text("\(included.count) repos").foregroundStyle(.secondary) }
        }
        .font(.callout)
    }

    private func choose(visit: UUID) {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        panel.directoryURL = controller.context?.checkout?.repository.url.deletingLastPathComponent()
        panel.prompt = "Add to Review"
        panel.message = "Choose trusted Git repositories or saved worktrees. The terminal stays where it is."
        panel.beginSheetModal(for: window) { result in
            if result == .OK { add(panel.urls, visit: visit) }
        }
    }

    private func add(_ urls: [URL], visit: UUID) {
        guard visit == controller.visit else { return }
        area = .changes
        Task { await controller.addRepositories(urls, visit: visit) }
    }

    private func repositoryRow(_ comparison: ReviewComparison, visit: UUID) -> some View {
        let current = area == .changes && comparison.id == controller.browser.root
        return HStack {
            Image(systemName: current ? "folder.fill" : "folder")
                .foregroundStyle(current ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: controller.label(for: comparison.checkout))
                    .font(.headline).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
                if let problem = comparison.problem {
                    Text(verbatim: problem).foregroundStyle(.orange).font(.caption).lineLimit(3).help(problem)
                } else if let snapshot = comparison.snapshot {
                    let branch = ReviewFile.display(snapshot.target.branch ?? "Detached HEAD")
                    let status = snapshot.files.isEmpty ? " · No changes" : ""
                    Text(verbatim: branch + status).font(.caption).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Reading changes...").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if comparison.id != controller.context?.checkout?.path {
                Button("Remove from Review", systemImage: "xmark.circle") {
                    controller.removeRepository(comparison.id, visit: visit)
                }
                .buttonStyle(.borderless).labelStyle(.iconOnly).disabled(controller.busy)
                .help("Remove this checkout from Review only")
            }
        }
        .padding(.vertical, 5).help(ReviewFile.display(comparison.id))
    }

    private func title(_ group: ReviewFile.Group) -> String {
        switch group {
        case .branch: "Committed"
        case .staged: "Staged"
        case .unstaged: "Unstaged"
        case .untracked: "Untracked"
        case .omitted: "Not compared"
        }
    }

    private func fileRow(_ file: ReviewFile) -> some View {
        let name = file.name as NSString
        let parent = name.deletingLastPathComponent
        return HStack(spacing: 8) {
            icon(file).frame(width: 15)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: ReviewFile.display(name.lastPathComponent)).fontWeight(.medium).foregroundStyle(.primary)
                if let old = file.oldName {
                    Text(verbatim: "from " + ReviewFile.display(old)).font(.caption).foregroundStyle(.secondary)
                } else if !parent.isEmpty {
                    Text(verbatim: ReviewFile.display(parent)).font(.caption).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            if let stats = file.stats { ReviewLineCounts(stats: stats) }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .help("\(file.change): \(file.label)")
    }

    @ViewBuilder private func icon(_ file: ReviewFile) -> some View {
        if file.problem != nil {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
        } else if file.oldName != nil {
            Image(systemName: "arrow.right").foregroundStyle(.purple)
        } else if file.before == nil {
            Image(systemName: "plus.square").foregroundStyle(.green)
        } else if file.after == nil {
            Image(systemName: "minus.square").foregroundStyle(.red)
        } else {
            Image(systemName: "pencil").foregroundStyle(.blue)
        }
    }
}
