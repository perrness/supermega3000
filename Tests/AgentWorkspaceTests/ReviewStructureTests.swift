import Foundation
import Testing

@testable import AgentWorkspace

struct ReviewStructureTests {
    private let blob = ReviewBlob(mode: "100644", oid: "fixture")

    private func source(
        _ path: String, _ before: String?, _ after: String?, oldName: String? = nil,
        disk: String? = nil
    ) throws -> ReviewSource {
        let file = ReviewFile(
            group: .staged, change: "Modified", name: path, oldName: oldName,
            before: before.map { _ in blob }, after: after.map { _ in blob })
        return try ReviewSource(
            file: file, before: Data((before ?? "").utf8), after: Data((after ?? "").utf8),
            disk: disk.map { Data($0.utf8) })
    }

    private func summary(_ source: ReviewSource) throws -> ReviewStructure.Summary {
        guard case .summary(let summary) = source.structure else {
            Issue.record("Unexpected structural result: \(source.structure)")
            throw WorkspaceError("Structural summary unavailable.")
        }
        return summary
    }

    @Test(arguments: [
        (
            "Example.java", "class Example { String f(){ return \"a b\"; } }\n",
            "class Example { String f() { return \"a b\"; } }\n"
        ),
        ("Example.kt", "fun example() { println(\"a b\") }\n", "fun example() { println( \"a b\" ) }\n"),
        (
            "Example.cs", "class Example { string F() => \"a b\"; }\n",
            "class Example { string F ( ) => \"a b\"; }\n"
        ),
    ])
    func formattingAndLiteralContents(fixture: (String, String, String)) throws {
        let (path, before, formatted) = fixture
        let result = try summary(source(path, before, formatted))
        #expect(result.kind == .formatting)
        #expect(result.changes.first?.before?.lines == 1...1)
        #expect(result.changes.first?.after?.landing == 1)
        let literal = formatted.replacingOccurrences(of: "a b", with: "ab")
        #expect(try summary(source(path, before, literal)).kind == .syntax)
    }

