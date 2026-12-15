import Foundation
import Testing

@testable import AgentWorkspace

struct IssueBlockTests {
    @Test func markdownKeepsBlockStructureAndInlineFormatting() throws {
        let blocks = IssueBlock.markdown(
            """
            <!-- Instructions from the issue template -->
            ## Symptoms

            **Bold** and *italic* with `inline code` and ~~obsolete~~.
            Next line

            > Expected behavior

            3. First step
            4. Second step
               - [X] **Done**
               - [ ] Pending

            ---

            ```swift
            let value = "**literal**"
                print(value)
            ```
            """)
        try #require(blocks.count == 9)
        #expect(blocks[0].content == .heading(2, AttributedString("Symptoms")))
        guard case .paragraph(let inline) = blocks[1].content else {
            Issue.record("Expected a paragraph")
            return
        }
        #expect(String(inline.characters) == "Bold and italic with inline code and obsolete.\nNext line")
        let styles = inline.runs.compactMap(\.inlinePresentationIntent)
        #expect(styles == [.stronglyEmphasized, .emphasized, .code, .strikethrough])
        #expect(blocks[2].quoted)
        #expect(blocks[3].marker == .number(3))
        #expect(blocks[4].marker == .number(4))
        #expect(blocks[5].marker == .task(checked: true) && blocks[5].depth == 2)
        #expect(blocks[6].marker == .task(checked: false) && blocks[6].depth == 2)
        #expect(blocks[6].content == .paragraph(AttributedString("Pending")))
        #expect(blocks[7].content == .divider)
        #expect(blocks[8].content == .code("let value = \"**literal**\"\n    print(value)", language: "swift"))
        #expect(IssueBlock.markdown(" \r\n  ").isEmpty)
        #expect(IssueBlock.markdown("<!-- empty template -->").isEmpty)
    }

    @Test func markdownPreservesTableColumnsAndDoesNotRepeatListMarkers() throws {
        let blocks = IssueBlock.markdown(
            """
            - Parent
              - Child

              More about the parent

            | A | B | C |
            |---|---|---|
            | 1 |   | 3 |

            After
            """)
        try #require(blocks.count == 5)
        #expect(blocks[0].marker == .bullet && blocks[0].depth == 1)
        #expect(blocks[1].marker == .bullet && blocks[1].depth == 2)
        #expect(blocks[2].marker == nil && blocks[2].depth == 1)
        let rows = [["A", "B", "C"], ["1", "", "3"]].map { $0.map { AttributedString($0) } }
        #expect(blocks[3].content == .table(rows, header: true))
        #expect(blocks[4].content == .paragraph(AttributedString("After")))
    }

    @Test func onlyWebLinksAreActiveAndEmbeddedContentStaysInert() throws {
        let blocks = IssueBlock.markdown(
            """
            [Docs](https://example.com/help) [File](file:///tmp/private) [Script](javascript:alert(1)) \
            [Login](https://user:secret@example.com) [Custom](myapp://open) [Local](../test.md)
            ![Diagram](https://example.com/tracker.png) ![](file:///private)

            <script>doSomething()</script>
            """)
        try #require(blocks.count == 2)
        guard case .paragraph(let text) = blocks[0].content else {
            Issue.record("Expected a paragraph")
            return
        }
        #expect(text.runs.compactMap { $0.link?.absoluteString } == ["https://example.com/help"])
        #expect(text.runs.allSatisfy { $0.imageURL == nil })
        #expect(String(text.characters).hasSuffix("[Image: Diagram] [Image]"))
        #expect(blocks[1].content == .paragraph(AttributedString("<script>doSomething()</script>")))
    }

