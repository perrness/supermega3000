import SwiftUI
import Testing

@testable import AgentWorkspace

struct ReviewDiffTests {
    @Test func sideBySideProjectionKeepsRawRowsAcrossEditsContextAndMarkers() throws {
        let file = ReviewFile(group: .staged, change: "Modified", name: "file.txt")
        let absent = ReviewFile(group: .staged, change: "Modified", name: "unavailable.txt")
        let before = "shared\nold one\nold two\nshared again\nold end"
        let after = "shared\nnew one\nshared again\nnew end"
        let patch = try ReviewPatch(Data(before.utf8), Data(after.utf8))
        var diff = ReviewDiff()
        diff.append(root: "repo", file: file, patch: patch, collapsed: false, expanded: false)
        diff.append(root: "repo", file: absent, patch: nil, collapsed: false, expanded: false)
        let rows = ReviewDiffRows(diff, sideBySide: true)
        let section = diff.sections[0]
        let old = try #require(diff.matches("old one").first)
        let oldExtra = try #require(diff.matches("old two").first)
        let new = try #require(diff.matches("new one").first)
        let paired = try #require(rows.visual(for: old))
        #expect(rows.visual(for: new) == paired)
        #expect(rows.raw(at: paired, preferring: .before) == old)
        #expect(rows.raw(at: paired, preferring: .after) == new)
        #expect(rows.rawSelection(IndexSet(integer: paired)) == IndexSet([old, new]))
        let extra = try #require(rows.visual(for: oldExtra))
        #expect(rows.pair(at: extra) == .init(before: oldExtra, after: nil))
        #expect(rows.raw(at: extra, preferring: .after) == oldExtra)
        let context = try #require(diff.matches("shared again").first)
        let contextRow = try #require(rows.visual(for: context))
        #expect(rows.pair(at: contextRow) == .init(before: context, after: context))
        #expect(rows.rawSelection(IndexSet(integer: contextRow)) == IndexSet(integer: context))
        let markers = section.lines.filter { section.line(at: $0)?.text.hasPrefix("\\ No newline") == true }
        #expect(markers.count == 2)
        #expect(rows.visual(for: markers[0]) == rows.visual(for: markers[1]))
        #expect(
            rows.pair(at: try #require(rows.visual(for: markers[0]))) == .init(before: markers[0], after: markers[1]))
        #expect(rows.raw(at: try #require(rows.visual(for: diff.hunks[0]))) == diff.hunks[0])
        let loading = diff.count - 1
        #expect(rows.raw(at: try #require(rows.visual(for: loading))) == loading)
    }

    @Test @MainActor func sideBySideTableCopiesPairsAndKeepsFindOnItsRawSide() async throws {
        _ = NSApplication.shared
        let review = ReviewController()
        let file = ReviewFile(group: .staged, change: "Modified", name: "example.txt")
        let longText = String(repeating: "long text ", count: 32)
        let patch = try ReviewPatch(
            Data("before first\nbefore second\n".utf8), Data(("after first " + longText + "\nafter second\n").utf8))
        review.browser.load([("repo", [file])])
        review.browser.apply([file.id: patch])
        let diff = review.browser.diff
        let old = try #require(diff.matches("before").first)
        let new = try #require(diff.matches("after").first)
        let position = ReviewPosition()
        var copied = IndexSet()
        func document(_ split: Bool) -> ReviewCodeTable {
            ReviewCodeTable(
                controller: review, diff: diff, navigation: review.browser.navigation,
                position: position, width: 320, wrap: true, sideBySide: split,
                copy: { copied = $0 }, ask: nil)
        }
        let host = NSHostingView(rootView: document(true))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 260),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        let table = try #require(position.table)
        let pair = try #require(ReviewDiffRows(diff, sideBySide: true).visual(for: new))
        #expect(table.numberOfRows == diff.count - 2)
        #expect(table.rect(ofRow: pair).height > 21)
        #expect(table.view(atColumn: 1, row: pair, makeIfNecessary: true)?.subviews.count == 2)
        table.selectRowIndexes(IndexSet(integer: pair), byExtendingSelection: false)
        table.copy(nil)
        #expect(copied == IndexSet([old, new]))
        table.coordinator?.reveal(new, selecting: true)
        table.copy(nil)
        #expect(copied == IndexSet(integer: new))
        host.rootView = document(false)
        for _ in 0..<30 where table.numberOfRows != diff.count {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(table.numberOfRows == diff.count && table.rawSelection == IndexSet(integer: new))
        #expect(position.table === table)

        let removed = IndexSet(diff.matches("before"))
        table.selectRowIndexes(removed, byExtendingSelection: false)
        host.rootView = document(true)
        for _ in 0..<30 where table.numberOfRows == diff.count {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(table.numberOfRows == diff.count - 2)
        #expect(table.selectedRowIndexes.count == 2)
        table.copy(nil)
        #expect(copied == removed)
        table.coordinator?.beginOrdinarySelection(in: table, at: pair)
        table.copy(nil)
        #expect(copied == removed.union(IndexSet(diff.matches("after"))))
    }

    @Test @MainActor
    func syntaxAndTabExpansionAffectDisplayOnly() throws {
        let source = "\tlet url = \"https://example.org\" // source"
        let patch = try ReviewPatch(Data(), Data((source + "\n").utf8))
        let line = try #require(patch.changes.lines.last)
        let result = ReviewCodeStyle.attributed(
            line, path: "file.swift", font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        #expect(result.string == "    " + source.dropFirst())
        func color(_ token: String) -> NSColor? {
            let index = (result.string as NSString).range(of: token).location
            return result.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor
        }
        #expect(color("let") != color("url"))
        #expect(color("https") == color("example") && color("example") != color("source"))
        let file = ReviewFile(group: .untracked, change: "Added", name: "file.swift")
        #expect(patch.changes.excerpt(IndexSet(integer: 1), file: file)?.contains(source) == true)
    }

    @Test func largeReviewsLoadAllVisibleFilesAndKeepLineCountsAfterEviction() throws {
        let files = (0..<15).map { ReviewFile(group: .unstaged, change: "Modified", name: "f\($0)") }
        let patch = try ReviewPatch(Data("a\n".utf8), Data("b\n".utf8))
        var browser = ReviewFileBrowser(cacheBudget: 2 * patch.estimatedBytes)
        browser.load([("client", files)])
        let first = try #require(browser.nextBatch)
        #expect(first.ids.count == 8)
        browser.apply(Dictionary(uniqueKeysWithValues: first.ids.map { ($0, patch) }))
        #expect(browser.nextBatch == nil && browser.previews.count == 3)
        let request = browser.loadRequest
        browser.showSections(0..<7)
        #expect(request != browser.loadRequest)
        for _ in 0..<4 {
            let next = try #require(browser.nextBatch)
            browser.apply(Dictionary(uniqueKeysWithValues: next.ids.map { ($0, patch) }))
        }
        #expect(browser.nextBatch == nil && browser.previews.count == 7)
        #expect(browser.diff.sections.prefix(7).allSatisfy { $0.message == nil })
        browser.jump(to: files[14].id)
        browser.showSections(10..<15)
        for index in (10...14).reversed() {
            let next = try #require(browser.nextBatch)
            #expect(next.ids == [files[index].id])
            browser.apply([files[index].id: patch])
        }
        #expect(browser.nextBatch == nil && browser.previews.count == 5)
        #expect(browser.diff.sections.suffix(5).allSatisfy { $0.message == nil })
        #expect(browser.previews[files[0].id] == nil && browser.stats(for: files[0]) == patch.stats)

        let missing = Set(files[8..<10].map(\.id))
        #expect(browser.lineTotals(for: files) == .pending(missing))
        let document = browser.diff.id
        let counts = try ReviewPatch(Data("a\n".utf8), Data("b\n".utf8), statsOnly: true)
        #expect(counts.changes.lines.isEmpty && counts.fullFile == nil)
        browser.apply(Dictionary(uniqueKeysWithValues: missing.map { ($0, counts) }), statsOnly: true)
        #expect(browser.lineTotals(for: files) == .ready(.init(added: 15, removed: 15), unavailable: 0))
        #expect(browser.diff.id == document && browser.previews.count == 5)

        browser.setViewed(true, for: files[14].id)
        browser.hideViewed = true
        #expect(browser.selection == files[0].id && browser.nextBatch?.ids == [files[0].id])
        browser.markViewedAndAdvance()
        #expect(browser.selection == files[1].id && browser.nextBatch?.ids == [files[1].id])
    }

    @Test func filtersByStatusAndRemapsSelectionsAcrossSectionsAsPreviewsArrive() throws {
        let staged = ReviewFile(group: .staged, change: "Modified", name: "editor.swift")
        let unstaged = ReviewFile(group: .unstaged, change: "Modified", name: staged.name)
        let added = ReviewFile(group: .untracked, change: "Added", name: "test.swift")
        var browser = ReviewFileBrowser()
        browser.load([("client", [staged, unstaged, added])])
        #expect(browser.fileCount == 2 && browser.matches.count == 3)
        #expect(browser.diff.sections.map(\.file.id) == [unstaged.id, staged.id, added.id])
        let source = (1...20).map { "line \($0)\n" }.joined()
        let before = Data(source.utf8)
        let patch = try ReviewPatch(before, Data(source.replacingOccurrences(of: "line 7\n", with: "edit\n").utf8))
        browser.apply([staged.id: patch, added.id: try ReviewPatch(Data(), Data("new\n".utf8))])
        let partial = browser.diff
        let start = try #require(partial.sections.last?.header)
        let selection = IndexSet([try #require(partial.matches("edit").first), partial.count - 1])
        browser.apply([unstaged.id: patch])
        let loaded = browser.diff
        #expect(loaded.remap(start, from: partial) == loaded.sections.last?.header)
        let remapped = loaded.remapSelection(selection, from: partial)
        #expect(remapped == IndexSet([try #require(loaded.matches("edit").last), loaded.count - 1]))
        #expect(loaded.matches("line 18").isEmpty && loaded.hunks.count == 3)
        browser.toggleContext(unstaged.id)
        #expect(browser.diff.matches("line 18").count == 1)
        #expect(browser.diff.remapSelection(remapped, from: loaded).count == 2)
        let navigation = browser.navigation
        browser.track(staged.id)
        #expect(browser.navigation == navigation && browser.selection == staged.id)
        browser.toggleFile(staged.id)
        #expect(browser.diff.matches("edit").count == 1)
        browser.jump(to: staged.id)
        #expect(browser.navigation != navigation && browser.diff.matches("edit").count == 2)
        browser.group = .unstaged
        #expect(browser.fileCount == 1 && browser.diff.sections.map(\.file.id) == [unstaged.id])
        browser.query = "test"
        #expect(browser.diff.count == 0 && browser.current == nil)
        browser.group = nil
        #expect(browser.current?.id == added.id && browser.diff.matches("new").count == 1)
        browser.query = ""
        #expect(browser.current?.id == added.id)
    }

    @Test func viewingAPatchFoldsOnlyThatVersionAndIsIndependentOfManualDisclosure() throws {
        let staged = ReviewFile(group: .staged, change: "Modified", name: "editor.swift")
        let unstaged = ReviewFile(group: .unstaged, change: "Modified", name: staged.name)
        let other = ReviewFile(group: .unstaged, change: "Modified", name: staged.name)
        let patch = try ReviewPatch(Data("before\n".utf8), Data("after\n".utf8))
        var browser = ReviewFileBrowser()
        browser.load([("client", [staged, unstaged]), ("server", [other])])
        browser.apply([staged.id: patch, unstaged.id: patch, other.id: patch])
        let original = browser.diff
        let selection = IndexSet(original.matches("after"))
        #expect(browser.fileCount == 2 && browser.changeCount == 3)
        browser.setViewed(true, for: unstaged.id)
        #expect(browser.viewed == [unstaged.id] && browser.viewedCount == 1)
        #expect(browser.diff.sections.map(\.collapsed) == [true, false, false])
        #expect(browser.diff.hunks.count == 2 && browser.diff.matches("after").count == 2)
        #expect(browser.diff.remapSelection(selection, from: original) == IndexSet(browser.diff.matches("after")))

        browser.jump(to: unstaged.id)
        #expect(browser.viewedCount == 1 && browser.diff.matches("after").count == 3)
        browser.toggleFile(unstaged.id)
        browser.toggleFile(staged.id)
        #expect(browser.viewed == [unstaged.id])
        browser.setViewed(false, for: unstaged.id)
        #expect(browser.diff.sections.map(\.collapsed) == [false, true, false])
        #expect(browser.viewedCount == 0)

        browser.setViewed(true, for: unstaged.id)
        let edited = ReviewFile(group: .unstaged, change: "Modified", name: staged.name)
        browser.load([("client", [staged, edited]), ("server", [other])])
        // A recycled header can still reference the prior version.
        browser.setViewed(true, for: unstaged.id)
        #expect(browser.viewed.isEmpty && browser.viewedCount == 0)
        #expect(browser.selection == edited.id && browser.nextBatch?.ids == [edited.id])
    }

    @Test func hideViewedKeepsFilteredProgressAndAdvancesThroughRemainingChanges() throws {
        let files = (0..<5).map { ReviewFile(group: .unstaged, change: "Modified", name: "file\($0)") }
        let extra = ReviewFile(group: .untracked, change: "Added", name: "extra")
        var browser = ReviewFileBrowser()
        browser.load([("project", files + [extra])])
        browser.setViewed(true, for: files[2].id)
        browser.setViewed(true, for: extra.id)
        browser.group = .unstaged
        #expect(browser.changeCount == 5 && browser.viewedCount == 1)
        browser.jump(to: files[1].id)
        browser.markViewedAndAdvance()
        #expect(browser.selection == files[3].id)
        #expect(browser.nextBatch?.ids == [files[0].id, files[3].id, files[4].id])
        browser.track(files[2].id)
        browser.hideViewed = true
        #expect(browser.selection == files[3].id)
        #expect(browser.matches.map(\.file.id) == [files[0].id, files[3].id, files[4].id])
        #expect(browser.fileCount == 3 && browser.changeCount == 5 && browser.viewedCount == 2)
        browser.setViewed(true, for: files[3].id)
        #expect(browser.selection == files[4].id)
        browser.markViewedAndAdvance()
        #expect(browser.selection == files[0].id)
        browser.setViewed(true, for: files[0].id)
        #expect(browser.selection == nil && browser.diff.count == 0 && browser.nextBatch == nil)
        #expect(browser.viewedCount == 5 && browser.changeCount == 5)
        browser.query = "file3"
        #expect(browser.changeCount == 1 && browser.viewedCount == 1)
        browser.hideViewed = false
        #expect(browser.selection == files[3].id && browser.diff.count == 1 && browser.nextBatch == nil)
        let request = browser.loadRequest
        browser.setViewed(false, for: files[3].id)
        #expect(browser.loadRequest != request && browser.nextBatch?.ids == [files[3].id])
        browser.query = ""
        browser.group = nil
        #expect(!browser.filtering && browser.changeCount == 6 && browser.viewedCount == 5)
    }

    @Test func referencesEscapeControlCharactersAndKeepRenameSidesAndSeparateRanges() throws {
        let file = ReviewFile(
            group: .staged, change: "Renamed",
            name: "next\nfile\t.swift", oldName: "old\r.swift")
        let patch = try ReviewPatch(Data("before\nstill\nlast\n".utf8), Data("after\nstill\nlast\n".utf8))
        var document = ReviewDiff()
        document.append(root: "repo", file: file, patch: patch, collapsed: false, expanded: false)
        let section = try #require(document.sections.first)
        let selection = IndexSet([0, 1, 2, 3, 5])
        let reference = try #require(section.excerpt(selection, includeCode: false))
        #expect(reference == #"old\r.swift:1 (HEAD) → next\nfile\t.swift:1 (index), next\nfile\t.swift:3 (index)"#)
        #expect(reference.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil)
        #expect(section.excerpt(IndexSet([0, 1]), includeCode: true) == nil)
        #expect(section.excerpt(selection, includeCode: true)?.contains("-before\n+after") == true)
        #expect(document.section(at: -1) == nil && document.section(at: document.count) == nil)
    }

    @Test func changedVersionsDoNotInheritAnotherFilesSelection() throws {
        let old = ReviewFile(group: .unstaged, change: "Modified", name: "model")
        let patch = try ReviewPatch(Data("old\n".utf8), Data("new\n".utf8))
        var browser = ReviewFileBrowser()
        browser.load([("client", [old])])
        browser.apply([old.id: patch])
        let before = browser.diff
        let updated = ReviewFile(group: .unstaged, change: "Modified", name: "model")
        browser.load([("client", [updated])])
        #expect(browser.selection == updated.id && browser.previews.isEmpty)
        browser.apply([updated.id: patch])
        #expect(browser.diff.remapSelection(IndexSet(integer: 2), from: before).isEmpty)
    }
}