    @Test func commentsAndKotlinNewlinesStayInEvidence() throws {
        #expect(
            try summary(source("Example.java", "class T { /* a b */ }", "class T { /* ab */ }")).kind
                == .syntax)
        #expect(
            try summary(source("Example.kt", "fun f() = (1 + 2)\n", "fun f() = (1 +\n 2)\n")).kind
                == .syntax)
    }

    @Test func methodReorderMatchesUniqueSyntaxAndLandsOnExactRawRows() throws {
        let before = "class T {\n  void first() {}\n  void second() {}\n}\n"
        let after = "class T {\n  void second() { }\n  void first() {}\n}\n"
        let file = ReviewFile(group: .staged, change: "Modified", name: "T.java", before: blob, after: blob)
        let result = try summary(source("T.java", before, after))
        #expect(result.kind == .syntax)
        let move = try #require(result.moves.first { $0.name == "second" })
        #expect(move.before?.lines == 3...3)
        #expect(move.after?.lines == 2...2)
        let patch = try ReviewPatch(Data(before.utf8), Data(after.utf8))
        var browser = ReviewFileBrowser()
        browser.load([("project", [file])])
        browser.apply([file.id: patch])
        for (side, location) in [(ReviewSource.Side.before, move.before), (.after, move.after)] {
            let line = try #require(location?.landing)
            let row = try #require(browser.diff.row(for: .init(file: file.id, side: side, line: line, exact: true)))
            let raw = try #require(browser.diff.section(at: row)?.line(at: row))
            #expect(side.number(raw) == line)
            #expect(raw.sign == (side == .before ? "-" : "+"))
        }
        #expect(browser.diff.row(for: .init(file: file.id, side: .before, line: 500, exact: true)) == nil)
    }

    @Test func firstTopLevelKotlinDeclarationCanMove() throws {
        let before = "fun a() {}\nfun b() {}\n"
        let after = "fun b() {}\nfun a() {}\n"
        let result = try summary(source("T.kt", before, after))
        let move = try #require(result.moves.first)
        let old = try #require(move.before)
        let new = try #require(move.after)
        let patch = try ReviewPatch(Data(before.utf8), Data(after.utf8))
        #expect(patch.changes.lines.contains { $0.old == old.landing && $0.sign == "-" })
        #expect(patch.changes.lines.contains { $0.new == new.landing && $0.sign == "+" })
        #expect(old.landing != new.landing)
    }

    @Test func renameAndAbsentSidesKeepFileChangesVisible() throws {
        let text = "class T {}\n"
        let rename = try summary(source("New.java", text, text, oldName: "Old.java"))
        #expect(rename.kind == .unchanged && rename.renamed && rename.changes.isEmpty)
        let added = try summary(source("T.java", nil, text))
        #expect(added.kind == .added && added.changes.first?.after?.lines == 1...1)
        #expect(added.changes.first?.before == nil)
        let deleted = try summary(source("T.java", text, nil))
        #expect(deleted.kind == .deleted && deleted.changes.first?.before?.lines == 1...1)
        #expect(deleted.changes.first?.after == nil)
    }

    @Test func methodPreviewsDistinguishOverloadsAndExposeChangesOutsideMethods() throws {
        let before = """
            class T {
              int count = 1;
              int value(int n) { return 1; }
              int value(String s) { return 2; }
            }
            """
        let after = """
            class T {
              int count = 2;
              int value(int n) { return 3; }
              int value(String s) { return 4; }
            }
            """
        let version = try #require(source("T.java", before, after).after)
        #expect(version.methods.map(\.name) == ["value", "value"])
        #expect(version.methods[0].preview.contains("value(int n)"))
        #expect(version.methods[1].preview.contains("value(String s)"))
        #expect(version.firstChangeOutsideMethods == 2)
        #expect(version.snippet(at: 2) == "int count = 2;")
    }

    @Test func nearbyMethodEditsKeepSeparateRangesAndShowBothAddedLines() throws {
        let before = """
            class T {
              int first() {
                return 1;
              }
              int second() {
                return 2;
              }
            }
            """
        let after = """
            class T {
              int first() {
                int subtotal = 1;
                return subtotal + 10;
              }
              int second() {
                return 20;
              }
            }
            """
        let patch = try ReviewPatch(Data(before.utf8), Data(after.utf8))
        #expect(patch.changes.hunks.count == 1)
        let compared = try source("T.java", before, after)
        let changes = try summary(compared).changes
        #expect(changes.compactMap(\.before?.lines) == [3...3, 6...6])
        #expect(changes.compactMap(\.after?.lines) == [3...4, 7...7])
        #expect(compared.after?.snippet(in: 3...4) == "int subtotal = 1;\nreturn subtotal + 10;")
    }

    @Test func manyEditBlocksInOneHunkRetainFormattingClassification() throws {
        func fixture(_ space: String) -> String {
            let fields = (1...301).map { "  int field\($0)\(space)=\($0);\n  int stable\($0);\n" }
            return "class T {\n" + fields.joined() + "}\n"
        }
        let before = fixture("")
        let after = fixture(" ")
        let patch = try ReviewPatch(Data(before.utf8), Data(after.utf8))
        #expect(patch.changes.hunks.count == 1)
        let result = try summary(source("T.java", before, after))
        #expect(result.kind == .formatting)
        #expect(result.changes.count == 300)
        #expect(result.omittedChanges == 1)
    }

    @Test func unsafeAndUncertainInputsUseRawFallback() throws {
        for source in [
            try source("T.java", "class T {}", "class T { void broken("),
            try source("example.py", "if True:\n  pass\n", "if True:\npass\n"),
            try source("T.cs", "#if DEBUG\nclass T {}\n#endif\n", "#if RELEASE\nclass T {}\n#endif\n"),
            try source("T.java", "class T {}\n", "class  T {}\n", disk: "class  T {}\r\n"),
        ] {
            guard case .unavailable = source.structure else {
                Issue.record("Expected raw fallback for \(source.structure)")
                continue
            }
            #expect(source.after?.display.lines.isEmpty == false)
        }
        #expect(throws: WorkspaceError.self) {
            try source("T.java", "", "\u{0}")
        }
        #expect(throws: ReviewPatch.tooLarge) {
            try source("T.java", "", String(repeating: "x", count: 17_000))
        }
    }

    @MainActor
    @Test func concurrentRefreshExpiresTheStructuralSourceRequest() async throws {
        let fixture = try GitFixture()
        let repository = try LocalRepository(path: fixture.repository.path)
        let path = repository.url.appendingPathComponent("T.java")
        try Data("class T {}\n".utf8).write(to: path)
        try fixture.git("add", "--", "T.java")
        try fixture.git("commit", "-qm", "add source")
        try Data("class  T {}\n".utf8).write(to: path)
        let controller = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        await controller.open(ReviewContext(task: WorkspaceTask(repository: repository), repository: repository))
        let request = try #require(controller.sourceRequest)
        #expect(try await summary(controller.source(request)).kind == .formatting)
        try Data("class T { int changed; }\n".utf8).write(to: path)
        async let previous: WorkspaceError? = #expect(throws: WorkspaceError.changed) {
            try await controller.source(request)
        }
        await controller.refresh(visit: controller.visit)
        _ = await previous
        let refreshed = try #require(controller.sourceRequest)
        #expect(refreshed != request)
        #expect(try await summary(controller.source(refreshed)).kind == .syntax)
    }
}
