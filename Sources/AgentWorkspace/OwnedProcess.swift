import Darwin
import Foundation

// Runs one child as the leader of its own process group, blocking the calling thread until the child exits.
struct OwnedProcess {
    enum Status: Equatable, Sendable {
        case exited(Int32)
        case signalled(Int32)
        case unavailable(String)
    }

    enum Stop: Equatable, Sendable {
        case requested, deadline
    }

    struct Completion: Sendable {
        let status: Status
        let stop: Stop?
        let readProblem: String?
        // Why descendants might still be running. Always nil without a process limit.
        let cleanupProblem: String?
    }

    let executable: String
    let argv: [String]
    let environment: [String: String]
    // The caller opens, checks and closes these descriptors. Without an input the child reads /dev/null.
    let directory: Int32
    var input: Int32?
    // Dispatch times use the uptime clock, which doesn't advance while the Mac sleeps.
    var deadline: DispatchTime?
    let grace: DispatchTimeInterval
    // With a limit, descendants that left the process group are tracked and removed as well.
    var processLimit: Int?

    // Without a separate handler, stderr shares the stdout pipe so the output stays in order.
    // `stopping` is called before the first signal.
    func run(
        stop: () -> Bool, launched: (pid_t, Date) -> Void = { _, _ in }, stopping: (Stop) -> Void = { _ in },
        output: (UnsafeRawBufferPointer) -> Void, errors: ((UnsafeRawBufferPointer) -> Void)? = nil
    ) throws -> Completion {
        let stdout = try OutputPipe()
        let stderr = errors == nil ? nil : try OutputPipe()
        let pid = try launch(stdout: stdout.writer, stderr: (stderr ?? stdout).writer, stop: stop)
        stdout.closeWriter()
        stderr?.closeWriter()

        var ledger = processLimit.map { ProcessLedger(leader: pid, limit: $0) }
        launched(pid, TerminalProcessScanner.Identity(pid)?.started ?? Date())

        func drain(final: Bool = false) {
            stdout.drain(final: final, output)
            if let errors { stderr?.drain(final: final, errors) }
        }
        var stopped: Stop?
        func complete(_ status: Status, cleanupProblem: String?) -> Completion {
            let problem = stdout.problem ?? stderr?.problem
            return Completion(
                status: status, stop: stopped,
                readProblem: problem.map { Self.failure("Read output", $0).localizedDescription },
                cleanupProblem: cleanupProblem)
        }

        var killTime: DispatchTime?
        var sampleTime = DispatchTime.now()
        while true {
            drain()
            if ledger != nil, .now() >= sampleTime {
                ledger?.sample()
                sampleTime = .now() + .milliseconds(250)
            }
            if stopped == nil {
                stopped = stop() ? .requested : deadline.map { .now() >= $0 } == true ? .deadline : nil
                if let stopped {
                    stopping(stopped)
                    // A leader that dies on SIGTERM orphans its commands, so record the latest ones first.
                    ledger?.sample()
                    kill(-pid, SIGTERM)
                    killTime = .now() + grace
                }
            }
            let observed = Self.observe(pid)
            if case .failure(let problem) = observed, problem.code == .ECHILD {
                // Something else reaped the child, so its IDs may already belong to an unrelated process.
                let message = Self.failure("Observe process", ECHILD).localizedDescription
                return complete(.unavailable(message), cleanupProblem: ledger.map { _ in message })
            }
            if (try? observed.get()) != false || killTime.map({ .now() >= $0 }) == true {
                let exited = { (try? Self.observe(pid).get()) == true }
                let cleanupProblem = ledger?.removeAll(leaderExited: exited)
                if ledger == nil { kill(-pid, SIGKILL) }
                // Collecting a tracked leader that survived SIGKILL would block this thread.
                var status = ledger == nil || exited() ? Self.reap(pid) : .unavailable("The process didn’t exit.")
                drain(final: true)
                if case .failure(let problem) = observed {
                    status = .unavailable(Self.failure("Observe process", problem.code.rawValue).localizedDescription)
                }
                return complete(status, cleanupProblem: cleanupProblem)
            }
            usleep(20_000)
        }
    }

