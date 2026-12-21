import Darwin
import Foundation
import Testing

@testable import AgentWorkspace

struct SessionActivityTests {
    @Test func legacyManagedSessionCanReviewASiblingOnlyInItsRepository() async throws {
        let fixture = try GitFixture()
        let other = try GitFixture()
        let issue = WorkspaceTask(cloudID: UUID(), issueID: 555)
        let tree = try await fixture.create(issue)
        let sibling = fixture.root.appendingPathComponent("legacy sibling")
        try fixture.git("worktree", "add", "--detach", sibling.path)
        try Data("sibling edit\n".utf8).write(to: sibling.appendingPathComponent("tracked"))
        let manager = fixture.manager()
        let catalog = try await manager.catalog()
        let session = WorkspaceSession(
            id: UUID(), task: issue, program: .shell, directory: tree.url, worktreeID: tree.id)
        let otherRepository = try LocalRepository(path: other.repository.path)
        let foreignTask = issue.scoped(to: WorkspaceTask(repository: otherRepository))
        let foreign = WorkspaceSession(
            id: UUID(), task: foreignTask, program: .shell, directory: tree.url, worktreeID: tree.id)
        let result = await manager.sessionBranches([session, foreign], in: catalog)
        let inventory = try #require(result.locations[session.id])
        let legacy = ReviewContext(task: issue, repository: tree.repository, managed: tree, session: session)
        let choices = SessionReviewChoices(context: legacy, inventory: inventory)
        let choice = try #require(choices.alternatives.first { $0.id == sibling.path })
        #expect(choice.location.checkout.task == tree.task)
        let reader = ReviewGit(store: WorkspaceStore(location: fixture.support))
        #expect(try reader.read(choice.location.checkout).files.map(\.name) == ["tracked"])
        #expect(result.locations[foreign.id] == nil)
    }

