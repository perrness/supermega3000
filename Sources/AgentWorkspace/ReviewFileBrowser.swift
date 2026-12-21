import SwiftUI

struct ReviewFileBrowser {
    struct Section: Identifiable {
        let id: ReviewFile.Group
        let files: [ReviewFile]
    }

    private var sources: [(root: String, files: [ReviewFile])] = []
    private(set) var sections: [String: [Section]] = [:]
    private(set) var matches: [(root: String, file: ReviewFile)] = []
    private(set) var fileCount = 0
    private(set) var viewed: Set<UUID> = []
    private(set) var viewedCount = 0
    private(set) var changedSinceViewed: Set<UUID> = []
    var changedCount: Int { matches.count { changedSinceViewed.contains($0.file.id) } }
    private(set) var diff = ReviewDiff()
    private(set) var selection: UUID?
    private(set) var navigation = UUID()
    private(set) var loadRequest = UUID()
    private(set) var previews: [UUID: ReviewPatch] = [:]
    private let cacheBudget: Int
    private var previewStats: [UUID: ReviewFile.Stats] = [:]
    private var unavailableStats = Set<UUID>()
    private(set) var viewport: Range<Int>?
    private var collapsed: Set<UUID> = []
    private var expanded: Set<UUID> = []
    var query = "" { didSet { filter() } }
    var group: ReviewFile.Group? { didSet { filter() } }
    var hideViewed = false { didSet { filter() } }
    var hasPathOrStatusFilter: Bool { group != nil || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var filtering: Bool { hideViewed || hasPathOrStatusFilter }

    // Progress counts patches in the current path/status filter, including hidden ones.
    // A partially staged path can have two independently reviewable changes.
    var changeCount: Int { matches.count + (hideViewed ? viewedCount : 0) }

    var index: Int? { matches.firstIndex { $0.file.id == selection } }
    var current: ReviewFile? { index.map { matches[$0].file } }
    var currentIsViewed: Bool { selection.map(viewed.contains) ?? false }
    var root: String? { index.map { matches[$0].root } }

    init(cacheBudget: Int = 64 * 1024 * 1024) {
        self.cacheBudget = cacheBudget
    }

    func stats(for file: ReviewFile) -> ReviewFile.Stats? {
        file.stats ?? previewStats[file.id]
    }

    enum LineTotals: Equatable {
        case pending(Set<UUID>)
        case ready(ReviewFile.Stats, unavailable: Int)
    }

    func totals(for files: [ReviewFile]) -> ReviewFile.Stats? {
        guard case .ready(let stats, 0) = lineTotals(for: files) else { return nil }
        return stats
    }

    func lineTotals(for files: [ReviewFile]) -> LineTotals {
        var added = 0
        var removed = 0
        var unavailable = 0
        var pending = Set<UUID>()
        for file in files {
            if file.problem != nil {
                unavailable += 1
            } else if let stats = stats(for: file) {
                added += stats.added
                removed += stats.removed
            } else if let before = file.before, before.oid == file.after?.oid {
                continue  // Only the name or mode changed.
            } else if file.special != nil || unavailableStats.contains(file.id) {
                unavailable += 1
            } else {
                pending.insert(file.id)
                if pending.count == 8 { break }
            }
        }
        if !pending.isEmpty { return .pending(pending) }
        return .ready(ReviewFile.Stats(added: added, removed: removed), unavailable: unavailable)
    }

    func shows(_ root: String) -> Bool {
        !hasPathOrStatusFilter || sections[root]?.isEmpty == false
    }

    mutating func clearFilters() {
        if !query.isEmpty { query = "" }
        if group != nil { group = nil }
        if hideViewed { hideViewed = false }
    }

    mutating func load(
        _ sources: [(root: String, files: [ReviewFile])], restoring marks: Set<UUID> = [],
        changed: Set<UUID> = [], replacingMarks: Bool = false
    ) {
        self.sources = sources
        let ids = Set(sources.flatMap { $0.files.map(\.id) })
        previews = previews.filter { ids.contains($0.key) }
        previewStats = previewStats.filter { ids.contains($0.key) }
        unavailableStats.formIntersection(ids)
        let newlyViewed = marks.subtracting(viewed)
        if replacingMarks {
            collapsed.subtract(viewed.subtracting(marks))
            viewed = marks
        } else {
            viewed.formUnion(marks)
        }
        viewed.formIntersection(ids)
        changedSinceViewed = changed
        collapsed.formUnion(newlyViewed)
        collapsed.formIntersection(ids)
        expanded.formIntersection(ids)
        filter()
    }

    mutating func step(_ delta: Int) {
        guard let index, matches.indices.contains(index + delta) else { return }
        jump(to: matches[index + delta].file.id)
    }

    mutating func jump(to id: UUID) {
        guard matches.contains(where: { $0.file.id == id }) else { return }
        selection = id
        if collapsed.remove(id) != nil { rebuildDiff() }
        navigation = UUID()
        if viewport != nil || previews[id] == nil { loadRequest = UUID() }
    }

    // Scrolling highlights the sidebar without scrolling the document back to the file header.
    mutating func track(_ id: UUID) {
        guard id != selection, matches.contains(where: { $0.file.id == id }) else { return }
        selection = id
        if viewport != nil || previews[id] == nil { loadRequest = UUID() }
    }

    mutating func toggleFile(_ id: UUID) {
        if !collapsed.insert(id).inserted {
            collapsed.remove(id)
            if previews[id] == nil { loadRequest = UUID() }
        }
        rebuildDiff()
    }

    mutating func setViewed(_ value: Bool, for id: UUID) {
        guard value != viewed.contains(id), matches.contains(where: { $0.file.id == id }) else { return }
        if value {
            viewed.insert(id)
            collapsed.insert(id)
        } else {
            viewed.remove(id)
            collapsed.remove(id)
            if previews[id] == nil { loadRequest = UUID() }
        }
        if hideViewed {
            filter()
        } else {
            viewedCount += value ? 1 : -1
            rebuildDiff()
        }
    }

    mutating func markViewedAndAdvance() {
        guard let selection else { return }
        setViewed(true, for: selection)
        advanceUnviewed()
    }

    mutating func advanceUnviewed() {
        if !hideViewed, let nextUnviewed { jump(to: nextUnviewed) }
    }

    private var nextUnviewed: UUID? {
        guard let index else { return nil }
        for offset in 1..<matches.count {
            let id = matches[(index + offset) % matches.count].file.id
            if !viewed.contains(id) { return id }
        }
        return nil
    }

    mutating func toggleContext(_ id: UUID) {
        if !expanded.insert(id).inserted { expanded.remove(id) }
        rebuildDiff()
    }

    // Once a review fills the cache, keep every visible file and a small buffer around
    // the selection. Several short files can fit below a long file's last few lines.
    mutating func showSections(_ range: Range<Int>) {
        guard viewport != nil, viewport != range, range.lowerBound >= 0, range.upperBound <= matches.count else {
            return
        }
        let idle = nextBatch == nil
        viewport = range
        if idle && nextBatch != nil { loadRequest = UUID() }
    }

    private func previewRange(around index: Int) -> Range<Int> {
        guard let viewport else { return matches.indices }
        let nearby = max(0, index - 2)..<min(matches.count, index + 3)
        guard viewport.contains(index) else { return nearby }
        return min(nearby.lowerBound, viewport.lowerBound)..<max(nearby.upperBound, viewport.upperBound)
    }

    var nextBatch: (root: String, ids: Set<UUID>)? {
        guard let index else { return nil }
        let range = previewRange(around: index)
        var ids = Set<UUID>()
        var root: String?
        // From the active file to the end, then back toward the start.
        for offset in 0..<range.count {
            let i = index + offset < range.upperBound ? index + offset : range.upperBound - offset - 1
            let item = matches[i]
            guard !collapsed.contains(item.file.id), previews[item.file.id] == nil else { continue }
            if let root, root != item.root { break }
            root = item.root
            ids.insert(item.file.id)
            if ids.count == (viewport == nil ? 8 : 1) { break }
        }
        return root.map { ($0, ids) }
    }

    mutating func apply(_ batch: [UUID: ReviewPatch], statsOnly: Bool = false) {
        for (id, patch) in batch {
            if patch.hasStats { previewStats[id] = patch.stats } else { unavailableStats.insert(id) }
        }
        guard !statsOnly else { return }
        previews.merge(batch) { _, next in next }
        var cost = previews.values.reduce(0) { $0 + $1.estimatedBytes }
        if cost >= cacheBudget, let index {
            if viewport == nil { viewport = index..<(index + 1) }
            let keep = previewRange(around: index)
            let offsets = Dictionary(uniqueKeysWithValues: matches.enumerated().map { ($0.element.file.id, $0.offset) })
            func distance(_ id: UUID) -> Int { offsets[id].map { abs($0 - index) } ?? Int.max }
            for id in previews.keys.sorted(by: { distance($0) > distance($1) }) {
                guard cost >= cacheBudget else { break }
                if let offset = offsets[id], keep.contains(offset) { continue }
                cost -= previews.removeValue(forKey: id)?.estimatedBytes ?? 0
            }
        }
        rebuildDiff()
    }

    private mutating func rebuildDiff() {
        var next = ReviewDiff()
        for (root, file) in matches {
            next.append(
                root: root, file: file, patch: previews[file.id],
                collapsed: collapsed.contains(file.id), expanded: expanded.contains(file.id))
        }
        diff = next
    }

    private mutating func filter() {
        let previous = index.map { matches[$0] }
        // When hiding the current file, continue from here even if earlier files are still open.
        let next = hideViewed && currentIsViewed ? nextUnviewed : nil
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        sections = [:]
        matches = []
        fileCount = 0
        viewedCount = 0
        for (root, files) in sources {
            let name = ReviewFile.display((root as NSString).lastPathComponent)
            let filtered = files.filter { file in
                guard group == nil || group == file.group,
                    search.isEmpty || (name + "/" + file.label).localizedCaseInsensitiveContains(search)
                else { return false }
                if !viewed.contains(file.id) { return true }
                viewedCount += 1
                return !hideViewed
            }
            let groups = Self.group(filtered)
            sections[root] = groups
            for group in groups { matches.append(contentsOf: group.files.map { (root, $0) }) }
            fileCount += Set(filtered.map { Data($0.name.utf8) }).count
        }
        if let next, matches.contains(where: { $0.file.id == next }) {
            selection = next
            collapsed.remove(next)
            navigation = UUID()
        } else if let previous,
            let same = matches.first(where: {
                $0.root == previous.root && $0.file.group == previous.file.group
                    && $0.file.name.utf8.elementsEqual(previous.file.name.utf8)
            })
        {
            selection = same.file.id
        } else {
            selection = matches.first?.file.id
        }
        // Filtering invalidates row offsets, but a large review should stay in windowed loading mode.
        if viewport != nil { viewport = index.map { $0..<($0 + 1) } }
        loadRequest = UUID()
        rebuildDiff()
    }

    private static func group(_ files: [ReviewFile]) -> [Section] {
        let groups = Dictionary(grouping: files, by: \.group)
        return ReviewFile.Group.allCases.compactMap { group in
            guard let items = groups[group] else { return nil }
            return Section(id: group, files: items)
        }
    }
}

struct ReviewLineCounts: View {
    let stats: ReviewFile.Stats