    // Reports whether the child has exited. Keep the group leader unreaped until signalling finishes so its
    // group ID cannot be reused.
    private static func observe(_ pid: pid_t) -> Result<Bool, POSIXError> {
        var observation = siginfo_t()
        guard waitid(P_PID, id_t(pid), &observation, WEXITED | WNOHANG | WNOWAIT) == 0 else {
            return errno == EINTR ? .success(false) : .failure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
        }
        return .success(observation.si_pid == pid)
    }

    private func launch(stdout: Int32, stderr: Int32, stop: () -> Bool) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        try Self.check(posix_spawn_file_actions_init(&actions), "Prepare file actions")
        defer { posix_spawn_file_actions_destroy(&actions) }
        if #available(macOS 26.0, *) {
            try Self.check(posix_spawn_file_actions_addfchdir(&actions, directory), "Set working directory")
        } else {
            try Self.check(posix_spawn_file_actions_addfchdir_np(&actions, directory), "Set working directory")
        }
        if let input {
            try Self.check(posix_spawn_file_actions_adddup2(&actions, input, STDIN_FILENO), "Redirect input")
        } else {
            try Self.check(
                posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0), "Open input")
        }
        try Self.check(posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO), "Redirect stdout")
        try Self.check(posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO), "Redirect stderr")

        var attributes: posix_spawnattr_t?
        try Self.check(posix_spawnattr_init(&attributes), "Prepare process attributes")
        defer { posix_spawnattr_destroy(&attributes) }
        var mask = sigset_t()
        sigemptyset(&mask)
        try Self.check(posix_spawnattr_setsigmask(&attributes, &mask), "Set signal mask")
        var defaults = sigset_t()
        sigfillset(&defaults)
        try Self.check(posix_spawnattr_setsigdefault(&attributes, &defaults), "Set signal handlers")
        // Every descriptor not set up by the file actions above is closed in the child.
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT
        try Self.check(posix_spawnattr_setflags(&attributes, Int16(flags)), "Set process flags")
        try Self.check(posix_spawnattr_setpgroup(&attributes, 0), "Create process group")

        var arguments = argv.map { strdup($0) }
        var variables = environment.map { strdup("\($0.key)=\($0.value)") }
        defer {
            arguments.forEach { free($0) }
            variables.forEach { free($0) }
        }
        guard !arguments.contains(nil), !variables.contains(nil) else {
            throw Self.failure("Allocate arguments", ENOMEM)
        }
        arguments.append(nil)
        variables.append(nil)
        guard !stop() else { throw WorkflowError("Cancelled before launch.") }
        var pid: pid_t = 0
        try Self.check(posix_spawn(&pid, executable, &actions, &attributes, &arguments, &variables), "Launch")
        return pid
    }

    private static func reap(_ pid: pid_t) -> Status {
        var status: Int32 = 0
        var reaped: pid_t
        repeat { reaped = waitpid(pid, &status, 0) } while reaped < 0 && errno == EINTR
        guard reaped == pid else {
            return .unavailable(failure("Collect exit status", errno).localizedDescription)
        }
        let signal = status & 0x7f
        return signal == 0 ? .exited((status >> 8) & 0xff) : .signalled(signal)
    }

    fileprivate static func check(_ code: Int32, _ operation: String) throws {
        if code != 0 { throw failure(operation, code) }
    }

    fileprivate static func failure(_ operation: String, _ code: Int32) -> WorkflowError {
        WorkflowError("\(operation) failed: \(String(cString: strerror(code))).")
    }
}

private final class OutputPipe {
    private(set) var writer: Int32
    private(set) var problem: Int32?
    private let reader: Int32
    private var buffer = [UInt8](repeating: 0, count: 8192)

    init() throws {
        var fds: [Int32] = [-1, -1]
        try OwnedProcess.check(pipe(&fds) == 0 ? 0 : errno, "Open output pipe")
        reader = fds[0]
        writer = fds[1]
        guard fcntl(reader, F_SETFD, FD_CLOEXEC) == 0, fcntl(writer, F_SETFD, FD_CLOEXEC) == 0,
            fcntl(reader, F_SETFL, O_NONBLOCK) == 0
        else { throw OwnedProcess.failure("Configure output pipe", errno) }
    }

