import Darwin
import Foundation

enum VerificationProcess {
    private static let logLimit = 256 * 1024

    static func run(
        _ command: VerificationPlan.Command, environment: [String: String],
        cancellation: VerificationCancellation, in folder: WorkflowDirectory, filename: String
    )
        -> VerificationRun.Invocation
    {
        let start = Date()
        var log = Data()
        var exit: Int32?
        var problems: [String] = []
        do {
            try execute(
                command, environment: environment, cancellation: cancellation, log: &log, exit: &exit,
                problems: &problems)
        } catch {
            problems.append(error.localizedDescription)
        }
        let end = Date()
        var path: String?
        do {
            guard try folder.publish(log, as: filename) else { throw WorkflowError("The log already exists.") }
            path = folder.path + "/" + filename
        } catch {
            problems.append("Could not save the private log. " + error.localizedDescription)
        }
        let excerpt = log.prefix(4096)
        return .init(
            command: command, startedAt: start, endedAt: end, exitCode: exit, logPath: path,
            log: String(decoding: excerpt, as: UTF8.self) + (excerpt.count < log.count ? "\n… More in saved log." : ""),
            problem: problems.isEmpty ? nil : problems.joined(separator: " "))
    }

    private static func execute(
        _ command: VerificationPlan.Command, environment: [String: String],
        cancellation: VerificationCancellation, log: inout Data, exit: inout Int32?, problems: inout [String]
    ) throws {
        guard let executable = command.executable else {
            throw WorkflowError("Executable unavailable at the reviewed path or on the app’s PATH.")
        }
        let cwd = open(command.directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard cwd >= 0 else { throw WorkspaceError.stale }
        defer { close(cwd) }
        guard try DirectoryID(descriptor: cwd) == command.identity else { throw WorkspaceError.stale }

        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw failure("Open output pipe", errno) }
        defer {
            close(fds[0])
            if fds[1] >= 0 { close(fds[1]) }
        }
        guard fcntl(fds[0], F_SETFD, FD_CLOEXEC) == 0, fcntl(fds[1], F_SETFD, FD_CLOEXEC) == 0,
            fcntl(fds[0], F_SETFL, O_NONBLOCK) == 0
        else { throw failure("Configure output pipe", errno) }

        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions), "Prepare file actions")
        defer { posix_spawn_file_actions_destroy(&actions) }
        if #available(macOS 26.0, *) {
            try check(posix_spawn_file_actions_addfchdir(&actions, cwd), "Set working directory")
        } else {
            try check(posix_spawn_file_actions_addfchdir_np(&actions, cwd), "Set working directory")
        }
        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0), "Open input")
        try check(posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO), "Redirect stdout")
        try check(posix_spawn_file_actions_adddup2(&actions, fds[1], STDERR_FILENO), "Redirect stderr")
        try check(posix_spawn_file_actions_addclose(&actions, fds[1]), "Close output descriptor")

        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes), "Prepare process attributes")
        defer { posix_spawnattr_destroy(&attributes) }
        var mask = sigset_t()
        sigemptyset(&mask)
        try check(posix_spawnattr_setsigmask(&attributes, &mask), "Set signal mask")
        var defaults = sigset_t()
        sigfillset(&defaults)
        try check(posix_spawnattr_setsigdefault(&attributes, &defaults), "Set signal handlers")
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT
        try check(posix_spawnattr_setflags(&attributes, Int16(flags)), "Set process flags")
        try check(posix_spawnattr_setpgroup(&attributes, 0), "Create process group")

        var argv = command.check.argv.map { strdup($0) }
        var env = environment.map { strdup("\($0.key)=\($0.value)") }
        defer {
            argv.forEach { free($0) }
            env.forEach { free($0) }
        }
        guard !argv.contains(nil), !env.contains(nil) else { throw failure("Allocate arguments", ENOMEM) }
        argv.append(nil)
        env.append(nil)
        guard !cancellation.requested else { throw WorkflowError("Cancelled before launch.") }
        var pid: pid_t = 0
        try check(posix_spawn(&pid, executable, &actions, &attributes, &argv, &env), "Launch")
        close(fds[1])
        fds[1] = -1

        var buffer = [UInt8](repeating: 0, count: 8192)
        var truncated = false
        var readError: Int32?
        func drain() {
            for _ in 0..<16 {
                let bytes = read(fds[0], &buffer, buffer.count)
                if bytes < 0 && errno != EAGAIN && errno != EINTR { readError = errno }
                guard bytes > 0 else { return }
                let count = min(bytes, logLimit - log.count)
                log.append(contentsOf: buffer.prefix(count))
                if count < bytes { truncated = true }
            }
        }

        var deadline: UInt64?
        while true {
            drain()
            if cancellation.requested, deadline == nil {
                kill(-pid, SIGTERM)
                deadline = DispatchTime.now().uptimeNanoseconds + 350_000_000
            }
            var observation = siginfo_t()
            // Keep the group leader unreaped until signalling finishes so its group ID cannot be reused.
            let waited = waitid(P_PID, id_t(pid), &observation, WEXITED | WNOHANG | WNOWAIT)
            if waited != 0 && errno != EINTR {
                problems.append(failure("Observe process", errno).localizedDescription)
                break
            }
            if observation.si_pid == pid || deadline.map({ DispatchTime.now().uptimeNanoseconds >= $0 }) == true {
                kill(-pid, SIGKILL)
                var status: Int32 = 0
                var reaped: pid_t
                repeat { reaped = waitpid(pid, &status, 0) } while reaped < 0 && errno == EINTR
                if reaped == pid {
                    let signal = status & 0x7f
                    if signal == 0 {
                        exit = (status >> 8) & 0xff
                    } else {
                        problems.append("Terminated by signal \(signal).")
                    }
                } else {
                    problems.append(failure("Collect exit status", errno).localizedDescription)
                }
                drain()
                break
            }
            usleep(20_000)
        }
        if truncated { problems.append("Output exceeded \(logLimit / 1024) KiB and was truncated.") }
        if let readError { problems.append(failure("Read output", readError).localizedDescription) }
    }

    private static func check(_ code: Int32, _ operation: String) throws {
        if code != 0 { throw failure(operation, code) }
    }

    private static func failure(_ operation: String, _ code: Int32) -> WorkflowError {
        WorkflowError("\(operation) failed: \(String(cString: strerror(code))).")
    }
}
