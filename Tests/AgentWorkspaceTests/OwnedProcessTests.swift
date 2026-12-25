import Darwin
import Foundation
import Testing

@testable import AgentWorkspace

// Uses only processes these tests start.
struct OwnedProcessTests {
    private struct Output {
        var completion: OwnedProcess.Completion
        var stdout = Data()
        var stderr = Data()
        var text: String { String(decoding: stdout, as: UTF8.self) }
    }

    private static func run(
        _ script: String, input: Int32? = nil, deadline: DispatchTime? = nil,
        grace: DispatchTimeInterval = .milliseconds(200), processLimit: Int? = nil, separate: Bool = true,
        stop: (Data) -> Bool = { _ in false }, stopping: (OwnedProcess.Stop) -> Void = { _ in }
    ) throws -> Output {
        let directory = open("/private/tmp", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        defer { close(directory) }
        let process = OwnedProcess(
            executable: "/bin/sh", argv: ["sh", "-c", script], environment: ["PATH": "/usr/bin:/bin"],
            directory: directory, input: input, deadline: deadline, grace: grace, processLimit: processLimit)
        var stdout = Data()
        var stderr = Data()
        let completion = try process.run(
            stop: { stop(stdout) }, stopping: stopping, output: { stdout.append(contentsOf: $0) },
            errors: separate ? { stderr.append(contentsOf: $0) } : nil)
        return Output(completion: completion, stdout: stdout, stderr: stderr)
    }

    static func alive(_ pid: pid_t) -> Bool { TerminalProcessScanner.Identity(pid) != nil }

    private static func pids(_ text: String) -> [pid_t] {
        text.split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
    }

    @Test func readsTheInputDescriptorAndSeparatesStderr() throws {
        let file = URL(fileURLWithPath: "/private/tmp/aw-input-\(UUID())")
        try Data("one\ntwo".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let input = open(file.path, O_RDONLY | O_CLOEXEC)
        defer { close(input) }
        let separate = try Self.run("cat; echo problem >&2; pwd; exit 7", input: input)
        #expect(separate.text == "one\ntwo/private/tmp\n")
        #expect(separate.stderr == Data("problem\n".utf8))
        #expect(separate.completion.status == .exited(7))
        #expect(separate.completion.cleanupProblem == nil)

        let merged = try Self.run("cat; echo a; echo b >&2; echo c", separate: false)
        #expect(merged.text == "a\nb\nc\n")
        #expect(merged.stderr.isEmpty)
    }

    @Test func deadlineTerminatesAndThenKillsAProcessThatIgnoresIt() throws {
        var stops: [OwnedProcess.Stop] = []
        let polite = try Self.run(
            "exec sleep 30", deadline: .now() + 0.1, grace: .seconds(10), stopping: { stops.append($0) })
        #expect(polite.completion.stop == .deadline)
        #expect(polite.completion.status == .signalled(SIGTERM))
        let stubborn = try Self.run(
            "trap '' TERM; echo started; while :; do sleep 0.05; done", deadline: .now() + 0.3)
        #expect(stubborn.completion.stop == .deadline)
        #expect(stubborn.completion.status == .signalled(SIGKILL))
        #expect(stubborn.text == "started\n")
        #expect(stops == [.deadline])
    }

    @Test(arguments: [nil, 64]) func outputWrittenJustBeforeExitIsComplete(processLimit: Int?) throws {
        // Larger than one polling interval reads, with a full pipe left behind at exit.
        let output = try Self.run(
            "head -c 1500000 /dev/zero | tr '\\0' a; printf END; printf late >&2", processLimit: processLimit)
        #expect(output.stdout.count == 1_500_003)
        #expect(output.stdout.suffix(3) == Data("END".utf8))
        #expect(output.stderr == Data("late".utf8))
    }

    @Test func removesDetachedDescendantsAfterASuccessfulExit() throws {
        // One child keeps its parent, one is orphaned, and both leave the leader's process group.
        let script = """
            set -m
            (trap '' TERM; exec sleep 30) & echo $!
            (trap '' TERM; (trap '' TERM; echo $(exec sh -c 'echo $PPID'); exec sleep 30) & sleep 0.6) &
            sleep 1
            """
        let output = try Self.run(script, processLimit: 64)
        let pids = Self.pids(output.text)
        #expect(output.completion.status == .exited(0))
        #expect(output.completion.cleanupProblem == nil)
        #expect(pids.count == 2)
        for pid in pids { #expect(!Self.alive(pid)) }
    }

    @Test func stoppingKillsDescendantsButNotUnrelatedProcesses() throws {
        let unrelated = Process()
        unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep")
        unrelated.arguments = ["30"]
        try unrelated.run()
        defer { unrelated.terminate() }
        let output = try Self.run(
            "set -m; (trap '' TERM; exec sleep 30) & echo $!; trap '' TERM; while :; do sleep 0.05; done",
            processLimit: 64, stop: { !$0.isEmpty })
        let pid = try #require(Self.pids(output.text).first)
        #expect(output.completion.stop == .requested)
        #expect(output.completion.cleanupProblem == nil)
        #expect(!Self.alive(pid))
        #expect(Self.alive(unrelated.processIdentifier))
    }

    @Test func stoppingRecordsACommandStartedSinceTheLastSample() throws {
        // The leader dies on SIGTERM. Its command has only just started, in a group of its own.
        let output = try Self.run(
            "set -m; sh -c 'trap \"\" TERM; echo $$; exec sleep 30' & wait", grace: .seconds(10), processLimit: 64,
            stop: { !$0.isEmpty })
        let pid = try #require(Self.pids(output.text).first)
        defer { if Self.alive(pid) { kill(pid, SIGKILL) } }
        #expect(output.completion.status == .signalled(SIGTERM))
        #expect(output.completion.cleanupProblem == nil)
        #expect(!Self.alive(pid))
    }

    @Test func exceedingTheProcessLimitLeavesCleanupUnproven() throws {
        let output = try Self.run("sleep 0.6 & sleep 0.6 & wait", processLimit: 1)
        #expect(output.completion.status == .exited(0))
        #expect(output.completion.cleanupProblem?.contains("process limit") == true)
    }
}