    deinit {
        close(reader)
        closeWriter()
    }

    func closeWriter() {
        if writer >= 0 { close(writer) }
        writer = -1
    }

    // Read what is available now. A descendant can keep the pipe open, so never wait for its end.
    // The final read takes everything a full pipe can hold, with room for a writer that couldn't be stopped.
    func drain(final: Bool, _ receive: (UnsafeRawBufferPointer) -> Void) {
        for _ in 0..<(final ? 128 : 16) {
            var bytes = 0
            repeat { bytes = read(reader, &buffer, buffer.count) } while bytes < 0 && errno == EINTR
            if bytes < 0 && errno != EAGAIN { problem = errno }
            guard bytes > 0 else { return }
            buffer.withUnsafeBytes { receive(UnsafeRawBufferPointer(rebasing: $0[..<bytes])) }
        }
    }
}

// Descendants seen while the leader runs. Agents give each command its own process group, and a process whose
// parent exits can no longer be traced back to the leader.
struct ProcessLedger {
    private typealias Identity = TerminalProcessScanner.Identity

    private static let proofTime = DispatchTimeInterval.seconds(5)

    private let leader: pid_t
    private let limit: Int
    private var entries: [pid_t: Identity] = [:]
    private var overflowed = false

    init(leader: pid_t, limit: Int) {
        self.leader = leader
        self.limit = min(limit, 2048)
    }

    // Only call this while the leader is unreaped. Its group ID could otherwise be reused.
    mutating func sample() {
        entries = entries.filter { $0.value.sameStart(as: Identity($0.key)) }
        for pid in Self.pids({ proc_listpgrppids(leader, $0, $1) }) {
            if let member = Identity(pid), member.group == UInt32(leader) { add(member) }
        }
        var queue = [Identity(leader)].compactMap { $0 } + entries.values
        var index = 0
        while index < queue.count {
            let parent = queue[index]
            index += 1
            let children = Self.pids { proc_listchildpids(parent.pid, $0, $1) }
            guard parent.sameStart(as: Identity(parent.pid)) else { continue }
            for pid in children {
                if let child = Identity(pid), child.parent == parent.pid, add(child) { queue.append(child) }
            }
        }
    }

    // Kills the group and every recorded process until none remain. Returns a reason if that can't be shown.
    mutating func removeAll(leaderExited: () -> Bool) -> String? {
        let end = DispatchTime.now() + Self.proofTime
        while true {
            sample()
            kill(-leader, SIGKILL)
            if entries.isEmpty, leaderExited() { break }
            for entry in entries.values where entry.sameStart(as: Identity(entry.pid)) { kill(entry.pid, SIGKILL) }
            guard .now() < end else { return "\(entries.count) of the agent’s processes may still be running." }
            usleep(10_000)
        }
        return overflowed ? "The agent started more processes than the process limit allows tracking." : nil
    }

    @discardableResult
    private mutating func add(_ process: Identity) -> Bool {
        guard process.pid > 1, process.pid != leader, entries[process.pid] == nil else { return false }
        guard entries.count < limit else {
            overflowed = true
            return false
        }
        entries[process.pid] = process
        return true
    }

    // The buffer is larger than any process limit, so a full one also overflows the ledger.
    private static func pids(_ list: (UnsafeMutableRawPointer?, Int32) -> Int32) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 4096)
        let count = pids.withUnsafeMutableBytes { Int(list($0.baseAddress, Int32($0.count))) }
        return Array(pids.prefix(max(0, count)))
    }
}

extension TerminalProcessScanner.Identity {
    fileprivate var started: Date { Date(timeIntervalSince1970: Double(second) + Double(microsecond) / 1_000_000) }

    // Unlike sameProcess(as:), this still matches after the process loses its parent.
    fileprivate func sameStart(as other: Self?) -> Bool {
        pid == other?.pid && second == other?.second && microsecond == other?.microsecond
    }
}
