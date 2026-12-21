import SwiftUI
import Testing

@testable import AgentWorkspace

@MainActor
struct ReviewGuideTests {
    @Test func validatesResultEnvelopeAndAcceptsPartialOutput() throws {
        let request = UUID()
        let envelope = """
            {"version":1,"request":"\(request)","futureSection":{"optional":true}}
            """
        #expect(try ReviewGuide.decode(envelope, request: request).groups == nil)
        #expect(try ReviewGuide.decode(envelope, request: request).flows == nil)
        #expect(try ReviewGuide.decode(envelope, request: request).complexity == nil)
        #expect(throws: WorkspaceError.self) { try ReviewGuide.decode(envelope, request: UUID()) }
        #expect(throws: WorkspaceError.self) {
            try ReviewGuide.decode(
                envelope.replacingOccurrences(of: "\"version\":1", with: "\"version\":2"),
                request: request)
        }
        #expect(throws: WorkspaceError.self) { try ReviewGuide.decode("not JSON", request: request) }
        #expect(throws: WorkspaceError.self) {
            try ReviewGuide.decode(String(repeating: " ", count: ReviewGuide.byteLimit) + envelope, request: request)
        }
    }

    @Test func importsFlowsAndOpensOnlyVerifiedChangedAndTrackedSource() async throws {
        let fixture = try GitFixture()
        let root = fixture.repository
        let repo = try LocalRepository(path: root.path)
        let literal = ":(glob)*.txt"
        for name in [literal, "before-rename", "deleted"] {
            try Data("first\nverified line\n".utf8).write(to: root.appendingPathComponent(name))
        }
        try Data([0, 1]).write(to: root.appendingPathComponent("binary"))
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("link").path,
            withDestinationPath: literal)
        try fixture.git("add", "--all")
        try fixture.git("commit", "-qm", "tracked flow sources")
        try fixture.git("mv", "before-rename", "after-rename")
        try fixture.git("rm", "deleted")
        try Data("entry\ncall\n".utf8).write(to: root.appendingPathComponent("tracked"))
        try Data("effect\n".utf8).write(to: root.appendingPathComponent("new"))

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let review = ReviewController(
            git: ReviewGit(store: WorkspaceStore(location: fixture.support)), pasteboard: board)
        await review.open(ReviewContext(task: WorkspaceTask(repository: repo), repository: repo))
        let draft = try #require(review.prepareGuide())
        #expect(review.activateGuide(draft))
        let request = draft.request
        let snapshot = try #require(review.snapshot)
        let entry = try #require(request.changes.first { $0.name == "tracked" })
        let renamed = try #require(request.changes.first { $0.name == "after-rename" })
        let deleted = try #require(request.changes.first { $0.name == "deleted" })
        let effect = try #require(request.changes.first { $0.name == "new" })
        #expect(request.prompt.contains(snapshot.flowRevision))

        func change(_ id: String, kind: String = "changed", side: String = "after") -> [String: Any] {
            [
                "label": id, "kind": kind,
                "anchor": ["change": id, "side": side, "start": 1, "end": 1, "label": "location"],
            ]
        }
        func tracked(_ path: String, end: Int = 2, revision: String? = nil, checkout: String? = nil) -> [String: Any] {
            [
                "label": path, "kind": "unchanged",
                "anchor": [
                    "checkout": checkout ?? repo.path,
                    "revision": revision ?? snapshot.flowRevision, "path": path, "start": 2, "end": end,
                ],
            ]
        }
        let nodes = [
            change(entry.id), tracked(literal), change(effect.id, kind: "new"),
            change(renamed.id, side: "before"), change(deleted.id, side: "before"), change(entry.id, kind: "new"),
            change(entry.id, kind: "unchanged", side: "before"),
            change(deleted.id), change(entry.id, kind: "new", side: "before"),
            tracked("before-rename"), tracked("after-rename"), tracked("deleted"), tracked("link"), tracked("binary"),
            tracked("missing"), tracked("../tracked"), tracked(root.path + "/tracked"), tracked(literal, end: 3),
            tracked(literal, revision: "HEAD"), tracked(literal, checkout: fixture.root.path),
            ["label": "Unknown handler", "kind": "unchanged"],
        ]
        let edges: [[String: Any]] = [
            ["from": 1, "to": 2, "kind": "branch", "label": "accepted"],
            ["from": 1, "to": 5, "kind": "error", "label": "throws"],
            ["from": 2, "to": 3, "kind": "async", "label": "enqueues callback"],
            ["from": 3, "kind": "external", "label": "sends a notification"],
            ["from": 1, "kind": "dynamic", "label": "handler selected at runtime"],
        ]
        let payload: [String: Any] = [
            "version": 1, "request": request.id.uuidString,
            "flows": [["title": "Entry to notification", "nodes": nodes, "edges": edges]],
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        try await review.importGuide(json)
        let guide = try #require(review.guide)
        let flow = try #require(guide.result.flows?.first)
        #expect(flow.edges.map(\.kind) == [.branch, .error, .async, .external, .dynamic])
        #expect(
            flow.nodes.map(guide.isNavigable) == Array(repeating: true, count: 7)
                + Array(repeating: false, count: nodes.count - 7))

        guard case .change(let changed)? = flow.nodes[0].anchor,
            case .tracked(let unchanged)? = flow.nodes[1].anchor,
            case .change(let oldPath)? = flow.nodes[3].anchor
        else {
            Issue.record("Expected changed and tracked anchors")
            return
        }
        let landing = try #require(review.openGuideAnchor(changed))
        #expect(landing.side == .after && landing.line == 1)
        #expect(review.openGuideAnchor(oldPath)?.side == .before)
        let originalSelection = review.browser.selection
        let source = try await review.trackedGuideSource(unchanged, request: request.id)
        let section = try #require(source.sections.first)
        let row = try #require(source.row(for: .init(file: section.file.id, side: .after, line: 2, exact: true)))
        #expect(section.line(at: row)?.text == "verified line")
        #expect(section.file.name == literal && section.sourceReference == "Commit " + snapshot.flowRevision)
        #expect(review.browser.selection == originalSelection)
        let selected = IndexSet(integersIn: (row - 1)...row)
        #expect(review.copyTrackedGuideLines(selected, in: source, anchor: unchanged, request: request.id))
        let copied = try #require(board.string(forType: .string))
        #expect(copied.contains("\(literal):1-2 (Commit \(snapshot.flowRevision))"))
        #expect(copied.contains("first\n") && copied.contains("verified line\n"))

        try Data("edit after import\n".utf8).write(to: root.appendingPathComponent("tracked"))
        await #expect(throws: WorkspaceError.self) {
            try await review.trackedGuideSource(unchanged, request: request.id)
        }
        await review.refresh(visit: review.visit)
        #expect(review.openGuideAnchor(changed) == nil)
        #expect(!review.copyTrackedGuideLines(selected, in: source, anchor: unchanged, request: request.id))
        await #expect(throws: WorkspaceError.self) { try await review.importGuide(json) }
    }

    @Test func measuresVerifiedComplexityAndOpensAdvisoryEvidence() async throws {
        let fixture = try GitFixture()
        let root = fixture.repository
        let repo = try LocalRepository(path: root.path)
        func write(_ name: String, _ body: String) throws {
            try Data(body.utf8).write(to: root.appendingPathComponent(name))
        }
        try write("Original.java", "class Original { void moved() {} void removed() {} }\n")
        try write("Gone.java", "class Gone {}\n")
        try write("Other.kt", "class Other\n")
        try write("package.json", "{}\n")
        try fixture.git("add", "--all")
        try fixture.git("commit", "-qm", "initial declarations")
        try write("Original.java", "class Original { void inserted() {} }\n")
        try write("Destination.java", "class Destination { void moved() {} }\n")
        try write("Other.kt", "interface /* retained comment */ Other {\n    fun member()\n}\n")
        try write("Valid.cs", "interface I { void Run(); } record Item(int Count);\n")
        try write("Unknown.swift", "struct Unknown {}\n")
        try write("Broken.cs", "class Broken { void incomplete(\n")
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("manifest-link").path,
            withDestinationPath: "package.json")
        try fixture.git("rm", "Gone.java")
        try fixture.git("mv", "package.json", "dependencies.txt")
        try fixture.git("add", "--all")
        try write("Destination.java", "class Destination { void moved() { return; } void working() {} }\n")

        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        await review.open(ReviewContext(task: WorkspaceTask(repository: repo), repository: repo))
        let draft = try #require(review.prepareGuide())
        #expect(review.activateGuide(draft))
        let request = draft.request
        let destination = try #require(
            request.changes.first { $0.name == "Destination.java" && $0.key.group == .staged })
        let manifest = try #require(request.changes.first { $0.oldName == "package.json" })
        let json = """
            {"version":1,"request":"\(request.id)","complexity":[
              {"observation":"Check the relocation","impact":"The call site may need to change","anchors":[
                {"change":"\(destination.id)","side":"after","start":1,"end":1,"label":"Destination"},
                {"change":"\(destination.id)","side":"after","start":2,"end":2,"label":"Missing line"},
                {"change":"unknown","side":"after","start":1,"end":1,"label":"Missing change"}]}]}
            """
        try await review.importGuide(json)
        let guide = try #require(review.guide)
        let observation = try #require(guide.result.complexity?.first)
        #expect(guide.complexitySources == [observation.anchors[0]])
        #expect(review.openGuideAnchor(observation.anchors[0])?.line == 1)
        #expect(review.openGuideAnchor(observation.anchors[1]) == nil)
        #expect(review.openGuideAnchor(observation.anchors[2]) == nil)

        let complexity = try await review.measureGuideComplexity(request.id)
        let checkout = try #require(complexity.first)
        #expect(checkout.id == repo.path)
        let staged = try #require(checkout.groups.first { $0.id == .staged })
        #expect(staged.lines == .init(added: 9, removed: 3))
        #expect(staged.linesUnavailable == 0)
        #expect(staged.declarationsAnalyzed == 5)
        #expect(staged.declarationsUnavailable == 4)
        #expect(staged.added == [.type: 2, .interface: 2, .method: 3])
        #expect(staged.removed == [.type: 2, .method: 1])
        #expect(staged.manifests == [manifest.key])
        #expect(review.openGuideChange(manifest.id))
        let unstaged = try #require(checkout.groups.first { $0.id == .unstaged })
        #expect(unstaged.lines == .init(added: 1, removed: 1))
        #expect(unstaged.added == [.method: 1])
        #expect(unstaged.removed.isEmpty)

        try write("Destination.java", "class Destination {}\n")
        await #expect(throws: WorkspaceError.self) { try await review.measureGuideComplexity(request.id) }
        await review.refresh(visit: review.visit)
        #expect(review.openGuideAnchor(observation.anchors[0]) == nil)
        #expect(!review.openGuideChange(manifest.id))
        await #expect(throws: WorkspaceError.self) { try await review.measureGuideComplexity(request.id) }
    }

    @Test(arguments: [false, true])
    func matchesMovedOverloadBeforeEditedOverload(movedFirst: Bool) throws {
        let moved = "void run(int value) { movedBody(); }"
        let edited = "void run() { oldBody(); }"
        let order = movedFirst ? [moved, edited] : [edited, moved]
        let before = "class Source { \(order.joined(separator: " ")) }"
        let after = "class Source { void run() { newBody(); } }"
        let destination = "class Destination { \(moved) }"
        func inventory(_ source: String) throws -> [ReviewComplexity.Declaration] {
            try ReviewMethodParser.inventory(Data(source.utf8), path: "Source.java")
        }
        var group = ReviewComplexity.Group(id: .committed)
        ReviewComplexity.count(
            [
                .init(before: try inventory(before), after: try inventory(after)),
                .init(before: [], after: try inventory(destination)),
            ], in: &group)
        #expect(group.added == [.type: 1])
        #expect(group.removed.isEmpty)
    }

    @Test func matchingBodiesInOtherClassesDoNotTurnEditsIntoMoves() throws {
        func source(_ name: String, _ version: Int) throws -> [ReviewComplexity.Declaration] {
            let text = "class \(name) { int version() { return \(version); } }"
            return try ReviewMethodParser.inventory(Data(text.utf8), path: name + ".java")
        }
        var group = ReviewComplexity.Group(id: .committed)
        ReviewComplexity.count(
            [
                .init(before: try source("A", 1), after: try source("A", 2)),
                .init(before: try source("B", 2), after: try source("B", 3)),
            ], in: &group)
        #expect(group.added.isEmpty && group.removed.isEmpty)
    }

    @Test func measuresChangedOperatorsAndAnnotationElements() throws {
        func changes(_ before: String, _ after: String, path: String) throws -> ReviewComplexity.Group {
            let left = try ReviewMethodParser.inventory(Data(before.utf8), path: path)
            let right = try ReviewMethodParser.inventory(Data(after.utf8), path: path)
            var group = ReviewComplexity.Group(id: .staged)
            ReviewComplexity.count([.init(before: left, after: right)], in: &group)
            return group
        }

        let plus = "class Number { public static Number operator +(Number left, Number right) => left; }"
        let minus = plus.replacingOccurrences(of: "operator +", with: "operator -")
        let bodyEdit = plus.replacingOccurrences(of: "=> left", with: "=> right")
        let body = try changes(plus, bodyEdit, path: "Number.cs")
        #expect(body.added.isEmpty && body.removed.isEmpty)
        let replacement = try changes(plus, minus, path: "Number.cs")
        #expect(replacement.added == [.method: 1] && replacement.removed == [.method: 1])

        let conversion = "class Number { public static explicit operator int(Number value) => 1; }"
        let target = try changes(
            conversion, conversion.replacingOccurrences(of: "operator int", with: "operator long"),
            path: "Number.cs")
        #expect(target.added == [.method: 1] && target.removed == [.method: 1])

        let annotation = "@interface Flag { String value(); }"
        let empty = "@interface Flag {}"
        let added = try changes(empty, annotation, path: "Flag.java")
        let removed = try changes(annotation, empty, path: "Flag.java")
        #expect(added.added == [.method: 1] && added.removed.isEmpty)
        #expect(removed.added.isEmpty && removed.removed == [.method: 1])
    }

    @Test func rejectsOversizedFlowsAndInvalidEdgePositions() throws {
        let request = UUID()
        let node = "{\"label\":\"Entry\",\"kind\":\"changed\"}"
        let invalidEdge = "{\"from\":1,\"to\":2,\"kind\":\"branch\",\"label\":\"invalid\"}"
        func json(nodes: String, edges: String) -> String {
            """
            {"version":1,"request":"\(request)","flows":[{"title":"Flow","nodes":[\(nodes)],"edges":[\(edges)]}]}
            """
        }
        #expect(throws: WorkspaceError.self) {
            try ReviewGuide.decode(json(nodes: node, edges: invalidEdge), request: request)
        }
        #expect(throws: WorkspaceError.self) {
            try ReviewGuide.decode(
                json(nodes: Array(repeating: node, count: 49).joined(separator: ","), edges: ""),
                request: request)
        }
    }

    @Test func importsGroupsAndVerifiedAnchorsAcrossCheckoutsAndKeepsViewedMarks() async throws {
        let fixture = try GitFixture()
        let extra = try GitFixture()
        let repo = try LocalRepository(path: fixture.repository.path)
        let task = WorkspaceTask.change.scoped(to: WorkspaceTask(repository: repo))
        let localPath = fixture.repository.appendingPathComponent("tracked")
        try Data("staged first\nstaged second\n".utf8).write(to: localPath)
        try fixture.git("add", "tracked")
        try Data("working first\nworking second\n".utf8).write(to: localPath)
        try Data("other checkout\n".utf8).write(to: extra.repository.appendingPathComponent("tracked"))
        try Data([0, 1, 2]).write(to: fixture.repository.appendingPathComponent("binary"))
        let omitted = fixture.repository.appendingPathComponent("oversized")
        try Data().write(to: omitted)
        let handle = try FileHandle(forWritingTo: omitted)
        try handle.truncate(atOffset: 16 * 1024 * 1024 + 1)
        try handle.close()

        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        await review.open(ReviewContext(task: task, repository: repo))
        await review.addRepositories([extra.repository], visit: review.visit)
        let draft = try #require(review.prepareGuide())
        #expect(review.activateGuide(draft))
        let request = draft.request
        let staged = try #require(request.changes.first { $0.key.group == .staged })
        let working = try #require(request.changes.first { $0.root == repo.path && $0.key.group == .unstaged })
        let other = try #require(request.changes.first { $0.root != repo.path && $0.name == "tracked" })
        #expect(Set([staged.id, working.id, other.id]).count == 3)
        let prompt = request.prompt
        #expect(ReviewPrompt.accepts(prompt))
        #expect(prompt.contains(request.id.uuidString))
        #expect(prompt.contains(task.source.id))

        let text = """
            {"version":1,"request":"\(request.id)","groups":[
              {"title":"Main checkout","changes":["\(staged.id)","Cunknown","\(staged.id)"],
                "anchors":[
                  {"change":"\(staged.id)","side":"after","start":2,"end":2,"label":"staged line"},
                  {"change":"\(staged.id)","side":"after","start":2,"end":2,"label":"staged line"},
                  {"change":"\(staged.id)","side":"after","start":2,"end":3,"label":"out of range"},
                  {"change":"\(working.id)","side":"after","start":1,"end":1,"label":"unassigned"}]},
              {"title":"Other checkout","changes":["\(staged.id)","\(other.id)"],
                "anchors":[{"change":"\(other.id)","side":"after","start":1,"end":1,"label":"other line"}]}
            ]}
            """
        let stagedFile = try #require(review.snapshot?.files.first { $0.key == staged.key })
        // The incomplete checkout blocks new checkpoints, so use the existing mark from the other checkout.
        let otherFile = try #require(review.comparisons.last?.snapshot?.files.first { $0.key == other.key })
        await review.setViewed(true, for: otherFile.id, visit: review.visit)
        #expect(review.browser.viewed == [otherFile.id])
        review.browser.hideViewed = true
        review.browser.query = "binary"
        try await review.importGuide(text)

        let guide = try #require(review.guide)
        #expect(guide.groups.map { $0.changes.map(\.id) } == [[staged.id], [other.id]])
        #expect(guide.ungrouped.map(\.name).sorted() == ["binary", "oversized", "tracked"])
        #expect(guide.invalidReferences == 1)
        #expect(guide.duplicateReferences == 3)
        let first = try #require(guide.groups.first)
        #expect(first.anchors.map { guide.isNavigable($0, in: first) } == [true, false, false])
        #expect(review.openGuideAnchor(first.anchors[1]) == nil)
        let landing = try #require(review.openGuideAnchor(first.anchors[0]))
        #expect(landing.file == stagedFile.id && landing.line == 2 && landing.side == .after)
        let source = try await review.source(#require(review.sourceRequest))
        let version = try #require(source[landing.side])
        let sourceDiff = ReviewDiff(root: repo.path, file: stagedFile, source: version.display)
        let row = try #require(
            sourceDiff.row(for: ReviewDiff.Anchor(file: landing.file, side: landing.side, line: landing.line)))
        #expect(sourceDiff.section(at: row)?.line(at: row)?.text == "staged second")
        review.browser.hideViewed = true
        #expect(review.openGuideChange(other.id))
        #expect(review.browser.selection == otherFile.id)
        #expect(review.browser.root == other.root)
        #expect(!review.browser.filtering)
        #expect(review.browser.viewed == [otherFile.id])

        let binary = try #require(guide.ungrouped.first { $0.name == "binary" })
        #expect(review.openGuideChange(binary.id))
        await review.loadPreviews(visit: review.visit, request: review.browser.loadRequest)
        let section = try #require(review.browser.diff.sections.first { $0.file.id == review.browser.selection })
        #expect(section.file.name == "binary")
        #expect(section.message != nil)
    }

    @Test func truncationKeepsUnlistedChangesUngrouped() throws {
        let fixture = try GitFixture()
        let repo = try LocalRepository(path: fixture.repository.path)
        let task = WorkspaceTask(repository: repo)
        let checkout = ReviewCheckout(task: task, repository: repo, managed: nil)
        let files = (0..<110).map { index in
            ReviewFile(
                group: .untracked, change: "Added",
                name: "file-\(index)-" + String(repeating: "x", count: 180))
        }
        let snapshot = ReviewSnapshot(
            target: ReviewTarget(checkout: checkout, branch: "main", head: "123"),
            files: files, digest: "test")
        let comparisons = [ReviewComparison(checkout: checkout, snapshot: snapshot)]
        let scope = try #require(ReviewGuideRequest.Scope(task: task, comparisons: comparisons))
        let request = ReviewGuideRequest(scope: scope, comparisons: comparisons, task: nil)
        let tail = try #require(request.changes.last)
        #expect(!request.offered.contains(tail.id))
        #expect(request.prompt.contains("manifest is truncated"))
        #expect(ReviewPrompt.accepts(request.prompt))
        let text = """
            {"version":1,"request":"\(request.id)","groups":[{"title":"Guessed","changes":["\(tail.id)"]}]}
            """
        let result = try ReviewGuide.decode(text, request: request.id)
        let guide = ReviewGuide(request: request, result: result, verified: [])
        #expect(guide.groups.first?.changes.isEmpty == true)
        #expect(guide.ungrouped.map(\.id).contains(tail.id))
    }

    @Test func complexityAndLargeRequirementsFitTheGuidePrompt() throws {
        let fixture = try GitFixture()
        let repo = try LocalRepository(path: fixture.repository.path)
        let task = WorkspaceTask(repository: repo)
        let checkout = ReviewCheckout(task: task, repository: repo, managed: nil)
        let file = ReviewFile(group: .untracked, change: "Added", name: "Source.java")
        let snapshot = ReviewSnapshot(
            target: ReviewTarget(checkout: checkout, branch: "main", head: "123"),
            files: [file], digest: "test")
        let comparisons = [ReviewComparison(checkout: checkout, snapshot: snapshot)]
        let scope = try #require(ReviewGuideRequest.Scope(task: task, comparisons: comparisons))
        let criteria = (1...24).map { "Criterion \($0) " + String(repeating: "x", count: 123) }.joined(separator: "\n")
        let requirements = try #require(ReviewRequirements.manual(criteria))
        #expect(requirements.criteria.count == 24)
        let context = ReviewPrompt.TaskContext(
            task: task, reference: String(repeating: "r", count: 180),
            title: String(repeating: "t", count: 380), description: String(repeating: "d", count: 1220))
        let request = ReviewGuideRequest(
            scope: scope, comparisons: comparisons, task: context, requirements: requirements)
        #expect(ReviewPrompt.accepts(request.prompt))
        #expect(request.offered == ["C1"])
        #expect(request.prompt.contains("R24"))
        #expect(request.prompt.contains("\"complexity\""))
    }

    @Test func regenerateKeepsPriorRequestUntilCapturedChatAcceptsPrompt() async throws {
        let fixture = try GitFixture()
        let repo = try LocalRepository(path: fixture.repository.path)
        let task = WorkspaceTask(repository: repo)
        let session = WorkspaceSession(
            id: UUID(), task: task, program: .codex,
            directory: repo.url, worktreeID: nil)
        try Data("edit\n".utf8).write(to: fixture.repository.appendingPathComponent("tracked"))
        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        await review.open(ReviewContext(task: task, repository: repo, session: session))

        let prior = try #require(review.prepareGuide())
        #expect(review.activateGuide(prior))
        let canceled = try #require(review.prepareGuide())
        #expect(canceled.request.id != prior.request.id)
        #expect(review.guideRequest?.id == prior.request.id)
        try await review.importGuide(
            """
            {"version":1,"request":"\(prior.request.id)"}
            """)

        var original: [String] = []
        var switched: [String] = []
        var chat = ReviewChat(sessionID: session.id, isAvailable: { true }) { text, current in
            guard current() else { return false }
            original.append(text)
            return true
        }
        let draft = try #require(review.prepareGuide(chat: chat))
        chat = ReviewChat(sessionID: session.id, isAvailable: { true }) { text, current in
            guard current() else { return false }
            switched.append(text)
            return true
        }
        let replacement = try #require(review.prepareGuide(chat: chat))
        let added = await draft.insert("editable guide prompt", in: review)
        #expect(added)
        #expect(original == ["editable guide prompt"])
        #expect(switched.isEmpty)
        #expect(review.guideRequest?.id == draft.request.id)
        #expect(!replacement.isCurrent(in: review))
    }

    @Test func verifiesCheckoutIdentityBeforeReadingAnchorBlobs() throws {
        let fixture = try GitFixture()
        let repo = try LocalRepository(path: fixture.repository.path)
        let checkout = ReviewCheckout(task: WorkspaceTask(repository: repo), repository: repo, managed: nil)
        try Data("edit\n".utf8).write(to: fixture.repository.appendingPathComponent("tracked"))
        try fixture.git("add", "tracked")
        let store = WorkspaceStore(location: fixture.support)
        let snapshot = try ReviewGit(store: store).read(checkout)
        let file = try #require(snapshot.files.first)
        try FileManager.default.moveItem(at: repo.url, to: fixture.root.appendingPathComponent("old-checkout"))
        try FileManager.default.createDirectory(at: repo.url, withIntermediateDirectories: true)
        let executable = fixture.root.appendingPathComponent("git-spy")
        let log = executable.appendingPathExtension("called")
        let script = """
            #!/bin/sh
            /usr/bin/touch "$0.called"
            exit 1
            """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let git = ReviewGit(store: store, git: GitClient(executable: executable))
        let anchor = ReviewGuide.Anchor(change: "C1", side: .after, start: 1, end: 1, label: "line")
        #expect(throws: WorkspaceError.self) { try git.guideAnchors([file.id: [anchor]], in: snapshot) }
        #expect(!FileManager.default.fileExists(atPath: log.path))
    }

    @Test func fileLandingScrollsNewCodeTableToSecondFile() async throws {
        _ = NSApplication.shared
        let review = ReviewController()
        let first = ReviewFile(group: .untracked, change: "Added", name: "first")
        let second = ReviewFile(group: .untracked, change: "Added", name: "second")
        review.browser.load([("project", [first, second])])
        let bytes = Data(String(repeating: "line\n", count: 200).utf8)
        review.browser.apply([first.id: try ReviewPatch(Data(), bytes), second.id: try ReviewPatch(Data(), bytes)])
        review.browser.jump(to: second.id)
        let secondHeader = try #require(review.browser.diff.sections.last?.header)
        let host = NSHostingView(
            rootView: ReviewDiffView(
                controller: review, visit: review.visit, chat: nil,
                wrap: false, finding: .constant(false), sideBySide: .constant(false),
                guideFileNavigation: review.browser.navigation))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        func codeTable(_ view: NSView) -> ReviewCodeTable.Table? {
            if let table = view as? ReviewCodeTable.Table { return table }
            return view.subviews.lazy.compactMap(codeTable).first
        }
        let table = try #require(codeTable(host))
        for _ in 0..<30 where table.visibleRect.minY < table.rect(ofRow: secondHeader).minY - 1 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(table.visibleRect.minY >= table.rect(ofRow: secondHeader).minY - 1)
    }

    @Test func rejectsChangedSnapshotAndKeepsNormalDiffAfterInvalidOrStaleOutput() async throws {
        let fixture = try GitFixture()
        let repo = try LocalRepository(path: fixture.repository.path)
        let task = WorkspaceTask(repository: repo)
        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        let path = fixture.repository.appendingPathComponent("tracked")
        try Data("first\n".utf8).write(to: path)
        await review.open(ReviewContext(task: task, repository: repo))
        let draft = try #require(review.prepareGuide())
        #expect(review.activateGuide(draft))
        let request = draft.request
        let text = """
            {"version":1,"request":"\(request.id)","overview":"A partial guide"}
            """
        try await review.importGuide(text)
        await #expect(throws: WorkspaceError.self) { try await review.importGuide("{}") }
        #expect(review.guide?.result.overview == "A partial guide")
        try Data("second\n".utf8).write(to: path)
        await #expect(throws: WorkspaceError.self) { try await review.importGuide(text) }
        await review.refresh(visit: review.visit)
        #expect(review.guide?.request.scope != review.guideScope)
        #expect(!review.openGuideChange(request.changes[0].id))
        await review.loadPreviews(visit: review.visit, request: review.browser.loadRequest)
        let diff = try #require(review.browser.diff.sections.first)
        #expect(diff.display.lines.contains { $0.text == "second" })
        let regenerated = try #require(review.prepareGuide())
        #expect(regenerated.request.scope != request.scope)
        #expect(review.activateGuide(regenerated))
        await #expect(throws: WorkspaceError.self) { try await review.importGuide(text) }

        let differentTask = WorkspaceTask.investigate.scoped(to: task)
        await review.open(ReviewContext(task: differentTask, repository: repo))
        #expect(review.guide == nil && review.guideRequest == nil)
        #expect(review.guideScope?.task == differentTask)
        await #expect(throws: WorkspaceError.self) { try await review.importGuide(text) }
    }
}