    @Test func jiraPreservesNativeFormattingWithoutReparsingLiteralTextAsMarkdown() throws {
        let json = #"""
            {"type":"doc","content":[
              {"type":"heading","attrs":{"level":3},"content":[{"type":"text","text":"Steps"}]},
              {"type":"paragraph","content":[
                {"type":"text","text":"**literal** "},
                {"type":"text","text":"important","marks":[{"type":"strong"},{"type":"em"}]},
                {"type":"hardBreak"},
                {"type":"text","text":"Docs","marks":[{"type":"link","attrs":{"href":"https://example.com/docs"}}]},
                {"type":"text","text":" local","marks":[{"type":"link","attrs":{"href":"file:///tmp/private"}}]},
                {"type":"mediaInline","attrs":{"url":"https://example.com/tracker"}}]},
              {"type":"orderedList","attrs":{"order":3},"content":[{"type":"listItem","content":[
                {"type":"paragraph","content":[{"type":"text","text":"One step"}]},
                {"type":"bulletList","content":[{"type":"listItem","content":[
                  {"type":"paragraph","content":[{"type":"text","text":"Substep"}]}]}]}]}]},
              {"type":"taskList","content":[
                {"type":"taskItem","attrs":{"state":"DONE"},"content":[{"type":"text","text":"Done"}]},
                {"type":"taskItem","attrs":{"state":"TODO"},"content":[{"type":"text","text":"Next"}]}]},
              {"type":"blockquote","content":[{"type":"paragraph","content":[{"type":"text","text":"A note"}]}]},
              {"type":"codeBlock","attrs":{"language":"sh"},"content":[{"type":"text","text":"echo '*hi*'"}]},
              {"type":"rule"},
              {"type":"table","content":[{"type":"tableRow","content":[{"type":"tableHeader","content":[
                {"type":"paragraph","content":[{"type":"text","text":"Name"}]}]}]}]}]}
            """#
        let jira = try JSONDecoder().decode(JiraText.self, from: Data(json.utf8))
        let blocks = jira.blocks
        try #require(blocks.count == 10)
        #expect(blocks[0].content == .heading(3, AttributedString("Steps")))
        guard case .paragraph(let inline) = blocks[1].content else {
            Issue.record("Expected formatted Jira text")
            return
        }
        #expect(String(inline.characters) == "**literal** important\nDocs local[media]")
        #expect(inline.runs.compactMap(\.inlinePresentationIntent) == [[.stronglyEmphasized, .emphasized]])
        #expect(inline.runs.compactMap { $0.link?.absoluteString } == ["https://example.com/docs"])
        #expect(jira.value?.contains("https://") == false)
        #expect(blocks[2].marker == .number(3) && blocks[2].depth == 1)
        #expect(blocks[3].marker == .bullet && blocks[3].depth == 2)
        #expect(blocks[4].marker == .task(checked: true))
        #expect(blocks[5].marker == .task(checked: false))
        #expect(blocks[6].quoted)
        #expect(blocks[7].content == .code("echo '*hi*'", language: "sh"))
        #expect(blocks[8].content == .divider)
        #expect(blocks[9].content == .table([[AttributedString("Name")]], header: true))
    }

    @Test func jiraStringFieldsUseMarkdownForReadingAndOriginalTextForReview() throws {
        let source = "## Goal\n\n- [ ] Check the result"
        let text = try JSONDecoder().decode(JiraText.self, from: JSONEncoder().encode(source))
        #expect(text.value == source)
        #expect(text.blocks.first?.content == .heading(2, AttributedString("Goal")))
        #expect(text.blocks.last?.marker == .task(checked: false))
        let empty = try JSONDecoder().decode(JiraText.self, from: Data("null".utf8))
        #expect(empty.value == nil && empty.blocks.isEmpty)
    }

    @Test func unfamiliarJiraFormattingKeepsTheTextAndSurroundingContentReadable() throws {
        let json = #"""
            {"type":"doc","content":[{"type":"expand","attrs":{"title":"Release details"},"content":[
              {"type":"heading","attrs":{"level":"unexpected"},"content":[{"type":"text","text":"Target"}]},
              {"type":"paragraph","content":[
                {"type":"text","text":"Release ","marks":[{"type":"link","attrs":{"href":123}}]},
                {"type":"date","attrs":{"timestamp":"1690344879000"}}]},
              {"type":"mediaSingle","content":[{"type":"media","attrs":{"alt":"Account settings"}}]}
            ]}]}
            """#
        let jira = try JSONDecoder().decode(JiraText.self, from: Data(json.utf8))
        #expect(jira.value?.contains("Release") == true)
        #expect(
            jira.blocks.map(\.content) == [
                .heading(3, AttributedString("Release details")), .heading(2, AttributedString("Target")),
                .paragraph(AttributedString("Release 2023-07-26")),
                .paragraph(AttributedString("[Image: Account settings]")),
            ])
    }
}
