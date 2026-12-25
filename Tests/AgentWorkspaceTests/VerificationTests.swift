import AVFoundation
import Darwin
import Foundation
import Testing

@testable import AgentWorkspace

private struct VerificationFixture {
    let git: GitFixture
    let store: WorkspaceStore
    let runner: VerificationRunner
    let context: ReviewContext

    init() throws {
        git = try GitFixture()
        let repository = try LocalRepository(path: git.repository.path)
        let home = git.root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: git.support, withIntermediateDirectories: false)
        store = WorkspaceStore(location: git.support.appendingPathComponent("Agent Workspace"))
        runner = VerificationRunner(
            library: LibraryCatalog(home: home.path, environment: [:]),
            profiles: LibraryProfileStore(support: git.support), store: store,
            environment: git.environment.merging(["PATH": "/usr/bin:/bin"]) { _, next in next })
        context = ReviewContext(task: WorkspaceTask(repository: repository), repository: repository)
    }

    static func featureMap() throws -> Data {
        let resource = try #require(Bundle.module.resourceURL)
        return try Data(contentsOf: resource.appendingPathComponent("Verification/features.json"))
    }

    func install(_ data: Data, at checkout: URL? = nil) throws -> URL {
        let folder = (checkout ?? git.repository).appendingPathComponent(".agents/skills/verify-notes-cli")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("---\nname: verify-notes-cli\ndescription: Check the notes app\n---\n".utf8)
            .write(to: folder.appendingPathComponent("SKILL.md"))
        let file = folder.appendingPathComponent("features.json")
        try data.write(to: file)
        return file
    }

    func plan(_ argv: [String], cwd: String = ".", context: ReviewContext? = nil) throws -> VerificationPlan {
        try runner.prepare(
            context: context ?? self.context, catalog: nil, source: nil,
            checks: [("example", .init(argv: argv, cwd: cwd))], journeys: [])
    }

    static let shellWaitForFile = """
        wait_for_file() {
            deadline=$(( $(/bin/date +%s) + 30 ))
            until [ -f "$1" ]; do
                if [ "$(/bin/date +%s)" -ge "$deadline" ]; then return 1; fi
                sleep 0.1
            done
        }

        """

    func awaitFile(_ url: URL) async -> Bool {
        for _ in 0..<500 {
            if FileManager.default.fileExists(atPath: url.path) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}

struct VerificationTests {
    @Test func strictProducerMapAndOrderedSelection() throws {
        let data = try VerificationFixture.featureMap()
        let recipe = try VerificationRecipe(data)
        #expect(recipe.project == "notes-cli")
        #expect(
            recipe.relevant(to: ["reject-missing-note", "add-and-read-note"]) == [
                "add-note", "read-note", "read-missing-note",
            ])
        let text = String(decoding: data, as: UTF8.self)
        let shared = text.replacingOccurrences(
            of: #""checkNames": ["read-missing-note"]"#,
            with: #""checkNames": ["read-note", "read-missing-note"]"#)
        #expect(
            try VerificationRecipe(Data(shared.utf8)).relevant(to: ["reject-missing-note", "add-and-read-note"]) == [
                "add-note", "read-note", "read-missing-note",
            ])
        for (old, new) in [
            (#""version": 1"#, #""version": 1.0"#),
            (#""version": 1"#, #""version": true"#),
            (#""version": 1"#, #""version": 1, "versio\u006e": 1"#),
            (#""surface": "cli""#, #""surface": "cli", "surface": "cli""#),
            (#""cwd": ".""#, #""cwd": "../outside""#),
            (#""cwd": ".""#, #""cwd": ".", "extra": true"#),
            (#""failurePath": true"#, #""failurePath": 1"#),
            (#""status": "unverified""#, #""status": "passed""#),
            (#""artifacts": ["evidence.json"]"#, #""artifacts": ["/tmp/other"]"#),
        ] {
            let invalid = Data(text.replacingOccurrences(of: old, with: new).utf8)
            #expect(throws: (any Error).self) { try VerificationRecipe(invalid) }
        }
        #expect(throws: (any Error).self) { try VerificationRecipe(Data([0xef, 0xbb, 0xbf]) + data) }
        #expect(throws: (any Error).self) { try VerificationRecipe(try #require(text.data(using: .utf16))) }
    }

    @Test func activeProfileGuardsSourceAndWorkingDirectory() async throws {
        let fixture = try VerificationFixture()
        let data = try VerificationFixture.featureMap()
        let file = try fixture.install(data)
        let checkout = try #require(fixture.context.checkout)
        let libraryCheckout = LibraryCheckout(checkout)
        let catalog = try fixture.runner.catalog(checkout)
        let source = try #require(catalog.sources.first)
        let plan = try fixture.runner.prepare(
            context: fixture.context, catalog: catalog, source: source,
            checks: [("add-note", try #require(source.recipe.checks["add-note"]))], journeys: [])
        _ = try fixture.runner.profiles.update(libraryCheckout) { $0.client = .copilot }
        await #expect(throws: WorkflowError.self) {
            try await fixture.runner.run(plan, cancellation: VerificationCancellation())
        }
        _ = try fixture.runner.profiles.update(libraryCheckout) { $0 = LibraryProfile() }
        try (data + Data([10])).write(to: file)
        await #expect(throws: WorkflowError.self) {
            try await fixture.runner.run(plan, cancellation: VerificationCancellation())
        }

        try FileManager.default.removeItem(at: file)
        let other = fixture.git.root.appendingPathComponent("external.json")
        try data.write(to: other)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
        let linked = try fixture.runner.catalog(checkout)
        #expect(linked.sources.isEmpty)
        #expect(!linked.problems.isEmpty)
        let path = fixture.git.repository.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: fixture.git.root)
        #expect(throws: (any Error).self) { try fixture.plan(["/bin/pwd"], cwd: "link") }
        #expect(throws: (any Error).self) { try fixture.plan(["/bin/pwd"], cwd: "../") }

        let directory = fixture.git.repository.appendingPathComponent("working")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let reviewed = try fixture.plan(["/bin/pwd"], cwd: "working")
        try FileManager.default.moveItem(at: directory, to: fixture.git.root.appendingPathComponent("moved"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        await #expect(throws: WorkflowError.self) {
            try await fixture.runner.run(reviewed, cancellation: VerificationCancellation())
        }
    }

    @Test func literalArgumentsDirtyIdentityFailureAndFreshRetry() async throws {
        let fixture = try VerificationFixture()
        let checkout = try #require(fixture.context.checkout)
        let tracked = fixture.git.repository.appendingPathComponent("tracked")
        try Data("staged\n".utf8).write(to: tracked)
        try fixture.git.git("add", "tracked")
        try Data("unstaged\n".utf8).write(to: tracked)
        try Data("untracked\n".utf8).write(to: fixture.git.repository.appendingPathComponent("untracked"))
        let marker = fixture.git.repository.appendingPathComponent("unexpected")
        let literal = #"$(touch unexpected) ; ' *"#
        let plan = try fixture.plan(["printf", "<%s>\n", literal, ""])
        #expect(plan.copyText == nil)  // A raw line break in an argument is unsuitable for terminal paste.
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        let result = try await fixture.runner.run(plan, cancellation: VerificationCancellation())
        let invocation = try #require(result.invocations.first)
        #expect(invocation.exitCode == 0)
        #expect(invocation.log == "<\(literal)>\n<>\n")
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(result.start == result.end)
        #expect(result.start.complete)
        #expect(result.start.changeState == "changed")
        #expect(result.start.revision == (try fixture.git.git("rev-parse", "HEAD")))
        #expect(result.plan.checkout == checkout)
        #expect(result.plan.context.task == fixture.context.task)
        #expect(result.startedAt <= invocation.startedAt && invocation.endedAt <= result.endedAt)
        let log = try #require(invocation.logPath)
        #expect(try Data(contentsOf: URL(fileURLWithPath: log)) == Data(invocation.log.utf8))
        let logInfo = try #require(try fileInfo(log))
        #expect(logInfo.st_mode & 0o777 == 0o600)

        let failurePlan = try fixture.plan(["/bin/sh", "-c", "printf failure >&2; exit 7"])
        let failure = try await fixture.runner.run(failurePlan, cancellation: VerificationCancellation())
        #expect(failure.failed)
        #expect(failure.invocations.first?.exitCode == 7)
        #expect(failure.invocations.first?.log == "failure")
        #expect(failure.investigation().contains(failure.id.uuidString))
        let retry = try await fixture.runner.run(
            try fixture.plan(["/bin/sh", "-c", "exit 7"]),
            cancellation: VerificationCancellation())
        #expect(retry.id != failure.id)
        #expect(retry.invocations.first?.logPath != failure.invocations.first?.logPath)
    }

    @Test func missingExecutableDoesNotFallBackToCheckout() async throws {
        let fixture = try VerificationFixture()
        let name = "fixture-only-command"
        try fixture.git.script(fixture.git.repository.appendingPathComponent(name), "touch unexpected")
        let plan = try fixture.plan([name])
        #expect(plan.commands.first?.executable == nil)
        #expect(plan.copyText == nil)
        let run = try await fixture.runner.run(plan, cancellation: VerificationCancellation())
        #expect(run.invocations.count == 1)
        #expect(run.invocations.first?.exitCode == nil)
        #expect(run.invocations.first?.problem?.contains("Executable unavailable") == true)
        #expect(
            !FileManager.default.fileExists(atPath: fixture.git.repository.appendingPathComponent("unexpected").path))
    }

    @Test @MainActor func changesDuringRunAndDelayedCompletionRemainWithOriginalCheckout() async throws {
        let fixture = try VerificationFixture()
        let clone = fixture.git.root.appendingPathComponent("second clone")
        let cloneCommand = Process()
        cloneCommand.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        cloneCommand.environment = fixture.git.environment.merging(["GIT_ALLOW_PROTOCOL": "file"]) { _, new in new }
        cloneCommand.arguments = ["clone", "--quiet", "--no-local", fixture.git.repository.path, clone.path]
        try #require(try CommandOutput(cloneCommand, timeout: 8).status == 0)
        let other = try LocalRepository(path: clone.path)
        let otherContext = ReviewContext(task: WorkspaceTask(repository: other), repository: other)
        let controller = VerificationController(runner: fixture.runner)
        let command =
            VerificationFixture.shellWaitForFile + """
                touch ignored/ready
                wait_for_file ignored/go || { touch ignored/timed-out; exit 1; }
                """
        let first = try fixture.plan(["/bin/sh", "-c", command])
        let ignored = fixture.git.repository.appendingPathComponent("ignored")
        try FileManager.default.createDirectory(at: ignored, withIntermediateDirectories: false)
        let pending = Task { await controller.execute(first) }
        defer { controller.cancel(first.id) }
        try #require(await fixture.awaitFile(ignored.appendingPathComponent("ready")))
        let sameCheckout = try fixture.plan(["/bin/true"])
        await #expect(throws: WorkspaceError.self) {
            try await fixture.runner.run(sameCheckout, cancellation: VerificationCancellation())
        }
        let second = try fixture.plan(["/bin/true"], context: otherContext)
        await controller.execute(second)
        #expect(controller.completed[otherContext]?.id == second.id)
        #expect(controller.completed[fixture.context] == nil)
        try Data("mid-run\n".utf8).write(to: fixture.git.repository.appendingPathComponent("tracked"))
        try Data().write(to: ignored.appendingPathComponent("go"))
        await pending.value
        let original = try #require(controller.completed[fixture.context])
        let separate = try #require(controller.completed[otherContext])
        #expect(original.stale)
        #expect(original.invocations.first?.exitCode == 0)
        #expect(!FileManager.default.fileExists(atPath: ignored.appendingPathComponent("timed-out").path))
        #expect(original.start.revision == separate.start.revision)
        #expect(original.plan.checkout.path != separate.plan.checkout.path)
        #expect(original.invocations.first?.logPath != separate.invocations.first?.logPath)
        #expect(separate.id == second.id && separate.start == separate.end)
    }

    @Test func copiedArgumentsRoundTripThroughShellWithCombiningMarkAfterApostrophe() throws {
        let fixture = try VerificationFixture()
        let literal = "left'\u{301} right"
        let plan = try fixture.plan(["/usr/bin/printf", "<%s>", literal, ""])
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/bin/sh")
        command.arguments = ["-c", try #require(plan.copyText)]
        let output = try CommandOutput(command, timeout: 5)
        #expect(output.status == 0)
        #expect(output.stdout == Data("<\(literal)><>".utf8))
    }

    @Test func inheritedGitRedirectsAreRemovedAndPWDIdentifiesTheReviewedDirectory() async throws {
        let fixture = try VerificationFixture()
        let other = try GitFixture()
        let working = fixture.git.repository.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: working, withIntermediateDirectories: false)
        let redirected = fixture.git.environment.merging([
            "PWD": other.repository.path,
            "GIT_DIR": other.repository.appendingPathComponent(".git").path,
            "GIT_WORK_TREE": other.repository.path,
            "GIT_INDEX_FILE": other.repository.appendingPathComponent(".git/index").path,
            "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "alias.reviewed", "GIT_CONFIG_VALUE_0": "status",
        ]) { _, replacement in replacement }
        let runner = VerificationRunner(
            library: fixture.runner.library, profiles: fixture.runner.profiles,
            store: fixture.store, environment: redirected)
        let plan = try runner.prepare(
            context: fixture.context, catalog: nil, source: nil,
            checks: [
                (
                    "location",
                    .init(
                        argv: [
                            "/bin/sh", "-c",
                            #"printf '%s\n' "$PWD" "${GIT_INDEX_FILE-unset}" "${GIT_CONFIG_COUNT-unset}"; /usr/bin/git rev-parse --show-toplevel"#,
                        ],
                        cwd: "nested")
                )
            ], journeys: [])
        let run = try await runner.run(plan, cancellation: VerificationCancellation())
        let invocation = try #require(run.invocations.first)
        #expect(invocation.exitCode == 0)
        #expect(invocation.log == working.path + "\nunset\nunset\n" + fixture.git.repository.path + "\n")
    }

    @Test @MainActor func investigationInsertsEditedTextAfterDismissAndOnlyOnce() async throws {
        final class EditorState {
            var sheetAttached = true
            var current = true
            var inserted: [String] = []
        }
        let editor = EditorState()
        let chat = ReviewChat(
            sessionID: UUID(), isAvailable: { true },
            paste: { text, current in
                guard !editor.sheetAttached, current() else { return false }
                editor.inserted.append(text)
                return true
            })
        var insertion = VerificationInvestigationInsertion()
        let handoff = GuardedPromptHandoff(chat: chat, isCurrent: { editor.current })
        insertion.queue("Edited investigation prompt", handoff: handoff, revalidate: { true })
        #expect(insertion.isPending)
        #expect(editor.inserted.isEmpty)
        editor.sheetAttached = false
        let queued = insertion.take()
        let dismissed = try #require(queued)
        #expect(await dismissed())
        #expect(editor.inserted == ["Edited investigation prompt"])
        #expect(insertion.take() == nil)
        insertion.queue(
            "Stale prompt", handoff: handoff,
            revalidate: {
                editor.current = false
                return true
            })
        let staleQueue = insertion.take()
        let stale = try #require(staleQueue)
        #expect(await stale() == false)
        #expect(editor.inserted.count == 1)
    }

    @Test @MainActor func sameCheckoutKeepsRunCancellationWhenSessionChangesAndQuitWaits() async throws {
        let fixture = try VerificationFixture()
        let checkout = try #require(fixture.context.checkout)
        let replacement = WorkspaceSession(
            id: UUID(), task: fixture.context.task, program: .shell,
            directory: fixture.git.repository, worktreeID: nil)
        let reselected = ReviewContext(
            task: fixture.context.task, repository: checkout.repository, session: replacement)
        let controller = VerificationController(runner: fixture.runner)
        let ready = fixture.git.root.appendingPathComponent("ready-for-quit")
        let marker = fixture.git.root.appendingPathComponent("orphan-output")
        let gate = fixture.git.root.appendingPathComponent("allow-child-output")
        let command =
            VerificationFixture.shellWaitForFile + """
                trap "" TERM
                (trap "" TERM; wait_for_file "$3"; status=$?; touch "$2"; exit "$status") &
                child=$!
                touch "$1"
                wait "$child"
                """
        let first = try fixture.plan(["/bin/sh", "-c", command, "verification", ready.path, marker.path, gate.path])
        let running = Task { await controller.execute(first) }
        defer { controller.cancel(first.id) }
        try #require(await fixture.awaitFile(ready))
        #expect(controller.runningID(in: reselected) == first.id)
        #expect(controller.completed[reselected] == nil)
        controller.cancel(try #require(controller.runningID(in: reselected)))
        await running.value
        #expect(controller.completed[fixture.context]?.cancelled == true)
        #expect(controller.completed[reselected] == nil)
        try FileManager.default.removeItem(at: ready)

        let second = try fixture.plan(["/bin/sh", "-c", command, "verification", ready.path, marker.path, gate.path])
        let quitting = Task { await controller.execute(second) }
        defer { controller.cancel(second.id) }
        try #require(await fixture.awaitFile(ready))
        await controller.stopForQuit()
        #expect(!controller.hasActiveRuns)
        #expect(controller.completed[fixture.context]?.id == second.id)
        #expect(controller.completed[fixture.context]?.cancelled == true)
        let later = try fixture.plan(["/bin/true"])
        await controller.execute(later)
        #expect(controller.completed[fixture.context]?.id == second.id)
        controller.resumeAfterCancelledQuit()
        await controller.execute(later)
        #expect(controller.completed[fixture.context]?.id == later.id)
        await quitting.value
        try Data().write(to: gate)
        try await Task.sleep(for: .seconds(1))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test(arguments: [false, true])
    func branchSwitchAndLaunchAreBlockedDuringVerification(launch: Bool) async throws {
        let fixture = try VerificationFixture()
        let origin = fixture.git.root.appendingPathComponent("origin")
        try FileManager.default.copyItem(at: fixture.git.repository, to: origin)
        try fixture.git.git("remote", "add", "origin", origin.path)
        try Data("upstream\n".utf8).write(to: origin.appendingPathComponent("tracked"))
        try fixture.git.git("commit", "-qam", "upstream", at: origin)
        let upstream = try fixture.git.git("rev-parse", "main", at: origin)
        try fixture.git.git("switch", "-qc", "topic")
        try fixture.git.git("commit", "--allow-empty", "-qm", "topic")
        let tmux = fixture.git.root.appendingPathComponent("tmux")
        let attemptedLaunch = fixture.git.root.appendingPathComponent("attempted-launch")
        try fixture.git.script(tmux, "/usr/bin/touch '\(attemptedLaunch.path)'\nexit 1")
        var environment = fixture.git.environment
        environment["PATH"] = fixture.git.root.path + ":/usr/bin:/bin"
        let manager = SessionManager(environment: environment, store: fixture.store)
        let repo = try #require(fixture.context.checkout?.repository)
        let snapshot = try manager.snapshot(repo)
        let main = try #require(snapshot.main)
        let current = try #require(snapshot.current)
        let change = try snapshot.change(to: main, latest: true, newName: launch ? "new-topic" : nil)
        let size = try #require(TerminalSize(columns: 80, rows: 24))
        let beforeRefs = try fixture.git.git("show-ref")
        let beforeIndex = try fixture.git.git("ls-files", "--stage")
        let tracked = fixture.git.repository.appendingPathComponent("tracked")
        let beforeContents = try Data(contentsOf: tracked)

        let ready = fixture.git.root.appendingPathComponent("verification-ready")
        let gate = fixture.git.root.appendingPathComponent("verification-release")
        let command = VerificationFixture.shellWaitForFile + #"touch "$1"; wait_for_file "$2""#
        let plan = try fixture.plan(["/bin/sh", "-c", command, "verification", ready.path, gate.path])
        let cancellation = VerificationCancellation()
        let running = Task { try await fixture.runner.run(plan, cancellation: cancellation) }
        defer { cancellation.cancel() }
        try #require(await fixture.awaitFile(ready))

        let occupied = WorkspaceError(
            "An agent run, verification, a branch change, or worktree removal is already using this checkout.")
        if launch {
            await #expect(throws: occupied) {
                try await manager.start(task: fixture.context.task, program: .shell, plan: .branch(change), size: size)
            }
        } else {
            await #expect(throws: occupied) { try await manager.switchBranch(change) }
        }
        #expect(try fixture.git.git("symbolic-ref", "--short", "HEAD") == current.name)
        #expect(try fixture.git.git("rev-parse", "HEAD") == current.tip)
        #expect(try fixture.git.git("show-ref") == beforeRefs)
        #expect(try fixture.git.git("ls-files", "--stage") == beforeIndex)
        #expect(try Data(contentsOf: tracked) == beforeContents)
        #expect(!FileManager.default.fileExists(atPath: attemptedLaunch.path))

        try Data().write(to: gate)
        #expect(try await running.value.invocations.first?.exitCode == 0)
        if launch {
            // The tmux stand-in exits after recording that Start reached the launcher.
            await #expect(throws: WorkspaceError.self) {
                try await manager.start(task: fixture.context.task, program: .shell, plan: .branch(change), size: size)
            }
            #expect(FileManager.default.fileExists(atPath: attemptedLaunch.path))
            #expect(try fixture.git.git("rev-parse", "main") == main.tip)
        } else {
            try await manager.switchBranch(change)
        }
        #expect(try fixture.git.git("symbolic-ref", "--short", "HEAD") == change.branch)
        #expect(try fixture.git.git("rev-parse", "HEAD") == upstream)
        #expect(try fixture.git.git("rev-parse", "origin/main") == upstream)
        #expect(try Data(contentsOf: tracked) == Data("upstream\n".utf8))
    }

    @Test func branchFetchBlocksVerificationOnlyInTheChangingCheckout() async throws {
        let fixture = try VerificationFixture()
        let origin = fixture.git.root.appendingPathComponent("origin")
        try FileManager.default.copyItem(at: fixture.git.repository, to: origin)
        try fixture.git.git("remote", "add", "origin", origin.path)
        try fixture.git.git("commit", "--allow-empty", "-qm", "upstream", at: origin)
        let upstream = try fixture.git.git("rev-parse", "main", at: origin)
        let ready = fixture.git.root.appendingPathComponent("fetch-ready")
        let gate = fixture.git.root.appendingPathComponent("fetch-release")
        let git = fixture.git.root.appendingPathComponent("gated-git")
        try fixture.git.script(
            git,
            VerificationFixture.shellWaitForFile + """
                for arg in "$@"; do
                    if [ "$arg" = fetch ]; then
                        touch '\(ready.path)'
                        wait_for_file '\(gate.path)' || exit 1
                        break
                    fi
                done
                exec /usr/bin/git "$@"
                """)
        let manager = SessionManager(
            environment: fixture.git.environment, store: fixture.store,
            git: GitClient(executable: git))
        let repo = try #require(fixture.context.checkout?.repository)
        let preview = try await manager.preview(task: .investigate, at: fixture.git.repository)
        let base = try #require(preview.bases.first { $0.name == "main" })
        let catalog = try await manager.create(preview, from: base)
        let tree = try #require(catalog.workspace(for: preview.task))
        let sibling = ReviewContext(task: preview.task, repository: repo, managed: tree)
        let otherPlan = try fixture.plan(["/bin/sh", "-c", "exit 0"], context: sibling)
        let plan = try fixture.plan(["/bin/sh", "-c", "exit 0"])
        let snapshot = try manager.snapshot(repo)
        let change = try snapshot.change(to: try #require(snapshot.main), latest: true)
        let switching = Task { try await manager.switchBranch(change) }
        defer { try? Data().write(to: gate) }
        try #require(await fixture.awaitFile(ready))

        let occupied = WorkspaceError(
            "An agent run, verification, a branch change, or worktree removal is already using this checkout.")
        await #expect(throws: occupied) {
            try await fixture.runner.run(plan, cancellation: VerificationCancellation())
        }
        let other = try await fixture.runner.run(otherPlan, cancellation: VerificationCancellation())
        #expect(other.invocations.first?.exitCode == 0)

        try Data().write(to: gate)
        try await switching.value
        #expect(try fixture.git.git("rev-parse", "HEAD") == upstream)
        let later = try await fixture.runner.run(
            fixture.plan(["/bin/sh", "-c", "exit 0"]), cancellation: VerificationCancellation())
        #expect(later.invocations.first?.exitCode == 0)
    }

    @Test func heldReservationBlocksOtherUsesUntilItIsReleased() async throws {
        let fixture = try VerificationFixture()
        let repository = try #require(fixture.context.checkout?.repository)
        let plan = try fixture.plan(["/bin/sh", "-c", "exit 0"])
        let first = try #require(
            try CheckoutReservation.acquire(repository.path, identity: repository.directory))
        defer { first.release() }
        #expect(try CheckoutReservation.acquire(repository.path, identity: repository.directory) == nil)
        await #expect(throws: CheckoutReservation.busy) {
            try await fixture.runner.run(plan, cancellation: VerificationCancellation())
        }

        first.release()
        let second = try #require(
            try CheckoutReservation.acquire(repository.path, identity: repository.directory))
        // Releasing twice must not free the reservation that replaced it.
        first.release()
        #expect(try CheckoutReservation.acquire(repository.path, identity: repository.directory) == nil)
        second.release()
        let run = try await fixture.runner.run(plan, cancellation: VerificationCancellation())
        #expect(run.invocations.first?.exitCode == 0)
    }

    @Test func reservationRejectsAReplacedCheckout() throws {
        let fixture = try VerificationFixture()
        let repository = try #require(fixture.context.checkout?.repository)
        let moved = fixture.git.root.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: fixture.git.repository, to: moved)
        #expect(throws: WorkspaceError.stale) {
            try CheckoutReservation.acquire(repository.path, identity: repository.directory)
        }
        try FileManager.default.createDirectory(at: fixture.git.repository, withIntermediateDirectories: false)
        #expect(throws: WorkspaceError.stale) {
            try CheckoutReservation.acquire(repository.path, identity: repository.directory)
        }
    }

    @Test func managedRemovalAndQuietCheckHoldTheSameExclusiveCheckoutReservation() async throws {
        let fixture = try VerificationFixture()
        let manager = SessionManager(environment: fixture.git.environment, store: fixture.store)
        let preview = try await manager.preview(task: .investigate, at: fixture.git.repository)
        let base = try #require(preview.bases.first { $0.name == "main" })
        let catalog = try await manager.create(preview, from: base)
        let tree = try #require(catalog.workspace(for: preview.task))
        let context = ReviewContext(task: preview.task, repository: tree.repository, managed: tree)
        let ready = fixture.git.root.appendingPathComponent("quiet-ready")
        let plan = try fixture.plan(
            ["/bin/sh", "-c", #"touch "$1"; sleep 20"#, "verification", ready.path],
            context: context)
        let cancellation = VerificationCancellation()
        let running = Task { try await fixture.runner.run(plan, cancellation: cancellation) }
        defer { cancellation.cancel() }
        try #require(await fixture.awaitFile(ready))
        let status = try await manager.inspect(tree)
        #expect(status.removalBlock == nil)
        let occupied = WorkspaceError(
            "An agent run, verification, a branch change, or worktree removal is already using this checkout.")
        await #expect(throws: occupied) {
            try await manager.remove(status)
        }
        #expect(FileManager.default.fileExists(atPath: tree.path))
        cancellation.cancel()
        #expect(try await running.value.cancelled)

        // Hold the reservation removal acquires before revalidation and mutation.
        let removalReady = fixture.git.root.appendingPathComponent("removal-reserved")
        let release = DispatchSemaphore(value: 0)
        let removal = Task.detached {
            try CheckoutReservation.withExclusiveAccess(tree.path, identity: tree.directory) {
                try Data().write(to: removalReady)
                _ = release.wait(timeout: .now() + 10)
            }
        }
        defer { release.signal() }
        try #require(await fixture.awaitFile(removalReady))
        let fresh = try fixture.plan(["/bin/true"], context: context)
        await #expect(throws: occupied) {
            try await fixture.runner.run(fresh, cancellation: VerificationCancellation())
        }
        release.signal()
        try await removal.value
        #expect(try await manager.remove(status).worktrees.isEmpty)
        await #expect(throws: WorkspaceError.self) {
            try await fixture.runner.run(plan, cancellation: VerificationCancellation())
        }
    }

    @Test func partialRunReportsAttemptCountAndReasonEvenAfterNonzeroExit() async throws {
        let fixture = try VerificationFixture()
        let directory = fixture.git.repository.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let plan = try fixture.runner.prepare(
            context: fixture.context, catalog: nil, source: nil,
            checks: [
                ("first", .init(argv: ["/bin/sh", "-c", "rmdir second; exit 7"], cwd: ".")),
                ("second", .init(argv: ["/bin/pwd"], cwd: "second")),
            ], journeys: [])
        let run = try await fixture.runner.run(plan, cancellation: VerificationCancellation())
        #expect(run.invocations.first?.exitCode == 7)
        #expect(run.summary == "Incomplete run")
        #expect(run.attempts == "1 of 2 commands attempted")
        #expect(run.stopReason?.contains("second could not start") == true)
        #expect(run.gaps.contains("Unattempted checks: second"))
    }

    @Test func legacyManagedWorktreeUsesItsOwnCheckoutAndBoundedLogs() async throws {
        let fixture = try VerificationFixture()
        let original = try #require(fixture.context.checkout)
        let task = WorkspaceTask.change
        let path = try fixture.store.root + "/Worktrees/" + task.workspaceName
        let worktree = URL(fileURLWithPath: path)
        let branch = "aw/" + task.workspaceName
        try FileManager.default.createDirectory(
            at: worktree.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fixture.git.git("worktree", "add", "--quiet", "-b", branch, path, "main")
        let git = ReviewGit(store: fixture.store)
        let (identity, _) = try git.linkedIdentity(at: path, repository: original.repository)
        let head = try fixture.git.git("rev-parse", "HEAD")
        let managed = ManagedWorktree(
            id: UUID(), task: task, repository: original.repository,
            base: LocalBranch(name: "main", tip: head), branch: branch, path: path,
            directory: identity.directory, admin: identity.admin)
        _ = try fixture.store.update { $0.worktrees.append(managed) }
        let context = ReviewContext(task: task, repository: original.repository, managed: managed)
        let checkout = try #require(context.checkout)

        let text = String(decoding: try VerificationFixture.featureMap(), as: UTF8.self)
        let argv = #"["/bin/sh", "-c", "pwd; yes fixture | head -c 300000"]"#
        let recipe = Data(
            text.replacingOccurrences(
                of: #"["python3", "notes.py", "add", "Pack lunch"]"#,
                with: argv
            ).utf8)
        _ = try fixture.install(recipe, at: worktree)
        _ = try fixture.runner.profiles.update(LibraryCheckout(checkout)) { $0.client = .codex }
        let catalog = try fixture.runner.catalog(checkout)
        let source = try #require(catalog.sources.first)
        let check = try #require(source.recipe.checks["add-note"])
        let plan = try fixture.runner.prepare(
            context: context, catalog: catalog, source: source,
            checks: [("add-note", check)], journeys: Array(source.recipe.journeys.prefix(1)))
        let run = try await fixture.runner.run(plan, cancellation: VerificationCancellation())
        let invocation = try #require(run.invocations.first)
        #expect(run.plan.checkout.managed == managed)
        #expect(run.start.revision == head)
        #expect(run.start == run.end)
        #expect(invocation.log.hasPrefix(path + "\n"))
        #expect(invocation.exitCode == 0)
        #expect(!run.failed)
        #expect(run.gaps.contains { $0.contains("truncated") })
        #expect(run.gaps.contains { $0.contains("Journey outcomes are unverified") })
        let logPath = try #require(invocation.logPath)
        let logInfo = try #require(try fileInfo(logPath))
        #expect(logInfo.st_size == 256 * 1024)
    }

    @Test func expectedNonzeroExitRemainsACommandStatusAndJourneyOutcomeIsUnknown() async throws {
        let fixture = try VerificationFixture()
        let text = String(decoding: try VerificationFixture.featureMap(), as: UTF8.self)
        let argv = #"["/bin/sh", "-c", "echo note not found >&2; exit 1"]"#
        let data = Data(text.replacingOccurrences(of: #"["python3", "notes.py", "show", "999"]"#, with: argv).utf8)
        _ = try fixture.install(data)
        let catalog = try fixture.runner.catalog(try #require(fixture.context.checkout))
        let source = try #require(catalog.sources.first)
        let journey = try #require(source.recipe.journeys.first { $0.failurePath })
        let check = try #require(source.recipe.checks["read-missing-note"])
        let plan = try fixture.runner.prepare(
            context: fixture.context, catalog: catalog, source: source,
            checks: [("read-missing-note", check)], journeys: [journey])
        let run = try await fixture.runner.run(plan, cancellation: VerificationCancellation())
        #expect(journey.expectedOutcome.contains("exits 1"))
        #expect(run.invocations.first?.exitCode == 1)
        #expect(run.invocations.first?.log == "note not found\n")
        #expect(run.summary == "Commands returned nonzero exit codes")
        #expect(run.gaps.contains { $0.contains("Journey outcomes are unverified") })
        let link = ReviewRequirementEvidence.Link(plan: plan, target: .journey(journey))
        #expect(
            ReviewRequirementEvidence.resolve(
                link, run: run, checkout: plan.checkout, current: run.end,
                revision: run.end.revision, headOnly: false
            ).status == .unknown)
    }

    @Test func cancellationTerminatesInheritedGroupMembers() async throws {
        let fixture = try VerificationFixture()
        let ignored = fixture.git.repository.appendingPathComponent("ignored")
        try FileManager.default.createDirectory(at: ignored, withIntermediateDirectories: false)
        let marker = ignored.appendingPathComponent("escaped")
        let command =
            VerificationFixture.shellWaitForFile + """
                trap "" TERM
                (trap "" TERM; wait_for_file ignored/go; status=$?; touch ignored/escaped; exit "$status") &
                child=$!
                echo "$child" > ignored/child
                wait "$child"
                """
        let plan = try fixture.plan(["/bin/sh", "-c", command])
        let cancellation = VerificationCancellation()
        let running = Task { try await fixture.runner.run(plan, cancellation: cancellation) }
        defer { cancellation.cancel() }
        try #require(await fixture.awaitFile(ignored.appendingPathComponent("child")))
        cancellation.cancel()
        let run = try await running.value
        #expect(run.cancelled)
        #expect(run.invocations.count == 1)
        // The shell may be killed directly or exit with its wait status for the killed child.
        let exitCode = run.invocations.first?.exitCode
        #expect(exitCode == nil || exitCode == 128 + SIGKILL)
        try Data().write(to: ignored.appendingPathComponent("go"))
        try await Task.sleep(for: .seconds(1))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }
}

struct JUnitTests {
    @Test func capturesFreshMavenReportAfterFailureAndKeepsItOffline() async throws {
        let fixture = try VerificationFixture()
        let folder = fixture.git.repository.appendingPathComponent("ignored/surefire-reports")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let resource = try #require(Bundle.module.resourceURL)
        let xml = resource.appendingPathComponent("Verification/TEST-example.CalculatorTest.xml")
        let plan = try fixture.runner.prepare(
            context: fixture.context, catalog: nil, source: nil,
            checks: [
                (
                    "Maven check",
                    .init(
                        argv: [
                            "/bin/sh", "-c", #"/bin/cat "$1" > ignored/surefire-reports/TEST-example.xml; exit 1"#,
                            "fixture",
                            xml.path,
                        ], cwd: ".")
                )
            ], journeys: [], evidenceDirectory: "ignored/surefire-reports")
        let run = try await fixture.runner.run(plan, cancellation: VerificationCancellation())
        #expect(run.invocations.first?.exitCode == 1)
        let evidence = try #require(run.invocations.first?.evidence)
        #expect(!evidence.uncertain)
        try FileManager.default.removeItem(at: folder)
        let parsed = try #require(evidence.reports.first?.parsed)
        let suite = try #require(parsed.suites.first)
        #expect(suite.names == ["example.CalculatorTest"])
        #expect(suite.duration == 0.018)
        #expect(
            suite.tests.map(\.identity.name) == [
                "calculate(String)[1]", "calculate(String)[2]", "opensFile", "needsDatabase",
            ])
        #expect(suite.tests.map(\.outcome) == [.passed, .failed, .error, .skipped])
        #expect(suite.tests[1].duration == 0.004)
        #expect(suite.tests[1].detail.contains("second line"))
        #expect(suite.tests[2].detail.contains("missing file"))
        #expect(!run.evidenceSummary.contains("missing file"))
        #expect(!run.evidenceSummary.contains(fixture.git.root.path))
        #expect(!run.evidenceSummary.contains("TEST-example.xml"))

        let checkout = try #require(fixture.context.checkout)
        let git = ReviewGit(store: fixture.store)
        #expect(run.currency(.init(try git.read(checkout))) == "Current clean checkout")
        try Data("modified".utf8).write(to: fixture.git.repository.appendingPathComponent("tracked"))
        let refreshed = await VerificationRevisionCheck.read(checkout, git: git, includeInputs: true)
        #expect(run.currency(try #require(refreshed.snapshot)) == "Stale checkout inputs")
        #expect(run.currency(.init(nil)) == "Revision or checkout inputs unverified")
    }

    @Test func detectsOldTouchedPartialMissingAndDuplicateReports() async throws {
        let fixture = try VerificationFixture()
        let folder = fixture.git.repository.appendingPathComponent("ignored/reports")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let skipped =
            #"<testsuite name="example" tests="1" skipped="1"><testcase name="skip[1]" classname="C"><skipped/></testcase></testsuite>"#
        try Data(skipped.utf8).write(to: folder.appendingPathComponent("old.xml"))
        try Data(skipped.utf8).write(to: folder.appendingPathComponent("disappears.xml"))
        let runPlan = try fixture.runner.prepare(
            context: fixture.context, catalog: nil, source: nil,
            checks: [
                (
                    "mixed",
                    .init(
                        argv: [
                            "/bin/sh", "-c",
                            """
                            /usr/bin/touch ignored/reports/old.xml
                            /bin/rm ignored/reports/disappears.xml
                            /usr/bin/printf '%s' '<testsuite name="broken">' > ignored/reports/truncated.xml
                            /usr/bin/printf '%s' '<testsuite name="partial" tests="2"><testcase name="only"/></testsuite>' > ignored/reports/count.xml
                            /usr/bin/printf '%s' '<testsuite name="dupe"><testcase name="duplicate"/><testcase name="duplicate"/></testsuite>' > ignored/reports/duplicates.xml
                            """,
                        ], cwd: ".")
                )
            ], journeys: [], evidenceDirectory: "ignored/reports")
        let run = try await fixture.runner.run(runPlan, cancellation: VerificationCancellation())
        let evidence = try #require(run.invocations.first?.evidence)
        #expect(evidence.uncertain)
        #expect(evidence.issues.contains("old.xml · Old or unchanged report"))
        #expect(evidence.issues.contains("disappears.xml · Report disappeared"))
        #expect(evidence.issues.contains("truncated.xml · Malformed or unsupported JUnit report"))
        #expect(evidence.issues.contains("count.xml · Empty or incomplete report"))
        #expect(evidence.ambiguous.map(\.name) == ["duplicate"])
        let parsed = try VerificationJUnit(Data(skipped.utf8))
        #expect(!parsed.incomplete)
        #expect(parsed.suites.first?.tests.first?.outcome == .skipped)
    }

    @Test func inventoryOnlyMarksLimitsWhenExceeded() throws {
        let fixture = try VerificationFixture()
        let checkout = try #require(fixture.context.checkout)
        let folder = fixture.git.repository.appendingPathComponent("ignored/reports")
        let nested = folder.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let root = try VerificationEvidenceRoot(checkout: checkout, relative: "ignored/reports")
        let xml = Data(#"<testsuite name="suite"><testcase name="case"/></testsuite>"#.utf8)
        for index in 1...32 { try xml.write(to: nested.appendingPathComponent("report-\(index).xml")) }
        #expect(!VerificationEvidence.inventory(root, capture: false).partial)
        let additionalReport = nested.appendingPathComponent("report-33.xml")
        try xml.write(to: additionalReport)
        #expect(VerificationEvidence.inventory(root, capture: true).partial)
        try FileManager.default.removeItem(at: additionalReport)
        // The nested directory counts as one of the 512 visited entries.
        for index in 1...479 { try Data().write(to: folder.appendingPathComponent("other-\(index).txt")) }
        #expect(!VerificationEvidence.inventory(root, capture: true).partial)
        try Data().write(to: folder.appendingPathComponent("other-480.txt"))
        #expect(VerificationEvidence.inventory(root, capture: true).partial)
    }

    @Test func rejectsUnsafeRootsImportsAndActiveXML() async throws {
        let fixture = try VerificationFixture()
        let checkout = try #require(fixture.context.checkout)
        let file = fixture.git.root.appendingPathComponent("outside.txt")
        try Data("outside".utf8).write(to: file)
        let link = fixture.git.repository.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.git.root)
        #expect(throws: (any Error).self) { try VerificationEvidenceRoot(checkout: checkout, relative: "../") }
        #expect(throws: (any Error).self) { try VerificationEvidenceRoot(checkout: checkout, relative: ".git") }
        #expect(throws: (any Error).self) { try VerificationEvidenceRoot(checkout: checkout, relative: "linked") }
        #expect(throws: (any Error).self) {
            try VerificationEvidenceFile(importing: link.appendingPathComponent("outside.txt"))
        }
        let external = #"< !DOCTYPE testsuite SYSTEM "https://example.invalid/never"><testsuite name="suite"/>"#
            .replacingOccurrences(of: "< !", with: "<!")
        let entity = #"< !DOCTYPE testsuite [<!ENTITY local SYSTEM "file:///etc/passwd">]><testsuite name="&local;"/>"#
            .replacingOccurrences(of: "< !", with: "<!")
        for xml in [external, entity] {
            #expect(throws: (any Error).self) { try VerificationJUnit(Data(xml.utf8)) }
        }
        #expect(throws: (any Error).self) {
            try VerificationJUnit(Data(repeating: 32, count: VerificationJUnit.byteLimit + 1))
        }
        let unsupported = try VerificationJUnit(
            Data(
                """
                <testsuite name="suite"><testcase name="not run" status="notrun"/>
                  <testcase name="unexpected"><system-out><failure/></system-out></testcase></testsuite>
                """.utf8))
        #expect(unsupported.incomplete)
        #expect(unsupported.suites.first?.tests.map(\.outcome) == [.unknown, .unknown])

        let folder = fixture.git.repository.appendingPathComponent("ignored/reports")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let plan = try fixture.runner.prepare(
            context: fixture.context, catalog: nil, source: nil,
            checks: [("missing", .init(argv: ["/usr/bin/true"], cwd: "."))], journeys: [],
            evidenceDirectory: "ignored/reports")
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: fixture.git.root)
        let run = try await fixture.runner.run(plan, cancellation: VerificationCancellation())
        #expect(run.invocations.first?.evidence?.uncertain == true)
        #expect(run.invocations.first?.evidence?.reports.isEmpty == true)
    }
}