    var body: some View {
        HStack(spacing: 5) {
            Text("+\(stats.added)").foregroundStyle(Color(nsColor: ReviewCodeStyle.addition))
            Text("−\(stats.removed)").foregroundStyle(Color(nsColor: ReviewCodeStyle.deletion))
        }
        .font(.caption.monospacedDigit().weight(.medium)).fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(stats.added) additions, \(stats.removed) deletions")
    }
}

struct ReviewFileSidebar: View {
    @Bindable var controller: ReviewController
    let catalog: WorkspaceCatalog

    var body: some View {
        let browser = controller.browser
        let visible = controller.comparisons.filter { $0.problem != nil || browser.shows($0.id) }
        let visit = controller.visit
        VStack(spacing: 0) {
            HStack {
                Text(browser.hideViewed ? "Files left" : "Files changed").font(.headline)
                Text("\(browser.fileCount)").font(.caption.monospacedDigit().weight(.medium))
                    .padding(.horizontal, 6).padding(.vertical, 2).background(.quaternary, in: Capsule())
                Spacer(minLength: 2)
                repositoryMenu(visit: visit)
            }
            .padding(.horizontal, 14).frame(height: 44)
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter files", text: $controller.browser.query)
                    .textFieldStyle(.plain).disableAutocorrection(true)
                if !browser.query.isEmpty {
                    Button("Clear filter", systemImage: "xmark.circle.fill") { controller.browser.query = "" }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                Menu {
                    Picker("Show files", selection: $controller.browser.group) {
                        Text("All changes").tag(nil as ReviewFile.Group?)
                        ForEach(ReviewFile.Group.allCases, id: \.self) { group in
                            Text(group.rawValue).tag(group as ReviewFile.Group?)
                        }
                    }
                } label: {
                    Image(
                        systemName: browser.group == nil
                            ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                }
                .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize().help("Filter by Git status")
            }
            .padding(7).background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
            .padding(.horizontal, 12).padding(.bottom, 10)
            if let group = browser.group {
                HStack {
                    Text(group.rawValue).fontWeight(.medium)
                    Button("Show all", systemImage: "xmark.circle.fill") { controller.browser.group = nil }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                .font(.caption).padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color.accentColor.opacity(0.14), in: Capsule())
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.bottom, 10)
            }
            if browser.changeCount > 0 || browser.hideViewed {
                reviewProgress
            }
            Divider()
            ScrollViewReader { list in
                List(
                    selection: Binding(
                        get: { controller.browser.selection },
                        set: { id in
                            if let id, id != controller.browser.selection { controller.browser.jump(to: id) }
                        })
                ) {
                    ForEach(visible) { comparison in
                        if controller.comparisons.count > 1 {
                            repositoryRow(comparison, visit: visit).selectionDisabled()
                        }
                        ForEach(browser.sections[comparison.id] ?? []) { group in
                            Section {
                                ForEach(group.files) { file in
                                    fileRow(file)
                                        .contentShape(Rectangle())
                                        .onTapGesture { controller.browser.jump(to: file.id) }
                                        .tag(file.id).id(file.id)
                                }
                            } header: {
                                HStack {
                                    Text("\(group.id.rawValue) (\(group.files.count))")
                                    Spacer()
                                    if let stats = browser.totals(for: group.files) { ReviewLineCounts(stats: stats) }
                                }
                                .padding(.trailing, 8).help(group.id.explanation)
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
            HStack {
                if let comparison = controller.selectedComparison {
                    Image(systemName: "folder")
                    Text(verbatim: controller.label(for: comparison.checkout))
                        .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        .help(ReviewFile.display(comparison.id))
                }
                Spacer()
                if controller.comparisons.count > 1 {
                    Text("\(controller.comparisons.count) repos")
                }
            }
            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 14).frame(height: 38)
        }
        .background(.bar)
    }

    private var reviewProgress: some View {
        let browser = controller.browser
        return VStack(spacing: 6) {
            HStack(spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    Text("\(browser.viewedCount) of \(browser.changeCount) viewed")
                    Text("\(browser.viewedCount)/\(browser.changeCount)")
                }
                .font(.caption.monospacedDigit().weight(.medium))
                .accessibilityLabel("\(browser.viewedCount) of \(browser.changeCount) changes viewed")
                .help("Staged and unstaged changes count separately. Progress follows your file filters.")
                Spacer(minLength: 0)
                Toggle("Hide viewed", isOn: $controller.browser.hideViewed)
                    .toggleStyle(.checkbox).controlSize(.small).fixedSize()
                    .help("Show only unviewed changes in the file list and diff")
            }
            if browser.changedCount > 0 {
                Text("\(browser.changedCount) changed since viewed")
                    .font(.caption).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
            }
            ProgressView(value: Double(browser.viewedCount), total: Double(max(1, browser.changeCount)))
                .progressViewStyle(.linear).controlSize(.small).accessibilityHidden(true)
        }
        .padding(.horizontal, 14).padding(.bottom, 10)
    }

    private func repositoryMenu(visit: UUID) -> some View {
        let excluded = controller.excludedRepositoryPaths
        let roots = catalog.repositories.filter { !excluded.contains($0.path) }
        let trees = catalog.worktrees.filter { !excluded.contains($0.path) }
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
            .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden)
            .fixedSize().disabled(controller.busy).help("Add another repository to Review")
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
        Task { await controller.addRepositories(urls, visit: visit) }
    }

    private func repositoryRow(_ comparison: ReviewComparison, visit: UUID) -> some View {
        let current = comparison.id == controller.browser.root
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
            if controller.canRemoveRepository(comparison.id) {
                Button("Remove from Review", systemImage: "xmark.circle") {
                    controller.removeRepository(comparison.id, visit: visit)
                }
                .buttonStyle(.borderless).labelStyle(.iconOnly).disabled(controller.busy)
                .help("Remove this checkout from Review only")
            }
        }
        .padding(.vertical, 5).help(ReviewFile.display(comparison.id))
    }

    private func fileRow(_ file: ReviewFile) -> some View {
        let name = file.name as NSString
        let parent = name.deletingLastPathComponent
        let viewed = controller.browser.viewed.contains(file.id)
        let changed = controller.browser.changedSinceViewed.contains(file.id)
        let visit = controller.visit
        return HStack(spacing: 8) {
            icon(file, viewed: viewed, changed: changed).frame(width: 15)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: ReviewFile.display(name.lastPathComponent)).fontWeight(.medium)
                    .foregroundStyle(viewed ? .secondary : .primary)
                if let old = file.oldName {
                    Text(verbatim: "from " + ReviewFile.display(old)).font(.caption).foregroundStyle(.secondary)
                } else if !parent.isEmpty {
                    Text(verbatim: ReviewFile.display(parent)).font(.caption).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            if let stats = controller.browser.stats(for: file) { ReviewLineCounts(stats: stats) }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityValue(changed ? "Changed since viewed" : (viewed ? "Viewed" : "Not viewed"))
        .help(changed ? "Changed since viewed · " + file.label : "\(file.change): \(file.label)")
        .contextMenu {
            Button(viewed ? "Mark as Unviewed" : "Mark as Viewed") {
                Task { await controller.setViewed(!viewed, for: file.id, visit: visit) }
            }
            .disabled(viewed ? controller.busy || controller.marking != nil : !controller.canMarkViewed(file.id))
        }
    }

    @ViewBuilder private func icon(_ file: ReviewFile, viewed: Bool, changed: Bool) -> some View {
        if file.problem != nil {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
        } else if changed {
            Image(systemName: "arrow.clockwise.circle.fill").foregroundStyle(.orange)
        } else if viewed {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
        } else if file.oldName != nil {
            Image(systemName: "arrow.right").foregroundStyle(.purple)
        } else if file.before == nil {
            Image(systemName: "plus.square").foregroundStyle(Color(nsColor: ReviewCodeStyle.addition))
        } else if file.after == nil {
            Image(systemName: "minus.square").foregroundStyle(Color(nsColor: ReviewCodeStyle.deletion))
        } else {
            Image(systemName: "pencil").foregroundStyle(.blue)
        }
    }
}
