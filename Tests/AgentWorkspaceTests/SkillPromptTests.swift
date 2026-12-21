import Foundation
import Testing

@testable import AgentWorkspace

@discardableResult
func writeSkill(_ name: String, to root: URL, location: String = ".agents/skills") throws -> URL {
    let folder = root.appendingPathComponent(location).appendingPathComponent(name)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent("SKILL.md")
    let definition = """
        ---
        name: \(name)
        description: A local test skill
        ---
        private definition contents
        """
    try Data(definition.utf8).write(to: file)
    return file
}

struct SkillPromptTests {
    @Test(arguments: ["description: Missing name", "name: [malformed]", "name: invalid name"])
    func folderNameDoesNotBecomeANativeSkillCommand(_ metadata: String) throws {
        let fixture = try GitFixture()
        let file = try writeSkill("orchestrate", to: fixture.repository)
        try Data("---\n\(metadata)\n---\n".utf8).write(to: file)
        let checkout = try LibraryCatalog.trustedSource(at: fixture.repository)
        let catalog = LibraryCatalog(home: fixture.root.path, environment: [:])
        let entry = try #require(catalog.scan(checkout: checkout).entries.first)
        #expect(entry.title == "orchestrate" && entry.declaredSkillName == nil)
        for provider in [Program.codex, .copilot] {
            let prompt = SkillPrompt(entry: entry, checkout: checkout, issue: nil, provider: provider, conflicts: [])
            #expect(prompt.command == nil && prompt.fallback != nil)
            #expect(
                prompt.render(request: "Review").hasPrefix(
                    "Use the skill \"orchestrate\" from \(ReviewPrompt.quote(file.path))."))
        }
    }

    @Test func providerCollisionsAndIssueFieldsUseOnlyExplicitContext() throws {
        let fixture = try GitFixture()
        try writeSkill("plan", to: fixture.repository)
        try writeSkill("plan", to: fixture.repository, location: ".codex/skills")
        let repo = try LocalRepository(path: fixture.repository.path)
        let checkout = LibraryCheckout(ReviewCheckout(task: .explore, repository: repo, managed: nil))
        let snapshot = LibraryCatalog(home: fixture.root.path, environment: [:]).scan(checkout: checkout)
        let entry = try #require(snapshot.entries.first { $0.title == "plan" && $0.provider == .shared })
        let issue = ReviewPrompt.TaskContext(
            task: .explore, reference: "FIX-4", title: "Private title",
            description: "first\r\n\tescaped \"issue\"")
        let copilot = SkillPrompt(
            entry: entry, checkout: checkout, issue: issue, provider: .copilot,
            conflicts: snapshot.collisions[entry.id] ?? [])
        #expect(copilot.command == nil)
        #expect(copilot.fallback?.contains("reserves /plan") == true)
        let plain = copilot.render(request: "Scope the change")
        #expect(plain.hasPrefix("Use the skill "))
        #expect(!plain.contains("FIX-4") && !plain.contains("Private title") && !plain.contains("first"))
        #expect(!plain.contains("private definition contents"))
        let quoted = copilot.render(
            request: "Scope the change", fields: [.description], readOnly: true, stopAfterPlan: true)
        #expect(ReviewPrompt.accepts(quoted))
        #expect(quoted.contains(ReviewPrompt.quote(try #require(issue.description))))
        #expect(quoted.contains("read-only") && quoted.contains("Stop after delivering the plan"))
        #expect(!quoted.contains("FIX-4") && !quoted.contains("Private title"))
        let codex = SkillPrompt(
            entry: entry, checkout: checkout, issue: nil, provider: .codex,
            conflicts: snapshot.collisions[entry.id] ?? [])
        #expect(codex.command == nil && codex.fallback?.contains("Multiple definitions") == true)
        let other = try #require(snapshot.entries.first { $0.title == "plan" && $0.provider == .codex })
        let unavailable = SkillPrompt(entry: other, checkout: checkout, issue: nil, provider: .copilot, conflicts: [])
        #expect(!unavailable.isCompatible && unavailable.command == nil)
    }

    @Test func orchestrateIdentifiesTheAlreadySelectedWorktree() async throws {
        let fixture = try GitFixture()
        let tree = try await fixture.create()
        try writeSkill("orchestrate", to: tree.url)
        let checkout = LibraryCheckout(ReviewCheckout(task: tree.task, repository: tree.repository, managed: tree))
        let snapshot = LibraryCatalog(home: fixture.root.path, environment: [:]).scan(checkout: checkout)
        let entry = try #require(snapshot.entries.first { $0.title == "orchestrate" })
        let prompt = SkillPrompt(entry: entry, checkout: checkout, issue: nil, provider: .codex, conflicts: [])
        let text = prompt.render(request: "Plan this")
        #expect(text.hasPrefix("$orchestrate "))
        #expect(text.contains("explicit workspace choice is Use worktree"))
        #expect(text.contains(ReviewPrompt.quote(tree.path)))
        #expect(text.contains(ReviewPrompt.quote(fixture.repository.path)))
        #expect(text.contains("Worktree Git administration directory identity"))
        #expect(text.contains("Do not create another worktree"))
    }

    enum LateChange: CaseIterable {
        case remove, replace, relink
    }

    @Test(arguments: LateChange.allCases)
    @MainActor func rejectsDefinitionChangesDuringForegroundCheck(_ change: LateChange) async throws {
        let fixture = try GitFixture()
        let checkout = try LibraryCatalog.trustedSource(at: fixture.repository)
        let installed = fixture.root.appendingPathComponent(".agents/skills/orchestrate")
        let alternate =
            change == .relink
            ? try writeSkill("orchestrate", to: fixture.root, location: "alternate")
            : nil
        let file: URL
        if change == .relink {
            file = try writeSkill("orchestrate", to: fixture.root, location: "source")
            try FileManager.default.createDirectory(
                at: installed.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                at: installed, withDestinationURL: file.deletingLastPathComponent())
        } else {
            file = try writeSkill("orchestrate", to: fixture.repository)
        }
        let reader = LibraryCatalog(home: fixture.root.path, environment: [:])
        let snapshot = reader.scan(checkout: checkout)
        let entry = try #require(snapshot.entries.first)
        var checkedForeground = false
        let chat = ReviewChat(sessionID: UUID(), provider: .codex, isAvailable: { true }) { _, isCurrent in
            checkedForeground = true
            try #require(isCurrent())
            await Task.yield()
            switch change {
            case .remove: try FileManager.default.removeItem(at: file)
            case .replace: try Data("replacement".utf8).write(to: file, options: .atomic)
            case .relink:
                let target = try #require(alternate).deletingLastPathComponent()
                try FileManager.default.removeItem(at: installed)
                try FileManager.default.createSymbolicLink(at: installed, withDestinationURL: target)
            }
            return isCurrent()
        }
        let launch = SkillLaunch(
            checkout: checkout, issue: nil, taskTitle: "Local task",
            handoff: GuardedPromptHandoff(chat: chat) { true }, reader: reader)
        let prompt = launch.prompt(for: entry, in: snapshot)
        #expect(await !launch.insert(prompt.render(request: "Review"), prompt: prompt) { true })
        #expect(checkedForeground)
    }
}