struct VerificationVideoTests {
    @Test func videoPreviewRejectsPlaylistsAndForbidsExternalMedia() async throws {
        let playlist = Data("#EXTM3U\n#EXTINF:1,\nhttps://example.invalid/video.ts\n".utf8)
        #expect(await VerificationVideo.thumbnail(playlist) == nil)
        #expect(VerificationVideo.containerExtension(Data([0, 0, 0, 40] + Array("ftypmp42".utf8))) == nil)

        // A reference movie can contain a movie declaration and a URL without local media.
        func box(_ type: String, _ payload: Data) -> Data {
            var size = UInt32(payload.count + 8).bigEndian
            return withUnsafeBytes(of: &size) { Data($0) } + Data(type.utf8) + payload
        }
        let remote = Data("https://example.invalid/clip.mov\0".utf8)
        let reference = box(
            "rdrf",
            Data([0, 0, 0, 0]) + Data("url ".utf8)
                + Data([0, 0, 0, UInt8(remote.count)]) + remote)
        let movie =
            box("ftyp", Data("qt  ".utf8) + Data(repeating: 0, count: 4))
            + box("moov", box("rmra", box("rmda", reference)))
        #expect(VerificationVideo.containerExtension(movie) == nil)
        #expect(await VerificationVideo.thumbnail(movie) == nil)

        let local = URL(fileURLWithPath: "/private/tmp/unavailable-verification-movie.mov")
        #expect(VerificationVideo.asset(local).referenceRestrictions == .forbidAll)
    }

