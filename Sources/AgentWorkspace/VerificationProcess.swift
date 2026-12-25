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

        let process = OwnedProcess(
            executable: executable, argv: command.check.argv, environment: environment, directory: cwd,
            grace: .milliseconds(350))
        var truncated = false
        let completion = try process.run(
            stop: { cancellation.requested },
            output: { bytes in
                let count = min(bytes.count, logLimit - log.count)
                log.append(contentsOf: bytes.prefix(count))
                if count < bytes.count { truncated = true }
            })
        switch completion.status {
        case .exited(let code): exit = code
        case .signalled(let signal): problems.append("Terminated by signal \(signal).")
        case .unavailable(let problem): problems.append(problem)
        }
        if truncated { problems.append("Output exceeded \(logLimit / 1024) KiB and was truncated.") }
        if let problem = completion.readProblem { problems.append(problem) }
    }
}
