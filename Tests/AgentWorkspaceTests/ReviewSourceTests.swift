import AppKit
import Foundation
import SwiftUI
import Testing

@testable import AgentWorkspace

struct ReviewSourceTests {
    @Test func stagedAndUnstagedSourceKeepsExactSidesAndMethods() throws {
        let fixture = try GitFixture()
        let url = fixture.repository.appendingPathComponent("Sample.java")
        func write(_ stage: String, ending: String = "\n") throws {
            let source = """
                class Sample {
                    Sample() { log("constructor \(stage) }"); }
                    void first() {
                        // A brace } in a comment
                        if (true) { log("\(stage) {"); }
                    }
                    void second(int \(stage)) { log("hello"); }
                    void unchanged() {}
                    void log(String text) {}
                }

                """
            try Data(source.replacingOccurrences(of: "\n", with: ending).utf8).write(to: url)
        }
        try Data("*.java text\n".utf8).write(to: fixture.repository.appendingPathComponent(".gitattributes"))
        try write("base")
        try fixture.git("add", "--", "Sample.java", ".gitattributes")
        try fixture.git("commit", "-qm", "add source")
        try write("index")
        try fixture.git("add", "--", "Sample.java")
        try write("disk", ending: "\r\n")
        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let checkout = try reader.checkout(at: fixture.repository)
        let snapshot = try reader.read(checkout)
        let staged = try #require(snapshot.files.first { $0.group == .staged })
        let unstaged = try #require(snapshot.files.first { $0.group == .unstaged })
        for (file, old, new) in [(staged, "base", "index"), (unstaged, "index", "disk")] {
            let source = try reader.source(file, in: snapshot)
            let before = try #require(source.before)
            let after = try #require(source.after)
            #expect(before.methods.map(\.name) == ["Sample", "first", "second"])
            #expect(after.methods.map(\.name) == ["Sample", "first", "second"])
            #expect(before.methods.map(\.lines) == [2...2, 3...6, 7...7])
            #expect(before.display.lines[4].text.contains(old))
            #expect(after.display.lines[4].text.contains(new))
            #expect(before.display.lines.map(\.sign) == [" ", "-", " ", " ", "-", " ", "-", " ", " ", " "])
            #expect(after.display.lines.map(\.sign) == [" ", "+", " ", " ", "+", " ", "+", " ", " ", " "])
            #expect(after.display.lines[4].text.hasSuffix("\r") == (file.group == .unstaged))
            let method = try #require(after.methods.first { $0.name == "first" })
            let focus = after.focus(method)
            #expect(focus.lines.compactMap(\.new) == [3, 4, 5, 6])
            #expect(after.change(in: method) == 5)
            #expect(
                focus.excerpt(IndexSet(integersIn: focus.lines.indices), file: file, includeCode: false)
                    == "Sample.java:3-6 (\(file.afterReference))")
            #expect(
                before.display.excerpt(IndexSet(integer: 4), file: file, includeCode: false)
                    == "Sample.java:5 (\(file.beforeReference))")
        }
        try write("later")
        #expect(throws: WorkspaceError.changed) { try reader.source(unstaged, in: snapshot) }
        #expect(try reader.source(staged, in: snapshot).after != nil)
    }

    @Test func kotlinAndCSharpSupportConstructorsAndNestedFunctions() throws {
        for (path, text, names) in [
            (
                "Sample.kt",
                """
                class Sample(val title: String) {
                    constructor() : this("}") {}
                    fun outer() {
                        fun nested() { println("{") }
                    }
                }
                """, ["constructor", "constructor", "outer", "nested"]
            ),
            (
                "Sample.cs",
                """
                class Sample {
                    Sample() { System.Console.WriteLine("}"); }
                    public void Outer() {
                        void Nested() { System.Console.WriteLine("{"); }
                        Nested();
                    }
                }
                """, ["Sample", "Outer", "Nested"]
            ),
        ] {
            let file = ReviewFile(
                group: .untracked, change: "Added", name: path,
                after: ReviewBlob(mode: "100644", oid: "test"))
            let source = try ReviewSource(file: file, before: Data(), after: Data(text.utf8), disk: nil)
            #expect(source.before == nil)
            let after = try #require(source.after)
            #expect(after.methodProblem == nil)
            #expect(after.methods.map(\.name) == names)
            #expect(after.methods.dropLast().last?.lines.contains(after.methods.last?.lines.lowerBound ?? 0) == true)
        }
    }

    @Test func kotlinTrailingIncompleteAnnotationReturnsWithoutWaitingAtEOF() throws {
        let file = ReviewFile(
            group: .untracked, change: "Added", name: "Broken.kt",
            after: ReviewBlob(mode: "100644", oid: "test"))
        for text in ["class Example\n@Deprecated", "class Example\n@Deprecated(", "class Example\n@Deprecated(note("] {
            let source = try ReviewSource(file: file, before: Data(), after: Data(text.utf8), disk: nil)
            #expect(source.after?.methodProblem != nil)
            #expect(source.after?.display.lines.count == 2)
            #expect(source.after?.display.lines.last?.text == text.split(separator: "\n").last.map(String.init))
        }
    }

    @Test func cSharpPrimaryConstructorsUseTypeHeadersWithoutBodies() throws {
        let text = """
            class Sample(
                int value) : Base(value)
            {
                int Get() => value;
            }

            struct Point(int x)
            {
                int Get() => x;
            }

            record User(string Name);
            """
        let file = ReviewFile(
            group: .untracked, change: "Added", name: "Sample.cs",
            after: ReviewBlob(mode: "100644", oid: "test"))
        let source = try ReviewSource(file: file, before: Data(), after: Data(text.utf8), disk: nil)
        let after = try #require(source.after)
        #expect(after.methods.map(\.name) == ["Sample", "Get", "Point", "Get", "User"])
        #expect(after.methods.map(\.lines) == [1...2, 4...4, 7...7, 9...9, 12...12])
    }

    @Test func cSharpPrimaryConstructorHandlesManyCommentExtras() throws {
        let comments = String(repeating: "/* comment */\n", count: 8_000)
        let text = "class Sample(int value)\n" + comments + "{ int Get() => value; }\n"
        let file = ReviewFile(
            group: .untracked, change: "Added", name: "Sample.cs",
            after: ReviewBlob(mode: "100644", oid: "test"))
        let source = try ReviewSource(file: file, before: Data(), after: Data(text.utf8), disk: nil)
        let after = try #require(source.after)
        #expect(after.methodProblem == nil)
        #expect(after.methods.map(\.lines) == [1...1, 8002...8002])
    }

    @Test func renameAndDeleteKeepOriginalPathsAndAbsentSides() throws {
        let fixture = try GitFixture()
        try Data("class Example { void kept() {} }\n".utf8)
            .write(to: fixture.repository.appendingPathComponent("Old.java"))
        try Data("class Deleted { void removed() {} }\n".utf8)
            .write(to: fixture.repository.appendingPathComponent("Deleted.java"))
        try fixture.git("add", "--", "Old.java", "Deleted.java")
        try fixture.git("commit", "-qm", "add sources")
        try fixture.git("mv", "Old.java", "New.java")
        try fixture.git("rm", "Deleted.java")
        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        let snapshot = try reader.read(reader.checkout(at: fixture.repository))
        let rename = try #require(snapshot.files.first { $0.oldName == "Old.java" })
        let renamed = try reader.source(rename, in: snapshot)
        let before = try #require(renamed.before)
        let after = try #require(renamed.after)
        #expect(before.display.lines.map(\.sign) == [" "])
        #expect(before.methods.isEmpty && after.methods.isEmpty)
        #expect(before.display.excerpt(IndexSet(integer: 0), file: rename, includeCode: false) == "Old.java:1 (HEAD)")
        #expect(after.display.excerpt(IndexSet(integer: 0), file: rename, includeCode: false) == "New.java:1 (index)")
        let deletion = try #require(snapshot.files.first { $0.name == "Deleted.java" })
        let deleted = try reader.source(deletion, in: snapshot)
        #expect(deleted.before?.methods.map(\.name) == ["removed"])
        #expect(deleted.after == nil)
    }

    @MainActor
    @Test func focusedSelectionUsesItsSideAndExpiresWhenReviewRefreshes() async throws {
        let fixture = try GitFixture()
        let repository = try LocalRepository(path: fixture.repository.path)
        let path = repository.url.appendingPathComponent("Sample.java")
        try Data("class Sample {\n  void example() {\n    before();\n  }\n}\n".utf8).write(to: path)
        try fixture.git("add", "--", "Sample.java")
        try fixture.git("commit", "-qm", "add sample")
        try Data("class Sample {\n  void example() {\n    after();\n  }\n}\n".utf8).write(to: path)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let controller = ReviewController(
            git: ReviewGit(store: WorkspaceStore(location: fixture.support)), pasteboard: board)
        let context = ReviewContext(task: WorkspaceTask(repository: repository), repository: repository)
        await controller.open(context)
        await controller.loadPreviews(visit: controller.visit, request: controller.browser.loadRequest)
        let visit = controller.visit
        let file = try #require(controller.browser.current)
        let root = try #require(controller.browser.root)
        let request = try #require(controller.sourceRequest)
        let changed = controller.browser.diff
        let source = try await controller.source(request)
        let before = try #require(source.before)
        let method = try #require(before.methods.first)
        let focused = ReviewDiff(root: root, file: file, source: before.focus(method))
        let anchor = ReviewDiff.Anchor(file: file.id, side: .before, line: before.change(in: method))
        let methodRow = try #require(focused.row(for: anchor))
        let diffRow = try #require(changed.row(for: anchor))
        #expect(focused.section(at: methodRow)?.line(at: methodRow)?.old == 3)
        #expect(changed.section(at: diffRow)?.line(at: diffRow)?.sign == "-")
        #expect(controller.browser.diff.id == changed.id && controller.browser.selection == file.id)
        let selection = IndexSet(integersIn: 1...3)
        #expect(
            controller.selectionText(selection, in: focused, visit: visit, includeCode: false, source: request)
                == "Sample.java:2-4 (index)")
        #expect(controller.copyLines(selection, in: focused, visit: visit, source: request))
        #expect(
            board.string(forType: .string)
                == "Sample.java:2-4 (index)\n```\n  void example() {\n    before();\n  }\n```")

        try Data("Unrelated edit\n".utf8).write(to: repository.url.appendingPathComponent("Unrelated.txt"))
        await controller.refresh(visit: visit)
        #expect(controller.sourceRequest == request)
        #expect(
            controller.selectionText(selection, in: focused, visit: visit, includeCode: false, source: request)
                == "Sample.java:2-4 (index)")

        try Data("class Sample {}\n".utf8).write(to: path)
        await controller.refresh(visit: visit)
        #expect(
            controller.selectionText(selection, in: focused, visit: visit, includeCode: false, source: request) == nil)
        #expect(!controller.copyLines(selection, in: focused, visit: visit, source: request))
    }

    @MainActor
    @Test func explicitLandingDoesNotRepeatWhenScrollingBackToTheFile() async throws {
        _ = NSApplication.shared
        let controller = ReviewController()
        let first = ReviewFile(group: .untracked, change: "Added", name: "First.txt")
        let second = ReviewFile(group: .untracked, change: "Added", name: "Second.txt")
        controller.browser.load([("project", [first, second])])
        let patch = try ReviewPatch(Data(), Data(String(repeating: "example\n", count: 200).utf8))
        controller.browser.apply([first.id: patch, second.id: patch])
        let position = ReviewPosition()
        let navigation = UUID()
        func document(mode: UUID? = nil) -> ReviewCodeTable {
            ReviewCodeTable(
                controller: controller, diff: controller.browser.diff, navigation: navigation,
                modeNavigation: mode, landing: mode != nil && controller.browser.selection == first.id ? 150 : nil,
                position: position, width: 500, wrap: false, copy: { _ in }, ask: nil)
        }
        let host = NSHostingView(rootView: document())
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        func layout() {
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
        }
        layout()
        let table = try #require(position.table)
        let mode = UUID()
        host.rootView = document(mode: mode)
        layout()
        try await waitUntil { table.visibleRect.intersects(table.rect(ofRow: 150)) }

        table.scroll(table.rect(ofRow: 230).origin)
        try await waitUntil { controller.browser.selection == second.id }
        host.rootView = document(mode: mode)
        layout()

        table.scroll(table.rect(ofRow: 24).origin)
        try await waitUntil { controller.browser.selection == first.id }
        table.selectRowIndexes(IndexSet(integer: 25), byExtendingSelection: false)
        host.rootView = document(mode: mode)
        layout()
        #expect(table.selectedRow == 25)
        #expect(table.visibleRect.intersects(table.rect(ofRow: 25)))
    }

    @Test func unsupportedOrIncompleteSyntaxPreservesSourceAndUnsafeContentIsRejected() throws {
        for (name, text) in [("sample.swift", "func a() {}"), ("Broken.java", "class Broken { void incomplete(")] {
            let file = ReviewFile(
                group: .untracked, change: "Added", name: name,
                after: ReviewBlob(mode: "100644", oid: "test"))
            let source = try ReviewSource(file: file, before: Data(), after: Data(text.utf8), disk: nil)
            #expect(source.after?.methodProblem != nil)
            #expect(source.after?.methods.isEmpty == true)
            #expect(source.after?.display.lines.first?.text == text)
            #expect(throws: WorkspaceError.self) {
                try ReviewSource(file: file, before: Data(), after: Data([0]), disk: nil)
            }
            #expect(throws: ReviewPatch.tooLarge) {
                try ReviewSource(
                    file: file, before: Data(), after: Data(repeating: 32, count: 16 * 1024 + 1), disk: nil)
            }
        }
    }
}