    @Test func producesAFrameFromASelfContainedMP4() async throws {
        let fixture = try GitFixture()
        let destination = fixture.root.appendingPathComponent("sample.mp4")
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: 32,
                AVVideoHeightKey: 32,
            ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 32,
                kCVPixelBufferHeightKey as String: 32,
            ])
        try #require(writer.canAdd(input))
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        let pool = try #require(adaptor.pixelBufferPool)
        try #require(CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess)
        let frame = try #require(buffer)
        try #require(CVPixelBufferLockBaseAddress(frame, []) == kCVReturnSuccess)
        if let base = CVPixelBufferGetBaseAddress(frame) { memset(base, 0, CVPixelBufferGetDataSize(frame)) }
        CVPixelBufferUnlockBaseAddress(frame, [])
        try #require(adaptor.append(frame, withPresentationTime: .zero))
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 30))
        input.markAsFinished()
        await writer.finishWriting()
        try #require(writer.status == .completed)
        let bytes = try Data(contentsOf: destination)
        #expect(VerificationVideo.containerExtension(bytes) == "mp4")
        let thumbnail = try #require(await VerificationVideo.thumbnail(bytes))
        #expect(thumbnail.width == 32 && thumbnail.height == 32)
    }
}

@MainActor
struct ReviewRequirementExecutionTests {
    @Test func resolvesExactParameterizedResultsAndChecksLocalSnapshotAndCheckout() async throws {
        let fixture = try VerificationFixture()
        let checkout = try #require(fixture.context.checkout)
        let git = ReviewGit(store: fixture.store)
        try fixture.git.git("switch", "--detach")
        let root = fixture.git.repository
        let reports = root.appendingPathComponent("ignored/reports")
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        let resource = try #require(Bundle.module.resourceURL)
        let xml = resource.appendingPathComponent("Verification/TEST-example.CalculatorTest.xml")
        let plan = try fixture.runner.prepare(
            context: fixture.context, catalog: nil, source: nil,
            checks: [
                (
                    "Maven",
                    .init(
                        argv: [
                            "/bin/sh", "-c", #"/bin/cat "$1" > ignored/reports/results.xml; exit 1"#,
                            "fixture", xml.path,
                        ], cwd: ".")
                ),
                (
                    "Additional check",
                    .init(
                        argv: [
                            "/bin/sh", "-c",
                            #"/usr/bin/printf '%s' '<testsuite name="Other"><testcase name="ok"/></testsuite>' > ignored/reports/other.xml"#,
                        ],
                        cwd: ".")
                ),
            ], journeys: [], evidenceDirectory: "ignored/reports")
        try Data("uncommitted implementation\n".utf8).write(to: root.appendingPathComponent("tracked"))
        let run = try await fixture.runner.run(plan, cancellation: VerificationCancellation())
        let current = VerificationRun.Snapshot(try git.read(checkout))
        let cases = ReviewRequirementEvidence.cases(in: run)
        #expect(cases.count == 5)
        #expect(run.invocations.last?.evidence?.issues.contains("results.xml · Old or unchanged report") == true)
        #expect(cases[0].test.identity != cases[1].test.identity)
        for (test, status) in zip(
            cases, [ReviewRequirementEvidence.Status.passed, .failed, .failed, .skipped, .passed])
        {
            let link = try #require(ReviewRequirementEvidence.link(test, in: run))
            let result = ReviewRequirementEvidence.resolve(
                link, run: run, checkout: checkout, current: current,
                revision: current.revision, headOnly: false)
            #expect(result.status == status)
            #expect(result.test?.id == test.id)
        }
        let failure = try #require(cases.first { $0.test.identity.name == "calculate(String)[2]" })
        #expect(failure.test.detail.contains("second line"))
        #expect(failure.report.id == "results.xml")
        let passed = try #require(ReviewRequirementEvidence.link(cases[0], in: run))
        try FileManager.default.removeItem(at: reports.appendingPathComponent("results.xml"))
        let rerun = try fixture.runner.prepareRerun(run.plan, commands: [failure.command], journeys: [])
        let controller = VerificationController(runner: fixture.runner)
        await controller.execute(rerun)
        let completed = try #require(controller.completed[fixture.context])
        #expect(completed.id == rerun.id && completed.id != run.id)
        #expect(
            ReviewRequirementEvidence.resolve(
                passed, run: completed, checkout: checkout, current: current,
                revision: current.revision, headOnly: false
            ).status == .passed)
        #expect(
            ReviewRequirementEvidence.resolve(
                passed, run: run, checkout: checkout, current: current,
                revision: current.revision, headOnly: true
            ).status == .stale)
        let sibling = fixture.git.root.appendingPathComponent("other-worktree")
        let revision = try #require(current.revision)
        try fixture.git.git("worktree", "add", "--detach", sibling.path, revision)
        let (identity, _) = try git.linkedIdentity(at: sibling.path, repository: checkout.repository)
        let other = ReviewCheckout(task: checkout.task, repository: checkout.repository, managed: nil, linked: identity)
        try Data(contentsOf: root.appendingPathComponent("tracked")).write(
            to: sibling.appendingPathComponent("tracked"))
        let otherInputs = VerificationRun.Snapshot(try git.read(other))
        #expect(checkout.path != other.path)
        #expect(current == otherInputs)
        // Both physical worktrees qualify by revision and digest. Checkout identity distinguishes them.
        #expect(
            ReviewRequirementEvidence.resolve(
                passed, run: run, checkout: checkout, current: current,
                revision: revision, headOnly: false
            ).status == .passed)
        #expect(
            ReviewRequirementEvidence.resolve(
                passed, run: run, checkout: other, current: otherInputs,
                revision: revision, headOnly: false
            ).status == .stale)
        try Data("edited after run\n".utf8).write(to: root.appendingPathComponent("tracked"))
        let edited = VerificationRun.Snapshot(try git.read(checkout))
        #expect(
            ReviewRequirementEvidence.resolve(
                passed, run: run, checkout: checkout, current: edited,
                revision: edited.revision, headOnly: false
            ).status == .stale)

        let manual = ReviewRequirementEvidence.Manual(
            checkout: checkout, snapshot: edited, name: "Keyboard playtest",
            notes: "Opened the exact failed case", blocked: false, artifact: nil)
        #expect(
            ReviewRequirementEvidence.resolve(manual, current: edited, revision: edited.revision, headOnly: false)
                .status == .manual)
        let blocked = ReviewRequirementEvidence.Manual(
            checkout: checkout, snapshot: edited, name: "Camera playtest",
            notes: "Camera unavailable", blocked: true, artifact: nil)
        #expect(
            ReviewRequirementEvidence.resolve(blocked, current: edited, revision: edited.revision, headOnly: false)
                .status == .blocked)
    }

    @Test func blocksInvestigationWhenLocalInputsChangeUnderAnUnchangedHEADComparison() async throws {
        let fixture = try VerificationFixture()
        let checkout = try #require(fixture.context.checkout)
        let root = fixture.git.repository
        let tracked = root.appendingPathComponent("tracked")
        try fixture.git.git("switch", "-qc", "topic")
        try Data("topic implementation\n".utf8).write(to: tracked)
        try fixture.git.git("commit", "-qam", "Commit topic implementation")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("ignored/reports"),
            withIntermediateDirectories: true)
        let plan = try fixture.runner.prepare(
            context: fixture.context, catalog: nil, source: nil,
            checks: [
                (
                    "check",
                    .init(
                        argv: [
                            "/bin/sh", "-c",
                            #"/usr/bin/printf '%s' '<testsuite name="Suite"><testcase name="ok"/></testsuite>' > ignored/reports/results.xml"#,
                        ],
                        cwd: ".")
                )
            ], journeys: [], evidenceDirectory: "ignored/reports")
        let run = try await fixture.runner.run(plan, cancellation: VerificationCancellation())
        let test = try #require(ReviewRequirementEvidence.cases(in: run).first)
        let link = try #require(ReviewRequirementEvidence.link(test, in: run))

        let review = ReviewController(git: ReviewGit(store: fixture.store))
        await review.open(fixture.context)
        await review.chooseComparison(
            ReviewBranchRequest(ref: Data("refs/heads/main".utf8)),
            at: checkout, visit: review.visit)
        let draft = try #require(review.prepareGuide(requirements: ReviewRequirements.manual("Check topic behavior")))
        #expect(review.activateGuide(draft))
        let request = draft.request.id
        try await review.importGuide(
            """
            {"version":1,"request":"\(request)","requirements":[{"criterion":"R1"}]}
            """)
        #expect(review.setRequirementRecord(.observed(link), criterion: "R1", request: request))
        let originalScope = review.guideScope
        let inputs = try #require(await review.readRequirementInputs(request: request))
        let selected = review.resolveRequirement(link, run: run, inputs: inputs)
        #expect(selected.status == .passed)
        #expect(await review.revalidateRequirementInvestigation(link, expected: selected, request: request))
        let prompt = link.investigation(criterion: "Check topic behavior", result: selected)
        var pasted: [String] = []
        let chat = ReviewChat(sessionID: UUID(), isAvailable: { true }) { text, current in
            guard current() else { return false }
            pasted.append(text)
            return true
        }
        var insertion = VerificationInvestigationInsertion()
        insertion.queue(
            prompt,
            handoff: GuardedPromptHandoff(
                chat: chat,
                isCurrent: { review.requirementEvidenceKey(criterion: "R1", request: request) != nil }),
            revalidate: { await review.revalidateRequirementInvestigation(link, expected: selected, request: request) })

        try Data("local edit while prompt open\n".utf8).write(to: tracked)
        await review.checkForChanges(visit: review.visit)
        #expect(review.guideScope == originalScope)
        let refreshed = try #require(await review.readRequirementInputs(request: request))
        let stale = review.resolveRequirement(link, run: run, inputs: refreshed)
        #expect(stale.status == .stale)
        #expect(!(await review.revalidateRequirementInvestigation(link, expected: selected, request: request)))
        let queued = insertion.take()
        let insert = try #require(queued)
        #expect(!(await insert()))
        #expect(pasted.isEmpty)
        #expect(await review.revalidateRequirementInvestigation(link, expected: stale, request: request))
    }

    @Test func uniquelyLinkedCasesRematchButAnExplicitDuplicateExpiresWithItsRun() async throws {
        let fixture = try VerificationFixture()
        let checkout = try #require(fixture.context.checkout)
        let reports = fixture.git.repository.appendingPathComponent("ignored/reports")
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        let one = #"<testsuite name="Suite"><testcase classname="C" name="test[1]"/></testsuite>"#
        let two =
            #"<testsuite name="Suite"><testcase classname="C" name="test[1]"/><testcase classname="C" name="test[1]"><skipped/></testcase></testsuite>"#
        _ = try fixture.install(VerificationFixture.featureMap())
        try fixture.git.git("add", ".agents")
        try fixture.git.git("commit", "-qm", "Install fixture recipe")
        let catalog = try fixture.runner.catalog(checkout)
        let source = try #require(catalog.sources.first)
        let input = reports.deletingLastPathComponent().appendingPathComponent("input.xml")
        let output = reports.appendingPathComponent("results.xml")
        func capture(
            _ xml: String, name: String = "JUnit", cwd: String = ".", extra: [String] = [],
            source: VerificationSource? = nil, catalog: VerificationCatalog? = nil
        ) async throws -> VerificationRun {
            try Data(xml.utf8).write(to: input)
            if FileManager.default.fileExists(atPath: output.path) { try FileManager.default.removeItem(at: output) }
            let command = ["/bin/sh", "-c", #"/bin/cat "$1" > "$2""#, "fixture", input.path, output.path] + extra
            let plan = try fixture.runner.prepare(
                context: fixture.context, catalog: catalog, source: source,
                checks: [(name, .init(argv: command, cwd: cwd))], journeys: [], evidenceDirectory: "ignored/reports")
            return try await fixture.runner.run(plan, cancellation: VerificationCancellation())
        }
        let run = try await capture(one)
        let current = run.end
        let candidate = try #require(ReviewRequirementEvidence.cases(in: run).first)
        let link = try #require(ReviewRequirementEvidence.link(candidate, in: run))
        func resolve(_ link: ReviewRequirementEvidence.Link, in run: VerificationRun?)
            -> ReviewRequirementEvidence.Status
        {
            ReviewRequirementEvidence.resolve(
                link, run: run, checkout: checkout, current: current,
                revision: current.revision, headOnly: true
            ).status
        }
        #expect(resolve(link, in: run) == .passed)
        let duplicates = try await capture(two)
        #expect(resolve(link, in: duplicates) == .unknown)
        let second = try #require(ReviewRequirementEvidence.cases(in: duplicates).last)
        let explicit = try #require(ReviewRequirementEvidence.link(second, in: duplicates))
        #expect(resolve(explicit, in: duplicates) == .skipped)
        let first = try #require(ReviewRequirementEvidence.cases(in: duplicates).first)
        let firstLink = try #require(ReviewRequirementEvidence.link(first, in: duplicates))
        let firstPrompt = firstLink.investigation(
            criterion: "Exact duplicate",
            result: .init(
                status: .passed, detail: first.label, test: first, run: duplicates))
        let secondPrompt = explicit.investigation(
            criterion: "Exact duplicate",
            result: .init(
                status: .skipped, detail: second.label, test: second, run: duplicates))
        #expect(firstPrompt != secondPrompt)
        #expect(firstPrompt.contains(#"case "1""#) && firstPrompt.contains(#"outcome "Passed""#))
        #expect(secondPrompt.contains(#"case "2""#) && secondPrompt.contains(#"outcome "Skipped""#))
        #expect(secondPrompt.contains(second.id.invocation.uuidString))
        #expect(secondPrompt.contains("results.xml"))
        #expect(ReviewPrompt.accepts(secondPrompt))
        let uniqueAgain = try await capture(one)
        #expect(resolve(link, in: uniqueAgain) == .passed)
        #expect(resolve(explicit, in: uniqueAgain) == .stale)
        #expect(resolve(explicit, in: nil) == .stale)
        let expiredPrompt = explicit.investigation(
            criterion: "Exact duplicate",
            result: .init(
                status: .stale, detail: "Retained run expired."))
        #expect(expiredPrompt.contains("selected occurrence is unavailable"))
        #expect(expiredPrompt.contains(second.id.invocation.uuidString))

        let unrelatedRuns = [
            try await capture(one, name: "Module B"),
            try await capture(one, extra: ["module-b"]),
            try await capture(one, cwd: "ignored"),
            try await capture(one, source: source, catalog: catalog),
        ]
        for unrelated in unrelatedRuns {
            let sameIdentifier = try #require(ReviewRequirementEvidence.cases(in: unrelated).first)
            #expect(sameIdentifier.test.identity == candidate.test.identity)
            #expect(sameIdentifier.verified && unrelated.start == current && unrelated.end == current)
            #expect(resolve(link, in: unrelated) == .unknown)
        }

        let missing = try fixture.runner.prepare(
            context: fixture.context, catalog: nil, source: nil,
            checks: [("JUnit", .init(argv: ["/usr/bin/true"], cwd: "."))],
            journeys: [], evidenceDirectory: "ignored/reports")
        let noReport = try await fixture.runner.run(missing, cancellation: VerificationCancellation())
        #expect(resolve(link, in: noReport) == .unknown)
    }

    @Test func rerunsEachLinkedCheckAndTheOriginalOrderedJourneyAfterReplacingTheFullRun() async throws {
        let fixture = try VerificationFixture()
        let checkout = try #require(fixture.context.checkout)
        let reports = fixture.git.repository.appendingPathComponent("ignored/reports")
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        _ = try fixture.install(VerificationFixture.featureMap())
        let catalog = try fixture.runner.catalog(checkout)
        let source = try #require(catalog.sources.first)
        let journey = try #require(source.recipe.journeys.first)
        let names = source.recipe.relevant(to: [journey.id])
        #expect(names == ["add-note", "read-note"])
        let plan = try fixture.runner.prepare(
            context: fixture.context, catalog: catalog, source: source,
            checks: names.reversed().map { name in
                (
                    name,
                    .init(
                        argv: [
                            "/bin/sh", "-c", #"/usr/bin/printf '%s' "$1" > "$2""#, "fixture",
                            "<testsuite name=\"notes\"><testcase name=\"\(name)\"/></testsuite>",
                            reports.appendingPathComponent(name + ".xml").path,
                        ], cwd: ".")
                )
            }, journeys: [journey], evidenceDirectory: "ignored/reports")
        let controller = VerificationController(runner: fixture.runner)
        await controller.execute(plan)
        let full = try #require(controller.completed[fixture.context])
        let cases = ReviewRequirementEvidence.cases(in: full)
        let add = try #require(cases.first { $0.command.name == "add-note" })
        let read = try #require(cases.first { $0.command.name == "read-note" })
        let addLink = try #require(ReviewRequirementEvidence.link(add, in: full))
        let readLink = try #require(ReviewRequirementEvidence.link(read, in: full))
        let journeyLink = ReviewRequirementEvidence.Link(plan: full.plan, target: .journey(journey))

        func replay(_ link: ReviewRequirementEvidence.Link) async throws -> VerificationRun {
            for command in link.rerunCommands {
                try FileManager.default.removeItem(at: reports.appendingPathComponent(command.name + ".xml"))
            }
            let preview = try fixture.runner.prepareRerun(
                link.plan, commands: link.rerunCommands,
                journeys: link.rerunJourneys)
            await controller.execute(preview)
            let latest = try #require(controller.completed[link.context])
            #expect(latest.id == preview.id)
            return latest
        }
        let addOnly = try await replay(addLink)
        #expect(addOnly.invocations.map(\.command.name) == ["add-note"])
        let unknown = ReviewRequirementEvidence.resolve(
            readLink, run: addOnly, checkout: checkout,
            current: full.end, revision: full.end.revision, headOnly: false)
        #expect(unknown.status == .unknown)
        let readOnly = try await replay(readLink)
        #expect(readOnly.invocations.map(\.command.name) == ["read-note"])
        let journeyRun = try await replay(journeyLink)
        #expect(journeyRun.invocations.map(\.command.name) == names)
        #expect(journeyRun.plan.source == source)
        let journeyResult = ReviewRequirementEvidence.resolve(
            journeyLink, run: journeyRun, checkout: checkout,
            current: full.end, revision: full.end.revision, headOnly: false)
        let prompt = journeyLink.investigation(criterion: "Read a note", result: journeyResult)
        #expect(prompt.contains(journey.id) && prompt.contains("No independently observed journey outcome"))
        #expect(prompt.contains(source.path))

        _ = try fixture.runner.profiles.update(LibraryCheckout(checkout)) { $0.client = .codex }
        #expect(throws: WorkflowError.self) {
            try fixture.runner.prepareRerun(
                journeyLink.plan, commands: journeyLink.rerunCommands,
                journeys: journeyLink.rerunJourneys)
        }
    }
}

