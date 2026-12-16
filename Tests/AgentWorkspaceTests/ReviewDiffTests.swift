import AppKit
import Testing

@testable import AgentWorkspace

struct ReviewDiffTests {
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

    @Test func referencesEscapeControlCharactersAndKeepRenameSidesAndSeparateRanges() throws {
        let file = ReviewFile(group: .staged, change: "Renamed",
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