    @Test func reviewChoicesUseCurrentEvidenceAndIncludeUnobservedDetachedCheckouts() async throws {
        let fixture = try GitFixture()
        let primary = fixture.root.appendingPathComponent("working")
        let recent = fixture.root.appendingPathComponent("recent")
        let detached = try ["one", "two"].map { folder in
            let parent = fixture.root.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
            return parent.appendingPathComponent("same-name")
        }
        try fixture.git("worktree", "add", "-b", "feature/live", primary.path)
        try fixture.git("worktree", "add", "-b", "feature/recent", recent.path)
        for path in detached { try fixture.git("worktree", "add", "--detach", path.path) }
        let manager = fixture.manager()
        let catalog = try await manager.selectRepository(at: fixture.repository)
        let repository = try #require(catalog.activeRepository)
        let task = WorkspaceTask(repository: repository)
        let session = WorkspaceSession(
            id: UUID(), task: task, program: .shell, directory: repository.url, worktreeID: nil)
        let context = ReviewContext(task: task, repository: repository, session: session)
        let result = await manager.sessionBranches([session], in: catalog)
        let inventory = try #require(result.locations[session.id])
        let live = try #require(inventory.checkouts.first { $0.id == primary.path })
        let last = try #require(inventory.checkouts.first { $0.id == recent.path })

        let one = SessionReviewChoices(
            context: context, inventory: inventory, live: [inventory.launch, live, live], last: last)
        #expect(one.suggestion == live)
        #expect(one.alternatives.prefix(2).map(\.evidence) == [.live, .last])
        #expect(one.alternatives.dropFirst(2).allSatisfy { $0.evidence == nil })
        let detachedChoices = one.alternatives.filter { $0.location.branch == "Detached HEAD" }
        #expect(detachedChoices.count == 2)
        #expect(Set(detachedChoices.map(\.label)).count == 2)
        for path in detached {
            #expect(detachedChoices.contains { $0.label == "Detached HEAD · \(path.path)" })
        }
        #expect(detached.map { one.compactLabel(for: $0.path) } == ["one/same-name", "two/same-name"])
        #expect(one.compactLabel(for: repository.path) == "Launched checkout")
        // A removed selection can still be identified alongside the available checkouts.
        #expect(one.compactLabel(for: fixture.root.path + "/removed/same-name") == "removed/same-name")

        let multi = SessionReviewChoices(context: context, inventory: inventory, live: [live, last], last: last)
        #expect(multi.suggestion == nil)
        #expect(multi.alternatives.prefix(2).map(\.evidence) == [.live, .live])
        #expect(
            SessionReviewChoices(context: context, inventory: inventory, live: [inventory.launch], last: last)
                .suggestion == last)
        #expect(SessionReviewChoices(context: context, inventory: inventory).suggestion == nil)
        #expect(
            SessionReviewChoices(context: ReviewContext(task: task, repository: repository), inventory: inventory)
                .alternatives.isEmpty)
        let wrongLaunch = SessionCheckoutInventory(launch: live, checkouts: inventory.checkouts)
        #expect(SessionReviewChoices(context: context, inventory: wrongLaunch, live: [last]).alternatives.isEmpty)

        let older = try #require(detachedChoices.first?.location)
        let earlier = Date()
        let newer = earlier.addingTimeInterval(1)
        let reversed = SessionCheckoutInventory(launch: inventory.launch, checkouts: inventory.checkouts.reversed())
        for current in [inventory, reversed] {
            var history = SessionLocationHistory()
            _ = history.report(older.prefixes, at: earlier, in: current)
            for location in current.checkouts where location.id == live.id || location.id == last.id {
                _ = history.report(location.prefixes, at: newer, in: current)
            }
            let tied = SessionReviewChoices(
                context: context, inventory: current, last: history.lastUsed(in: current, excluding: []))
            #expect(tied.suggestion == nil)
            #expect(tied.alternatives.allSatisfy { $0.evidence == nil })
            #expect(history.lastUsed(in: current, excluding: [live]) == last)
            _ = history.report(live.prefixes, at: newer.addingTimeInterval(1), in: current)
            let unique = SessionReviewChoices(
                context: context, inventory: current, last: history.lastUsed(in: current, excluding: []))
            #expect(unique.suggestion == live)
            #expect(unique.alternatives.first?.evidence == .last)
        }

        try fixture.git("switch", "-c", "feature/changed", at: primary)
        try fixture.git("worktree", "remove", recent.path)
        try fixture.git("worktree", "add", recent.path, "feature/recent")
        let refreshed = await manager.sessionBranches([session], in: catalog)
        let obsolete = SessionReviewChoices(
            context: context, inventory: refreshed.locations[session.id],
            live: [live], last: last)
        #expect(obsolete.suggestion == nil)
        #expect(obsolete.alternatives.count == 4)
        #expect(obsolete.alternatives.allSatisfy { $0.evidence == nil })
    }

    @Test func runtimeGroupingIncludesForegroundJobsAndOnlyKnownListenerPorts() throws {
        let root = try #require(LocationPrefixes("/project"))
        let project = try #require(LocationPrefixes("/project/subdir"))
        let other = try #require(LocationPrefixes("/project-old"))
        let target = TerminalProcessTarget(pane: 10, server: 2, agent: 15)
        let reading = TerminalProcessActivity(
            processes: [
                .init(pid: 10, parent: 2, name: "zsh", location: root, foreground: false, ports: []),
                .init(pid: 11, parent: 10, name: "dotnet", location: project, foreground: true, ports: []),
                .init(pid: 12, parent: 11, name: "MyApp", location: project, foreground: true, ports: [3000, 3000]),
                .init(pid: 13, parent: 10, name: "bun", location: project, foreground: true, ports: []),
                .init(pid: 14, parent: 10, name: "node", location: other, foreground: true, ports: []),
                .init(pid: 15, parent: 10, name: "AgentWorkspace", location: root, foreground: true, ports: []),
                .init(pid: 16, parent: 15, name: "node", location: project, foreground: true, ports: []),
                .init(pid: 17, parent: 15, name: "node", location: other, foreground: true, ports: [9999]),
            ], complete: true)
        #expect(
            reading.apps(target: target, roots: [root]) == [
                TerminalApp(id: 11, name: "dotnet", ports: [3000]), TerminalApp(id: 13, name: "bun", ports: []),
            ])
    }

    @Test @MainActor func changesOnlyReviewAndRejectsAReplacedWorktree() async throws {
        let fixture = try GitFixture()
        let sibling = fixture.root.appendingPathComponent("external sibling")
        try fixture.git("worktree", "add", "-b", "feature/activity", sibling.path)
        try Data("different working files\n".utf8).write(to: sibling.appendingPathComponent("sibling-only.txt"))
        try Data("main working files\n".utf8).write(to: fixture.repository.appendingPathComponent("main-only.txt"))
        let manager = fixture.manager()
        let catalog = try await manager.selectRepository(at: fixture.repository)
        let repository = try #require(catalog.activeRepository)
        let task = WorkspaceTask(repository: repository)
        let session = WorkspaceSession(
            id: UUID(), task: task, program: .shell, directory: repository.url, worktreeID: nil)
        let result = await manager.sessionBranches([session], in: catalog)
        let inventory = try #require(result.locations[session.id])
        let location = try #require(inventory.checkouts.first { $0.id == sibling.path })
        let context = ReviewContext(task: task, repository: repository, session: session)
        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        await review.open(context)
        #expect(review.snapshot?.files.contains { $0.name == "main-only.txt" } == true)
        let originalVisit = review.visit
        await review.chooseSessionCheckout(location, visit: originalVisit)
        #expect(review.visit != originalVisit && review.context == context)
        #expect(review.snapshot?.target.checkout.path == sibling.path)
        #expect(review.snapshot?.files.contains { $0.name == "sibling-only.txt" } == true)
        #expect(session.directory == repository.url)
        #expect(try fixture.git("branch", "--show-current") == "main")
        await review.chooseSessionCheckout(nil, visit: originalVisit)
        #expect(review.primaryCheckout == location.checkout)
        await review.chooseSessionCheckout(nil, visit: review.visit)
        #expect(review.snapshot?.target.checkout.path == repository.path)

        try fixture.git("switch", "-c", "feature/later", at: sibling)
        await review.chooseSessionCheckout(location, visit: review.visit)
        #expect(review.snapshot?.target.checkout.path == repository.path && review.error != nil)
        try fixture.git("switch", "feature/activity", at: sibling)
        await review.chooseSessionCheckout(location, visit: review.visit)
        #expect(review.primaryCheckout == location.checkout)

        try fixture.git("worktree", "remove", "--force", sibling.path)
        try fixture.git("worktree", "add", sibling.path, "feature/activity")
        let newest = await manager.sessionBranches([session], in: catalog)
        var history = SessionLocationHistory()
        let path = try #require(LocationPrefixes(sibling.path))
        let now = Date()
        // A previously confirmed claim cannot transfer to the replacement.
        #expect(history.report(path, at: now, in: inventory) == location)
        #expect(history.report(path, at: now, in: newest.locations[session.id]) == nil)
        await review.checkForChanges(visit: review.visit)
        #expect(review.primaryCheckout == location.checkout && review.stale != nil)
        await review.chooseSessionCheckout(nil, visit: review.visit)
        #expect(review.snapshot?.target.checkout.path == repository.path)
        await review.chooseSessionCheckout(location, visit: review.visit)
        #expect(review.snapshot?.target.checkout.path == repository.path && review.error != nil)
    }

    @Test func twoLiveRootsAndAnOlderShortToolRemainDistinct() async throws {
        let fixture = try GitFixture()
        let first = fixture.root.appendingPathComponent("first")
        let second = fixture.root.appendingPathComponent("second")
        try fixture.git("worktree", "add", "-b", "feature/short", first.path)
        try fixture.git("worktree", "add", "-b", "feature/live", second.path)
        let manager = fixture.manager()
        let catalog = try await manager.selectRepository(at: fixture.repository)
        let repository = try #require(catalog.activeRepository)
        let session = WorkspaceSession(
            id: UUID(), task: WorkspaceTask(repository: repository), program: .shell,
            directory: repository.url, worktreeID: nil)
        let result = await manager.sessionBranches([session], in: catalog)
        let inventory = try #require(result.locations[session.id])
        var history = SessionLocationHistory()
        let source = Date()
        let short = history.report(try #require(LocationPrefixes(first.path + "/sub")), at: source, in: inventory)
        let live = history.report(
            try #require(LocationPrefixes(second.path)), at: source.addingTimeInterval(1), in: inventory)
        #expect(short?.branch == "feature/short" && live?.branch == "feature/live")
        #expect(history.lastUsed(in: inventory, excluding: [inventory.launch, try #require(live)]) == short)
        #expect(
            history.report(try #require(LocationPrefixes(first.path + "-unrelated")), at: source, in: inventory) == nil)
        try fixture.git("switch", "-c", "feature/unseen", at: first)
        let changed = await manager.sessionBranches([session], in: catalog)
        let updated = try #require(changed.locations[session.id])
        let firstPath = try #require(LocationPrefixes(first.path + "/sub"))
        _ = history.report(firstPath, at: source, in: updated)
        #expect(history.lastUsed(in: updated, excluding: [updated.launch, try #require(live)]) == nil)
        let witnessed = history.report(firstPath, at: Date().addingTimeInterval(2), in: updated)
        #expect(witnessed?.branch == "feature/unseen")
        #expect(history.lastUsed(in: updated, excluding: [updated.launch, try #require(live)]) == witnessed)

        try fixture.git("switch", "-c", "feature/in-place")
        let renewed = await manager.sessionBranches([session], in: catalog)
        #expect(renewed.locations[session.id]?.launch.branch == "feature/in-place")
        #expect(renewed.locations[session.id]?.launch.id == session.directory.path)
    }
}

@Suite(.enabled(if: PrivateTmux.available, "Requires tmux on PATH"))
struct TerminalProcessTests {
    @Test @MainActor func localhostListenerFollowsItsBackgroundTabAndClearsOnClose() async throws {
        let tmux = try PrivateTmux()
        defer { tmux.cleanup() }
        let fixture = try GitFixture()
        let manager = fixture.manager(environment: tmux.environment)
        let catalog = try await manager.selectRepository(at: fixture.repository)
        let repository = try #require(catalog.activeRepository)
        let session = try await manager.start(
            task: WorkspaceTask(repository: repository), program: .shell, plan: .checkout(repository), size: tmux.size)
        let first = try #require(try await manager.terminalSnapshot(session)?.tabs.first)
        let snapshot = try await manager.changeTab(.create, in: session)
        let background = try #require(snapshot.tabs.first { $0.id != first.id })
        let port = try loopbackPort()
        try tmux.command(
            session.socket,
            [
                "send-keys", "-t", "%\(background.pane)", "-l", "/usr/bin/nc -lk 127.0.0.1 \(port)",
            ])
        try tmux.command(session.socket, ["send-keys", "-t", "%\(background.pane)", "Enter"])
        _ = try await manager.changeTab(.select(first.id), in: session)
        let terminal = TerminalController(manager: manager)
        terminal.applyCatalog(catalog)
        await terminal.refresh()
        for _ in 0..<25 {
            await terminal.refreshActivity()
            if terminal.sessionActivity[session.id]?.apps.contains(where: { $0.ports.contains(port) }) == true { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        let activity = try #require(terminal.sessionActivity[session.id])
        #expect(activity.tabs.first { $0.id == first.id }?.apps.isEmpty == true)
        let server = try #require(activity.tabs.first { $0.id == background.id })
        #expect(!server.active && server.apps.contains { $0.name == "nc" && $0.ports == [port] })
        _ = try await manager.changeTab(.close(background.id), in: session)
        await terminal.refreshActivity()
        #expect(terminal.sessionActivity[session.id]?.apps.isEmpty == true)
    }

    private func loopbackPort() throws -> UInt16 {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        try #require(socket >= 0)
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard bind(socket, $0, size) == 0 else { return -1 as Int32 }
                return getsockname(socket, $0, &size)
            }
        }
        try #require(result == 0)
        return UInt16(bigEndian: address.sin_port)
    }
}

extension SessionActivityTests {
    @Test @MainActor func clearingAnAddedComparisonsViewedFileAfterSwitchPersistsAcrossVisits() async throws {
        let fixture = try GitFixture()
        let additional = try GitFixture()
        let sibling = fixture.root.appendingPathComponent("external sibling")
        try fixture.git("worktree", "add", "-b", "feature/review", sibling.path)
        try Data("edit\n".utf8).write(to: additional.repository.appendingPathComponent("tracked"))
        let manager = fixture.manager()
        let catalog = try await manager.selectRepository(at: fixture.repository)
        let repository = try #require(catalog.activeRepository)
        let task = WorkspaceTask(repository: repository)
        let session = WorkspaceSession(
            id: UUID(), task: task, program: .shell, directory: repository.url, worktreeID: nil)
        let context = ReviewContext(task: task, repository: repository, session: session)
        let result = await manager.sessionBranches([session], in: catalog)
        let location = try #require(result.locations[session.id]?.checkouts.first { $0.id == sibling.path })
        let review = ReviewController(git: ReviewGit(store: WorkspaceStore(location: fixture.support)))
        await review.open(context)
        await review.addRepositories([additional.repository], visit: review.visit)
        func addedFile() throws -> UUID {
            try #require(
                review.comparisons.first { $0.id == additional.repository.path }?
                    .snapshot?.files.first { $0.name == "tracked" }?.id)
        }
        await review.setViewed(true, for: try addedFile(), visit: review.visit)
        #expect(review.browser.viewed.contains(try addedFile()))
        await review.chooseSessionCheckout(location, visit: review.visit)
        #expect(review.primaryCheckout == location.checkout)
        #expect(review.browser.viewed.contains(try addedFile()))
        await review.setViewed(false, for: try addedFile(), visit: review.visit)
        try Data("unrelated edit\n".utf8).write(to: additional.repository.appendingPathComponent("new"))
        await review.checkForChanges(visit: review.visit)
        #expect(!review.browser.viewed.contains(try addedFile()))
        review.leave()
        await review.open(context)
        #expect(!review.browser.viewed.contains(try addedFile()))
    }
}
