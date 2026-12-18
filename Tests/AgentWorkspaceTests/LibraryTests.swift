import AppKit
import Darwin
import Foundation
import Testing

@testable import AgentWorkspace

private struct LibraryFixture {
    let root = URL(fileURLWithPath: "/private/tmp/aw-library-\(UUID())", isDirectory: true)
    var home: URL { root.appendingPathComponent("home") }
    var checkout: URL { root.appendingPathComponent("project") }
    var catalog: LibraryCatalog { LibraryCatalog(home: home.path, environment: [:]) }

    func write(_ path: String, text: String = "# Sample") throws -> URL {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        return file
    }

    func link(_ path: String, to target: URL) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
    }

    func recordedCheckout(_ url: URL? = nil) throws -> LibraryCheckout {
        let path = url ?? checkout
        try FileManager.default.createDirectory(at: path.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let repository = try LocalRepository(path: path.path)
        return LibraryCheckout(ReviewCheckout(task: WorkspaceTask(repository: repository), repository: repository, managed: nil))
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

struct LibraryTests {
    @Test @MainActor func nativeLibraryContentThresholds() {
        #expect(!LibraryTextView.prefersNativeText(String(repeating: "line\n", count: 498) + "last"))
        #expect(LibraryTextView.prefersNativeText(String(repeating: "line\r\n", count: 499) + "last"))
        #expect(!LibraryTextView.prefersNativeText(String(repeating: "é", count: 8191)))
        #expect(LibraryTextView.prefersNativeText(String(repeating: "é", count: 8192)))
        let cells = Array(repeating: AttributedString(), count: 127)
        #expect(LibraryTextView.replacement(for: .table([cells], header: true)) == nil)
        #expect(LibraryTextView.replacement(for: .table([cells, [AttributedString()]], header: true)) != nil)
    }

    @Test @MainActor func nativeLibraryTextKeepsSelectionAndRestoresWrappingWidth() throws {
        _ = NSApplication.shared
        let view = LibraryTextView.TextView.configured()
        let text = String(repeating: "A log line with é and 🔧. ", count: 100) + "https://example.com\n"
        let content = LibraryTextView.Content.wrapped(text)
        view.setFrameSize(NSSize(width: 320, height: 200))
        view.show(content)
        let range = NSRange(location: 2, length: 8)
        view.setSelectedRange(range)
        let narrow = try #require(view.measure(proposedWidth: 160))
        let wide = try #require(view.measure(proposedWidth: 320))
        #expect(narrow.height > wide.height)
        #expect(view.textContainer?.containerSize.width == 320)
        #expect(view.measure(proposedWidth: 160) == narrow)
        #expect(view.measure(proposedWidth: 320) == wide)
        view.setFrameSize(NSSize(width: 240, height: 200))
        let resized = try #require(view.measure(proposedWidth: nil))
        #expect(resized.width == 240 && resized.height > wide.height && resized.height < narrow.height)
        #expect(view.measure(proposedWidth: 160) == narrow)
        #expect(view.textContainer?.containerSize.width == 240)
        view.show(content)
        #expect(view.selectedRange() == range)
        #expect(view.isSelectable && !view.isEditable)
        #expect(view.string == text)
        #expect(view.textStorage?.attribute(.link, at: text.utf16.count - 3, effectiveRange: nil) == nil)

        view.show(.wrapped("Short replacement\n"))
        let replacement = try #require(view.measure(proposedWidth: 160))
        #expect(replacement.height < narrow.height)
        #expect(view.measure(proposedWidth: 160) == replacement)
        #expect(view.textContainer?.containerSize.width == 240)

        let wideCode = String(repeating: "界", count: 1000) + "\ntrailing 🔧\n"
        view.show(.code(wideCode))
        let codeSize = try #require(view.measure(proposedWidth: 160))
        #expect(codeSize.width > 1000)
        #expect(view.string == wideCode)
    }

    @Test(arguments: [false, true])
    @MainActor func nativeLibraryTextUpdatesCanonicallyEquivalentLiteral(code: Bool) {
        _ = NSApplication.shared
        let view = LibraryTextView.TextView.configured()
        let prefix = String(repeating: "Code\n", count: 2000)
        let original = prefix + "é"
        let replacement = prefix + "e\u{301}"
        #expect(original == replacement)
        #expect(!original.utf8.elementsEqual(replacement.utf8))
        view.show(code ? .code(original) : .wrapped(original))
        #expect(view.string.utf8.elementsEqual(original.utf8))
        view.show(code ? .code(replacement) : .wrapped(replacement))
        #expect(view.string.utf8.elementsEqual(replacement.utf8))
    }

    @Test @MainActor func nativeLibraryTableKeepsSanitizedStylesAndRaggedCells() throws {
        _ = NSApplication.shared
        let blocks = IssueBlock.markdown("""
            | Heading | Column |
            | --- | --- |
            | \\*literal\\* *Italic* `code` ~~old~~ [Docs](https://example.com) [local](file:///tmp/example) | End |
            """)
        guard let block = blocks.first, case .table(let rows, let header) = block.content else {
            Issue.record("Expected a parsed Markdown table")
            return
        }
        let view = LibraryTextView.TextView.configured()
        view.show(.table(rows + [[AttributedString()], [AttributedString("Last 🔧")]], header: header))
        let storage = try #require(view.textStorage)
        try #require(storage.string == "Heading\nColumn\n*literal* Italic code old Docs local\nEnd\n\nLast 🔧\n")

        func attributes(at token: String) -> [NSAttributedString.Key: Any] {
            storage.attributes(at: (storage.string as NSString).range(of: token).location, effectiveRange: nil)
        }
        let heading = try #require(attributes(at: "Heading")[.font] as? NSFont)
        let it = try #require(attributes(at: "Italic")[.font] as? NSFont)
        #expect(NSFontManager.shared.weight(of: heading) > NSFontManager.shared.weight(of: it))
        #expect(NSFontManager.shared.traits(of: it).contains(.italicFontMask))
        #expect((attributes(at: "code")[.font] as? NSFont)?.isFixedPitch == true)
        #expect(attributes(at: "old")[.strikethroughStyle] as? Int == NSUnderlineStyle.single.rawValue)
        #expect((attributes(at: "Docs")[.link] as? URL)?.absoluteString == "https://example.com")
        #expect(attributes(at: "local")[.link] == nil)
        let size = try #require(view.measure(proposedWidth: 160))
        #expect(size.width > 160 && size.height > 70)
    }

    @Test func indexesSupportedSourcesWithoutCrawlingTheCheckout() throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanup() }
        let paths: Set<String> = [
            "home/.agents/skills/plan/SKILL.md", "home/.agents/skills/plan/references/process.md",
            "home/.agents/agents/code.TOML", "alt-codex/skills/.system/system/SKILL.md",
            "alt-codex/agents/reviewer.toml", "alt-codex/AGENTS.override.md",
            "alt-copilot/agents/check.agent.md", "alt-copilot/skills/check/SKILL.md",
            "alt-copilot/copilot-instructions.md", "alt-copilot/instructions/backend/rules.instructions.md",
            "project/.agents/skills/plan/SKILL.md", "project/.agents/subagents/check.md",
            "project/.codex/agents/reviewer.toml", "project/.github/skills/check/SKILL.md",
            "project/.github/agents/team/check.agent.md", "project/.github/agents/team/design.md",
            "project/.copilot/agents/help.agent.md", "project/.copilot/skills/build/SKILL.md",
            "project/.copilot/skills/build/docs/example.md", "project/AGENTS.md", "project/AGENTS.override.md",
            "project/.github/copilot-instructions.md", "project/.github/instructions/server/rules.instructions.md",
            "project/.agent/investigation.md", "project/.agents/reports/design.md", "project/.codex/plan.md",
            "project/docs/superpowers/specs/new-design.md", "project/docs/plans/week/plan.md", "project/plans/plan.md",
            "project/.codex/plans/plan.md", "project/.copilot/plans/plan.md", "project/.github/plans/plan.md",
        ]
        for path in paths { _ = try fixture.write(path) }
        for path in [
            "project/.git/ignored.md", "project/README.md", "project/docs/README.md", "project/project.toml",
            "project/.agents/skills/plan/script.sh", "project/.agent/child.agent.md",
            "project/.agent/copilot-instructions.md", "project/plans/node_modules/package/README.md",
            "project/plans/.build/dependencies/README.md", "project/plans/.\u{0301}hidden/README.md",
            "project/.codex/config.toml", "home/.codex/agents/old.toml",
        ] {
            _ = try fixture.write(path)
        }
        let catalog = LibraryCatalog(home: fixture.home.path, environment: [
            "CODEX_HOME": fixture.root.appendingPathComponent("alt-codex").path,
            "COPILOT_HOME": fixture.root.appendingPathComponent("alt-copilot").path,
        ])
        let checkout = try fixture.recordedCheckout()
        let result = catalog.scan(checkout: checkout)
        #expect(result.warnings.isEmpty)
        let actual = result.entries.map { String($0.id.path.dropFirst(fixture.root.path.count + 1)) }
        #expect(actual.count == paths.count)
        #expect(Set(actual) == paths)
        let plans = result.entries.filter { $0.group == .skills && $0.title == "plan" }
        #expect(Set(plans.map(\.id.scope)) == [.personal, .checkout(checkout)])
        let process = try #require(result.entries.first { $0.title == "process" })
        #expect(process.parentSkill == plans.first { $0.id.scope == .personal }?.id)
        #expect(process.matches("PERSONAL shared references/process"))
        #expect(!process.matches("checkout"))
        #expect(result.entries.first { $0.title == "code" }?.isTOML == true)
        #expect(catalog.scan(checkout: nil).entries.allSatisfy { $0.id.scope == .personal })
        #expect(LibraryCatalog(home: fixture.home.path, environment: ["CODEX_HOME": "alt-codex"])
            .scan(checkout: nil).entries.contains { $0.title == "old" })
    }

    @Test func onlyFollowsPersonalInstallationLinksAndChecksTheirTargetsAgain() throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanup() }
        let skill = try fixture.write("install/build/SKILL.md", text: "# Build")
        _ = try fixture.write("install/build/guide.md")
        let agent = try fixture.write("install/reviewer.md", text: "# Agent")
        let text = try fixture.write("install/text.txt")
        try fixture.link("home/.agents/skills/build", to: skill.deletingLastPathComponent())
        try fixture.link("home/.copilot/agents/reviewer.agent.md", to: agent)
        try fixture.link("home/.copilot/agents/text.agent.md", to: text)
        try fixture.link("home/.agents/skills/file", to: skill)
        try fixture.link("home/.agents/skills/missing", to: fixture.root.appendingPathComponent("missing"))
        try fixture.link("install/build/untrusted.md", to: agent)
        try fixture.link("project/.github/skills/work", to: skill.deletingLastPathComponent())
        try fixture.link("project/.copilot", to: fixture.home.appendingPathComponent(".copilot"))
        try fixture.link("project/AGENTS.md", to: agent)
        try fixture.link("project/.agent", to: skill.deletingLastPathComponent())
        _ = try fixture.write("project/plans/local.md")

        let checkout = try fixture.recordedCheckout()
        let result = fixture.catalog.scan(checkout: checkout)
        #expect(Set(result.entries.map(\.relativePath)) == [
            ".agents/skills/build/SKILL.md", ".agents/skills/build/guide.md", "agents/reviewer.agent.md", "plans/local.md",
        ])
        let build = try #require(result.entries.first { $0.title == "build" })
        let reviewer = try #require(result.entries.first { $0.title == "reviewer" })
        #expect(try fixture.catalog.read(build) == "# Build")
        #expect(try fixture.catalog.read(reviewer) == "# Agent")

        try FileManager.default.removeItem(at: agent)
        try fixture.link("install/reviewer.md", to: skill)
        #expect(throws: WorkflowError.self) { try fixture.catalog.read(reviewer) }
        try FileManager.default.removeItem(at: fixture.home.appendingPathComponent(".agents/skills/build"))
        try fixture.link("home/.agents/skills/build", to: fixture.root.appendingPathComponent("other"))
        #expect(throws: WorkflowError.self) { try fixture.catalog.read(build) }
        #expect(throws: WorkflowError.self) {
            try fixture.catalog.readMarkdown(fixture.checkout.appendingPathComponent("AGENTS.md"))
        }
    }

    @Test func rereadsRegularReplacementsAndRejectsUnsafeContentAndPathChanges() throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanup() }
        let plan = try fixture.write("project/plans/note.md", text: "# Original")
        let checkout = try fixture.recordedCheckout()
        let entry = try #require(fixture.catalog.scan(checkout: checkout).entries.first)
        try Data("## Revised".utf8).write(to: plan, options: .atomic)
        #expect(try fixture.catalog.read(entry) == "## Revised")
        let revised = try #require(fixture.catalog.scan(checkout: checkout).entries.first)
        #expect(revised.id == entry.id)
        #expect(revised.revision != entry.revision)
        for badBytes in [Data([0xff]), Data([0x00]), Data(repeating: 65, count: 65_537)] {
            try badBytes.write(to: plan)
            #expect(throws: WorkflowError.self) { try fixture.catalog.read(entry) }
        }
        try Data("Valid".utf8).write(to: plan)
        let hard = fixture.root.appendingPathComponent("hard.md")
        try FileManager.default.linkItem(at: plan, to: hard)
        #expect(throws: WorkflowError.self) { try fixture.catalog.read(entry) }
        try FileManager.default.removeItem(at: hard)
        try FileManager.default.removeItem(at: plan)
        try #require(mkfifo(plan.path, 0o600) == 0)
        #expect(throws: WorkflowError.self) { try fixture.catalog.read(entry) }
        try FileManager.default.removeItem(at: plan)
        #expect(throws: WorkflowError.self) { try fixture.catalog.read(entry) }
        let external = try fixture.write("outside/note.md")
        try FileManager.default.removeItem(at: plan.deletingLastPathComponent())
        try fixture.link("project/plans", to: external.deletingLastPathComponent())
        #expect(throws: WorkflowError.self) { try fixture.catalog.read(entry) }
        #expect(fixture.catalog.scan(checkout: checkout).entries.isEmpty)
    }

    @Test func combiningMarkInANameCannotHideASymlinkInTheCheckoutPath() throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanup() }
        let child = "\u{0301}folder"
        _ = try fixture.write("project/.agent/\(child)/note.md", text: "# Original")
        _ = try fixture.write("outside/\(child)/note.md", text: "# Outside")
        let checkout = try fixture.recordedCheckout()
        let entry = try #require(fixture.catalog.scan(checkout: checkout).entries.first)
        #expect(try fixture.catalog.read(entry) == "# Original")

        try FileManager.default.removeItem(at: fixture.checkout.appendingPathComponent(".agent"))
        try fixture.link("project/.agent", to: fixture.root.appendingPathComponent("outside"))
        #expect(fixture.catalog.scan(checkout: checkout).entries.isEmpty)
        #expect(throws: WorkflowError.self) { try fixture.catalog.read(entry) }
    }

    @Test func rejectsReplacedManagedGitMetadataEvenWhenCheckoutDirectoryIsUnchanged() async throws {
        let git = try GitFixture()
        let repository = try LocalRepository(path: git.repository.path)
        let task = WorkspaceTask(repository: repository)
        let tree = try await git.create(task)
        let context = ReviewContext(task: task, repository: repository, managed: tree)
        let checkout = LibraryCheckout(try #require(context.checkout))
        let note = tree.url.appendingPathComponent(".agent/plan.md")
        let pointer = tree.url.appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: note.deletingLastPathComponent(), withIntermediateDirectories: false)
        try Data("# Original".utf8).write(to: note)
        let catalog = LibraryCatalog(home: git.root.path, environment: [:])
        let entry = try #require(catalog.scan(checkout: checkout).entries.first)
        #expect(try catalog.read(entry) == "# Original")

        let originalPointer = try Data(contentsOf: pointer)
        let pointerText = String(decoding: originalPointer, as: UTF8.self)
        let admin = URL(fileURLWithPath: String(pointerText.dropFirst("gitdir: ".count).dropLast()), isDirectory: true)
        let common = admin.appendingPathComponent("commondir")
        let reverse = admin.appendingPathComponent("gitdir")
        let originalCommon = try Data(contentsOf: common)
        let originalReverse = try Data(contentsOf: reverse)
        try Data("# Replacement".utf8).write(to: note)

        func expectStale() {
            #expect(catalog.scan(checkout: checkout).entries.isEmpty)
            #expect(throws: WorkspaceError.stale) { try catalog.read(entry) }
        }

        try FileManager.default.removeItem(at: pointer)
        try FileManager.default.createDirectory(at: pointer, withIntermediateDirectories: false)
        expectStale()
        try FileManager.default.removeItem(at: pointer)
        let preservedPointer = git.root.appendingPathComponent("saved-pointer")
        try originalPointer.write(to: preservedPointer)
        try FileManager.default.createSymbolicLink(at: pointer, withDestinationURL: preservedPointer)
        expectStale()
        try FileManager.default.removeItem(at: pointer)
        for invalid in [
            "gitdir: \(admin.path)/\u{0301}nested\n",
            "gitdir: \(admin.path)\u{0}\n",
            "gitdir: \(String(repeating: "a", count: 4096))\n",
        ] {
            try Data(invalid.utf8).write(to: pointer)
            expectStale()
        }
        try originalPointer.write(to: pointer)

        try Data("../wrong\n".utf8).write(to: common)
        expectStale()
        try originalCommon.write(to: common)

        try Data("/different/.git\n".utf8).write(to: reverse)
        expectStale()
        try originalReverse.write(to: reverse)
        #expect(try catalog.read(entry) == "# Replacement")

        let preserved = admin.deletingLastPathComponent().appendingPathComponent("saved-admin")
        try FileManager.default.moveItem(at: admin, to: preserved)
        try FileManager.default.copyItem(at: preserved, to: admin)
        expectStale()
    }

    @Test(arguments: [false, true])
    func rejectsReplacedCheckoutAndAcceptsANewRecordedIdentity(managed: Bool) async throws {
        let git = try GitFixture()
        let repository = try LocalRepository(path: git.repository.path)
        let task = WorkspaceTask(repository: repository)
        let tree = if managed { try await git.create(task) } else { nil as ManagedWorktree? }
        let context = ReviewContext(task: task, repository: repository, managed: tree)
        let checkout = LibraryCheckout(try #require(context.checkout))
        let directory = URL(fileURLWithPath: checkout.path, isDirectory: true)
        let notes = directory.appendingPathComponent("plans")
        let note = notes.appendingPathComponent("plan.md")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: false)
        try Data("# Original".utf8).write(to: note)
        let catalog = LibraryCatalog(home: git.root.path, environment: [:])

        let original = try #require(catalog.scan(checkout: checkout).entries.first)
        #expect(try catalog.read(original) == "# Original")
        let moved = git.root.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: directory, to: moved)
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: moved)
        #expect(catalog.scan(checkout: checkout).entries.isEmpty)
        #expect(throws: WorkspaceError.stale) { try catalog.read(original) }
        try FileManager.default.removeItem(at: directory)

        try git.git("init", "-q", "-b", "main", directory.path, at: git.root)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: false)
        try Data("# Other repository".utf8).write(to: note)
        let stale = catalog.scan(checkout: checkout)
        #expect(stale.entries.isEmpty)
        #expect(stale.warnings.contains { $0.contains("replaced") })
        #expect(throws: WorkspaceError.stale) { try catalog.read(original) }
        #expect(try catalog.readMarkdown(note) == "# Other repository")

        let freshRepo = try LocalRepository(path: directory.path)
        let freshTask = WorkspaceTask(repository: freshRepo)
        let fresh = LibraryCheckout(ReviewCheckout(task: freshTask, repository: freshRepo, managed: nil))
        let replacement = try #require(catalog.scan(checkout: fresh).entries.first)
        #expect(replacement.id.path == original.id.path)
        #expect(replacement.id != original.id && fresh != checkout)
        #expect(try catalog.read(replacement) == "# Other repository")

        let gitDir = directory.appendingPathComponent(".git")
        try FileManager.default.moveItem(at: gitDir, to: directory.appendingPathComponent("old-git"))
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: false)
        #expect(catalog.scan(checkout: fresh).entries.isEmpty)
        #expect(throws: WorkspaceError.stale) { try catalog.read(replacement) }
    }

    @Test func checkoutRulesTakePrecedenceOverOverlappingPersonalRoots() throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanup() }
        let external = try fixture.write("install/tools/SKILL.md", text: "# Tools")
        let agent = try fixture.write("install/helper.md", text: "# Helper")
        try fixture.link("project/.codex/skills/external", to: external.deletingLastPathComponent())
        try fixture.link("project/.copilot/agents/external.agent.md", to: agent)
        try fixture.link("project/.agents/skills/external", to: external.deletingLastPathComponent())
        try fixture.link("home/.agents/skills/tools", to: external.deletingLastPathComponent())
        _ = try fixture.write("project/.codex/skills/local/SKILL.md")
        _ = try fixture.write("project/.copilot/agents/local.agent.md")
        _ = try fixture.write("project/.agents/skills/shared/SKILL.md")
        _ = try fixture.write("project-other/.codex/agents/personal.toml")
        let checkout = try fixture.recordedCheckout()
        let environment = [
            "CODEX_HOME": fixture.checkout.appendingPathComponent(".CODEX").path,
            "COPILOT_HOME": fixture.checkout.appendingPathComponent(".copilot").path,
        ]
        let catalog = LibraryCatalog(home: fixture.home.path, environment: environment)
        let entries = catalog.scan(checkout: checkout).entries
        #expect(Set(entries.map(\.title)) == ["tools", "local", "shared"])
        #expect(entries.filter { $0.title == "local" }.count == 2)
        #expect(entries.filter { $0.id.scope == .personal }.map(\.title) == ["tools"])
        #expect(LibraryCatalog(home: fixture.checkout.path, environment: environment).scan(checkout: checkout)
            .entries.allSatisfy { $0.id.scope == .checkout(checkout) })
        #expect(LibraryCatalog(home: fixture.home.path,
            environment: ["CODEX_HOME": fixture.root.appendingPathComponent("project-other/.codex").path])
            .scan(checkout: checkout).entries.contains { $0.title == "personal" && $0.id.scope == .personal })

        let volumeAlias = "/System/Volumes/Data" + fixture.checkout.path
        let aliasedCatalog = LibraryCatalog(home: fixture.home.path, environment: [
            "CODEX_HOME": volumeAlias + "/.codex", "COPILOT_HOME": volumeAlias + "/.copilot",
        ])
        if FileManager.default.fileExists(atPath: volumeAlias) {
            #expect(aliasedCatalog.scan(checkout: checkout).entries == entries)
        }

        try FileManager.default.moveItem(at: fixture.checkout, to: fixture.root.appendingPathComponent("moved"))
        try fixture.link("project/.codex/skills/external", to: external.deletingLastPathComponent())
        try fixture.link("project/.copilot/agents/external.agent.md", to: agent)
        _ = try fixture.write("project/.copilot/agents/replacement.agent.md")
        let stale = catalog.scan(checkout: checkout)
        #expect(stale.entries.map(\.title) == ["tools"])
        if FileManager.default.fileExists(atPath: volumeAlias) {
            #expect(aliasedCatalog.scan(checkout: checkout).entries == stale.entries)
        }
        #expect(try catalog.read(try #require(stale.entries.first)) == "# Tools")
    }

    @Test func skillDefinitionWithCaseVariantIsNeverAlsoARelatedDocument() throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanup() }
        let definition = try fixture.write("home/.agents/skills/sample/skill.md", text: "# Sample")
        let canonical = definition.deletingLastPathComponent().appendingPathComponent("SKILL.md")
        if !FileManager.default.fileExists(atPath: canonical.path) {
            try Data("# Sample".utf8).write(to: canonical)
        }
        _ = try fixture.write("home/.agents/skills/sample/references/guide.md")
        let entries = fixture.catalog.scan(checkout: nil).entries
        #expect(entries.map(\.title) == ["sample", "guide"])
        #expect(entries.last?.parentSkill == entries.first?.id)
    }

    @Test func deterministicallyReportsBoundedScansAndKeepsOtherLocations() throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanup() }
        for n in 0...512 { _ = try fixture.write("project/plans/item-\(n).md") }
        let tooDeep = Array(repeating: "nested", count: 10).joined(separator: "/")
        _ = try fixture.write("project/.agents/\(tooDeep)/deep.md")
        _ = try fixture.write("project/.agent/visible.md")
        let checkout = try fixture.recordedCheckout()
        let result = fixture.catalog.scan(checkout: checkout)
        #expect(result.entries.map(\.relativePath) == [".agent/visible.md"])
        #expect(result.warnings.contains { $0.contains("folder scan limit reached") })
        #expect(result.warnings.contains { $0.contains("folder depth limit reached") })
        #expect(fixture.catalog.scan(checkout: checkout) == result)
    }

    @Test func searchReturnFollowsVisibleGroupOrderAndPreservesMatchingSelection() throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanup() }
        _ = try fixture.write("home/.agents/skills/plan/SKILL.md")
        _ = try fixture.write("home/.agents/skills/plan/references/plan.md")
        _ = try fixture.write("project/plans/plan.md")
        let checkout = try fixture.recordedCheckout()
        let entries = fixture.catalog.scan(checkout: checkout).entries
        let plan = try #require(entries.first { $0.group == .notes })
        let skill = try #require(entries.first { $0.group == .skills && $0.parentSkill == nil })
        let reference = try #require(entries.first { $0.parentSkill == skill.id })
        var selection = LibrarySelection(query: "plan", collapsed: [.notes])
        #expect(selection.firstResult(in: entries)?.id == plan.id)
        selection.entry = skill.id
        #expect(selection.firstResult(in: entries)?.id == skill.id)
        selection.category = .notes
        #expect(selection.firstResult(in: entries)?.id == plan.id)
        selection.category = nil
        selection.query = ""
        selection.entry = reference.id
        #expect(selection.firstResult(in: entries)?.id == skill.id)
        selection.expandedSkills.insert(skill.id)
        #expect(selection.firstResult(in: entries)?.id == reference.id)

        selection.entry = plan.id
        selection.showingEntry = true
        selection.file = WorkflowMarkdown(url: URL(fileURLWithPath: plan.id.path))
        selection.changeCheckout(to: checkout)
        #expect(selection.entry == plan.id)
        selection.changeCheckout(to: nil)
        #expect(selection.entry == nil && !selection.showingEntry)
        #expect(selection.file?.url.path == plan.id.path)
    }

    @Test func keyboardReopenKeepsSearchWhenDiscoveredDocumentArrives() throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanup() }
        let url = try fixture.write("project/plans/plan.md")
        let checkout = try fixture.recordedCheckout()
        let entries = fixture.catalog.scan(checkout: checkout).entries
        let plan = try #require(entries.first { $0.group == .notes })
        var selection = LibrarySelection(entry: plan.id, showingEntry: true, query: "plan", category: .notes)
        #expect(selection.openedEntry(in: []) == nil)
        let searchesDiscoveredEntries = selection.prepareKeyboardOpen()
        #expect(searchesDiscoveredEntries)
        #expect(selection.openedEntry(in: entries) == nil)
        #expect(selection.entry == plan.id && selection.query == "plan" && selection.category == .notes)
        #expect(selection.firstResult(in: entries)?.id == plan.id)

        selection.file = WorkflowMarkdown(url: url)
        let searchesWhenManualFileIsOpen = selection.prepareKeyboardOpen()
        #expect(!searchesWhenManualFileIsOpen, "An already opened manual Markdown file keeps document focus")
    }

    @Test @MainActor func refreshHidesPreviousCheckoutAndDiscardsAnOutOfOrderScan() async throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanup() }
        _ = try fixture.write("project/plans/plan.md", text: "# Original")
        let alternative = try fixture.write("other/plans/plan.md", text: "# Other")
        let checkout = try fixture.recordedCheckout()
        let other = try fixture.recordedCheckout(alternative.deletingLastPathComponent().deletingLastPathComponent())
        let browser = LibraryBrowser()
        await browser.refresh(checkout: checkout, reader: fixture.catalog)
        let first = try #require(browser.results(for: checkout)?.entries.first)
        #expect(browser.results(for: other) == nil)
        let slow = SlowReader(catalog: fixture.catalog)
        let oldScan = Task { await browser.refresh(checkout: checkout, reader: slow) }
        defer { slow.unblock.signal() }
        try await waitUntil { slow.started.wait(timeout: .now()) == .success }
        await browser.refresh(checkout: other, reader: fixture.catalog)
        slow.unblock.signal()
        await oldScan.value
        #expect(browser.results(for: checkout) == nil)
        let second = try #require(browser.results(for: other)?.entries.first)
        #expect(first.id != second.id)

        try Data("# Updated".utf8).write(to: alternative, options: .atomic)
        await browser.refresh(checkout: other, reader: fixture.catalog)
        let updated = try #require(browser.results(for: other)?.entries.first)
        #expect(updated.id == second.id && updated.revision != second.revision)
        try FileManager.default.removeItem(at: alternative)
        await browser.refresh(checkout: other, reader: fixture.catalog)
        #expect(browser.results(for: other)?.entries.isEmpty == true)
    }
}

private struct SlowReader: LibraryReading {
    let catalog: LibraryCatalog
    let started = DispatchSemaphore(value: 0)
    let unblock = DispatchSemaphore(value: 0)

    func scan(checkout: LibraryCheckout?) -> LibrarySnapshot {
        let result = catalog.scan(checkout: checkout)
        started.signal()
        _ = unblock.wait(timeout: .now() + 5)
        return result
    }

    func read(_ entry: LibraryEntry) throws -> String { try catalog.read(entry) }
    func readMarkdown(_ url: URL) throws -> String { try catalog.readMarkdown(url) }
}
