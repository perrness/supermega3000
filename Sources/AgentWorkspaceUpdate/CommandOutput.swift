import Darwin
import Foundation

package struct CommandOutput {
    package enum Failure: Error { case timeout, output, interrupted }

    package let status: Int32
    package let stdout: Data
    package let stderr: Data

    // Drain both pipes while the child runs. Neither a full pipe nor a writer
    // inherited by a descendant should turn a short command into an unbounded wait.
    package init(
        _ process: Process, timeout: TimeInterval, limit: Int = 16 * 1024 * 1024,
        cancellation: (() throws -> Void)? = nil
    ) throws {
        let pipes = [Pipe(), Pipe()]
        let done = DispatchSemaphore(value: 0)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipes[0]
        process.standardError = pipes[1]
        process.terminationHandler = { _ in done.signal() }
        let deadline = DispatchTime.now() + timeout
        try cancellation?()
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
                if done.wait(timeout: .now() + 0.25) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            for pipe in pipes { try? pipe.fileHandleForReading.close() }
        }
        var descriptors = pipes.map {
            pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        }
        var data = [Data(), Data()]
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        while descriptors.contains(where: { $0.fd >= 0 }) {
            try cancellation?()
            let now = DispatchTime.now()
            guard now < deadline else { throw Failure.timeout }
            let milliseconds = Int32((deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000)
            let count = poll(&descriptors, 2, cancellation == nil ? milliseconds : min(milliseconds, 50))
            if count < 0 && errno == EINTR { continue }
            if count == 0 && cancellation != nil { continue }
            guard count > 0 else { throw Failure.timeout }
            for index in descriptors.indices where descriptors[index].revents != 0 {
                let readCount = read(descriptors[index].fd, &buffer, buffer.count)
                if readCount < 0 && errno == EINTR { continue }
                guard readCount >= 0, data[index].count + readCount <= limit else { throw Failure.output }
                if readCount == 0 {
                    descriptors[index].fd = -1
                } else {
                    data[index].append(buffer, count: readCount)
                }
            }
        }
        while true {
            try cancellation?()
            let wake = cancellation == nil ? deadline : min(deadline, .now() + .milliseconds(50))
            if done.wait(timeout: wake) == .success { break }
            if DispatchTime.now() >= deadline { throw Failure.timeout }
        }
        try cancellation?()
        guard process.terminationReason == .exit else { throw Failure.interrupted }
        status = process.terminationStatus
        stdout = data[0]
        stderr = data[1]
    }
}