struct ProjectHealthVerificationTests {
    @Test @MainActor func linksExactRepairedJourneyCheckWithoutClaimingJourneySuccess() async throws {
        let fixture = try VerificationFixture()
        let checkout = try #require(fixture.context.checkout)
        let directory = fixture.git.repository.appendingPathComponent("ignored/health")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let command = """
            cd "$1" || exit 2
            if /usr/bin/grep -q repaired tracked; then
                /usr/bin/printf '%s' '<testsuite name="Journey"><testcase name="receipt[1]"/></testsuite>' > ignored/health/report.xml
            else
                /usr/bin/printf '%s' '<testsuite name="Journey"><testcase name="receipt[1]"><failure>private fixture diagnostic</failure></testcase></testsuite>' > ignored/health/report.xml
                exit 1
            fi
            """
        let arguments = ["/bin/sh", "-c", command, "fixture", fixture.git.repository.path]
        let argv = String(decoding: try JSONEncoder().encode(arguments), as: UTF8.self)
        let original = String(decoding: try VerificationFixture.featureMap(), as: UTF8.self)
        let data = Data(original.replacingOccurrences(of: #"["python3", "notes.py", "show", "999"]"#, with: argv).utf8)
        _ = try fixture.install(data)
        let catalog = try fixture.runner.catalog(checkout)
        let source = try #require(catalog.sources.first)
        let journey = try #require(source.recipe.journeys.first { $0.failurePath })
        let target = ProjectHealthJourney(source: source, journey: journey)
        let check = try #require(source.recipe.checks["read-missing-note"])
        let git = ReviewGit(store: fixture.store)
        let health = ProjectHealthController(git: git)
        health.select(checkout)
        let request = try #require(await health.prepare(".") { true })
        let findingID = "feature-coverage.reject-missing-note"
        let citation = ProjectAudit.Evidence(path: "tracked", line: 1)
        let finding = ProjectAudit.Finding(
            id: findingID, area: .featureCoverage, priority: .high, evidence: [citation],
            impact: "The failure path needs a guard.", remedy: "Observe the expected error.", effort: .small,
            acceptanceCheck: "The missing note produces the expected result.")
        let report = ProjectAudit(
            version: 1, requestId: request.id, revision: request.checkout.revision, scope: ".",
            areas: ProjectAudit.Area.allCases.map {
                .init(area: $0, status: .partial, summary: "Fixture", evidence: [])
            },
            findings: [finding], gaps: [], truncated: false)
        #expect(health.activate(request))
        #expect(await health.importReport(try JSONEncoder().encode(report)) { true })
        let historyFinding = try #require(health.previousScope?.findings.first)
        let otherScope = try #require(await health.prepare("ignored/health") { true })
        let otherReport = ProjectAudit(
            version: 1, requestId: otherScope.id, revision: otherScope.checkout.revision,
            scope: otherScope.scope, areas: report.areas, findings: [finding], gaps: [], truncated: false)
        #expect(health.activate(otherScope))
        #expect(await health.importReport(try JSONEncoder().encode(otherReport)) { true })
        #expect(health.comparison?.scope.name == otherScope.scope)
        let before = try fixture.runner.prepare(
            context: fixture.context, catalog: catalog, source: source,
            checks: [("read-missing-note", check)], journeys: [journey], evidenceDirectory: "ignored/health")
        let failed = try await fixture.runner.run(before, cancellation: VerificationCancellation())
        let test = try #require(ReviewRequirementEvidence.cases(in: failed).first)
        let initial = VerificationRun.Snapshot(try git.read(checkout))
        let failure = try #require(
            ProjectHealthCheckEvidence.reference(
                journey: target, candidate: test, run: failed,
                checkout: checkout, snapshot: initial))
        #expect(failure.outcome == .failed)
        await health.linkCheck(
            test, journey: target, run: failed, finding: historyFinding, request: request, current: { true })
        #expect(health.history.scopes.first { $0.name == "." }?.findings.first?.checks == [failure])
        #expect(health.comparison?.findings.first?.checks.isEmpty == true)

        try Data("repaired".utf8).write(to: fixture.git.repository.appendingPathComponent("tracked"))
        let after = try fixture.runner.prepareRerun(before, commands: before.commands, journeys: [journey])
        let passed = try await fixture.runner.run(after, cancellation: VerificationCancellation())
        let repaired = VerificationRun.Snapshot(try git.read(checkout))
        let passingCase = try #require(ReviewRequirementEvidence.cases(in: passed).first)
        let repair = try #require(
            ProjectHealthCheckEvidence.reference(
                journey: target, candidate: passingCase, run: passed,
                checkout: checkout, snapshot: repaired))
        #expect(repair.outcome == .passed)
        #expect(repair.follows(failure))
        let updated = try #require(await health.prepare(".") { true })
        await health.linkCheck(
            passingCase, journey: target, run: passed, finding: historyFinding, request: updated, current: { false })
        #expect(health.history.scopes.first { $0.name == "." }?.findings.first?.checks == [failure])
        await health.linkCheck(
            passingCase, journey: target, run: passed, finding: historyFinding, request: updated, current: { true })
        let restarted = ProjectHealthController(git: git)
        restarted.select(checkout)
        let saved = try #require(restarted.history.scopes.first { $0.name == "." }?.findings.first)
        #expect(restarted.history.scopes.first { $0.name == otherScope.scope }?.findings.first?.checks.isEmpty == true)
        #expect(saved.checks == [failure, repair])
        #expect(saved.status == .new)
        let handoff = ProjectHealthHandoff(skill: .maintainVerification, finding: saved)
        #expect(handoff.instruction.contains("read-only analysis"))
        #expect(handoff.instruction.contains(repair.run.uuidString))
        #expect(!handoff.instruction.contains("private fixture diagnostic"))
        #expect(
            ProjectHealthCheckEvidence.reference(
                journey: target, candidate: test, run: failed,
                checkout: checkout, snapshot: repaired) == nil)
        #expect(
            ProjectHealthCheckEvidence.reference(
                journey: target, candidate: passingCase, run: failed,
                checkout: checkout, snapshot: repaired) == nil)
        let journeyLink = ReviewRequirementEvidence.Link(plan: after, target: .journey(journey))
        #expect(
            ReviewRequirementEvidence.resolve(
                journeyLink, run: passed, checkout: checkout, current: repaired,
                revision: repaired.revision, headOnly: false
            ).status == .unknown)
        for alternate in [
            VerificationRecipe.Check(argv: arguments, cwd: "ignored"),
            VerificationRecipe.Check(argv: arguments + ["different argument"], cwd: "."),
        ] {
            try FileManager.default.removeItem(at: directory.appendingPathComponent("report.xml"))
            let alternatePlan = try fixture.runner.prepare(
                context: fixture.context, catalog: catalog, source: source,
                checks: [("read-missing-note", alternate)], journeys: [journey], evidenceDirectory: "ignored/health")
            let alternateRun = try await fixture.runner.run(alternatePlan, cancellation: VerificationCancellation())
            let alternateCase = try #require(ReviewRequirementEvidence.cases(in: alternateRun).first)
            let alternateReference = try #require(
                ProjectHealthCheckEvidence.reference(
                    journey: target,
                    candidate: alternateCase, run: alternateRun, checkout: checkout, snapshot: repaired))
            #expect(alternateReference.outcome == .passed)
            #expect(alternateReference.test == failure.test)
            #expect(alternateReference.check == failure.check)
            #expect(alternateReference.commandFingerprint != failure.commandFingerprint)
            #expect(!alternateReference.follows(failure))
        }
        let metadata = String(decoding: try JSONEncoder().encode([failure, repair]), as: UTF8.self)
        #expect(!metadata.contains("receipt[1]"))
        #expect(!metadata.contains("private fixture diagnostic"))
        #expect(!metadata.contains(fixture.git.repository.path))
    }
}
