import Darwin
import Foundation
import os

final class SessionDiscoveryRequest: Sendable {
    private enum State: Sendable { case pending, cancelled, committed }
    private let state = OSAllocatedUnfairLock(initialState: State.pending)

    func cancel() {
        state.withLock { if $0 == .pending { $0 = .cancelled } }
    }

    func checkCancellation() throws {
        if state.withLock({ $0 == .cancelled }) { throw CancellationError() }
    }

    // Cancellation and commit compete for the pending request. The caller applies outside the lock.
    func claimCommit() -> Bool {
        state.withLock {
            guard $0 == .pending else { return false }
            $0 = .committed
            return true
        }
    }
}

struct SocketFingerprint: Equatable, Sendable {
    let identity: DirectoryID
    let changeSeconds: Int
    let changeNanoseconds: Int

    init?(_ info: stat) {
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() else { return nil }
        identity = DirectoryID(stat: info)
        changeSeconds = info.st_ctimespec.tv_sec
        changeNanoseconds = info.st_ctimespec.tv_nsec
    }

    static func read(_ path: String) -> Self? {
        (try? fileInfo(path)).flatMap(Self.init)
    }
}

struct SessionDiscovery: Sendable {
    struct Candidate: Sendable {
        let socket: String
        let path: String
        let hookSession: WorkspaceSession?
    }

    struct Probe: Sendable {
        let fingerprint: SocketFingerprint?
        var session: WorkspaceSession?
        var noServer = false
        var fallbackExit = false
    }

    private let queue: OperationQueue
    private let didProbe: (@Sendable (String) -> Void)?

    init(didProbe: (@Sendable (String) -> Void)?) {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 2
        self.queue = queue
        self.didProbe = didProbe
    }

    func scan(
        _ candidates: [Candidate], executable: URL, environment: [String: String], request: SessionDiscoveryRequest
    ) async throws -> [String: Probe] {
        try await withThrowingTaskGroup(of: (String, Probe).self) { group in
            for candidate in candidates {
                group.addTask {
                    let result = try await withCheckedThrowingContinuation { continuation in
                        queue.addOperation {
                            continuation.resume(
                                with: Result {
                                    try request.checkCancellation()
                                    let result = try Self.probe(candidate, executable, environment, request)
                                    didProbe?(candidate.socket)
                                    return result
                                })
                        }
                    }
                    return (candidate.socket, result)
                }
            }
            var results: [String: Probe] = [:]
            for try await (socket, result) in group { results[socket] = result }
            return results
        }
    }

    private static func probe(
        _ candidate: Candidate, _ executable: URL, _ environment: [String: String], _ request: SessionDiscoveryRequest
    ) throws -> Probe {
        let fingerprint = SocketFingerprint.read(candidate.path)
        var probe = Probe(fingerprint: fingerprint)
        guard let fingerprint else { return probe }

        func run(_ arguments: [String]) throws -> CommandOutput? {
            let process = command(executable, environment, candidate.path, arguments)
            return try commandResult(process, cancellation: request.checkCancellation)
        }

        do {
            if let result = try run(WorkspaceSession.query) {
                probe.noServer = noServer(result)
                if let output = text(result) {
                    probe.session = WorkspaceSession.parse(socket: candidate.socket, output: output)
                }
            }
            if !probe.noServer, let old = candidate.hookSession, probe.session.map(old.matches) != true,
                SocketFingerprint.read(candidate.path) == fingerprint
            {
                // As with the original fallback, inability to start this command is inconclusive.
                do {
                    if let result = try run(["list-sessions"]) { probe.fallbackExit = noServer(result) }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // No conclusive exit.
                }
            }
        } catch LaunchError.timeout {
            // A timed-out query is already inconclusive. Skip the fallback probe.
        }
        return probe
    }

    static func command(_ executable: URL, _ environment: [String: String], _ path: String, _ arguments: [String])
        -> Process
    {
        let process = Process()
        process.executableURL = executable
        process.environment = environment
        // The absolute socket also works in Ghostty when its TMUX_TMPDIR differs.
        process.arguments = ["-N", "-u", "-S", path] + arguments
        return process
    }

    static func text(_ result: CommandOutput) -> String? {
        guard result.status == 0 else { return nil }
        return String(data: result.stdout, encoding: .utf8)
    }

    static func noServer(_ result: CommandOutput) -> Bool {
        result.status == 1 && result.stdout.isEmpty && result.stderr.starts(with: "no server running on ".utf8)
    }

    static func commandResult(_ process: Process, cancellation: (() throws -> Void)? = nil) throws -> CommandOutput? {
        do {
            return try CommandOutput(process, timeout: 2, limit: 64 * 1024, cancellation: cancellation)
        } catch CommandOutput.Failure.timeout {
            throw LaunchError.timeout
        } catch is CommandOutput.Failure {
            return nil
        }
    }
}
