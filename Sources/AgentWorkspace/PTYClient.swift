import Darwin
import Foundation

struct TerminalSize: Equatable, Sendable {
    let columns: UInt16
    let rows: UInt16

    init?(columns: Int, rows: Int) {
        guard columns >= 2, rows > 0, let width = UInt16(exactly: columns), let height = UInt16(exactly: rows)
        else { return nil }
        self.columns = width
        self.rows = height
    }

    var windowSize: winsize { winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0) }
}

@MainActor
final class PTYClient {
    private let process: Process
    private let slave: FileHandle
    private let reader: DispatchSourceRead
    private let writer: DispatchIO
    private var master: Int32 { Int32(reader.handle) }
    private let render: (Data) async throws -> Void
    private var completion: ((Result<Int32, Error>) -> Void)?
    private var rendering = false
    private var exitStatus: Int32?

    init(
        process: Process, size: TerminalSize,
        render: @escaping (Data) async throws -> Void,
        completion: @escaping (Result<Int32, Error>) -> Void
    ) throws {
        var primary: Int32 = -1
        var replica: Int32 = -1
        var geometry = size.windowSize
        guard openpty(&primary, &replica, nil, nil, &geometry) == 0 else { throw Self.ioError() }
        // Darwin can discard unread output when the last slave closes. Keep our handle
        // through child exit while the renderer acknowledges any outstanding frame.
        slave = FileHandle(fileDescriptor: replica, closeOnDealloc: true)

        let master = primary
        let input = dup(master)
        guard input >= 0, fcntl(master, F_SETFL, O_NONBLOCK) == 0 else {
            let error = Self.ioError()
            if input >= 0 { close(input) }
            close(master)
            throw error
        }
        self.process = process
        self.render = render
        self.completion = completion
        reader = DispatchSource.makeReadSource(fileDescriptor: master, queue: .main)
        reader.setCancelHandler { close(master) }
        writer = DispatchIO(type: .stream, fileDescriptor: input, queue: .main) { _ in close(input) }
        reader.setEventHandler { [weak self] in self?.readOutput() }
        reader.activate()

        process.standardInput = slave
        process.standardOutput = slave
        process.standardError = slave
        process.terminationHandler = { [weak self] child in
            DispatchQueue.main.async { self?.exited(child.terminationStatus) }
        }
        do {
            try process.run()
        } catch {
            closeStreams()
            throw error
        }
    }

    func send(_ bytes: Data) {
        guard !reader.isCancelled, !bytes.isEmpty else { return }
        let data = bytes.withUnsafeBytes { DispatchData(bytes: $0) }
        // A stream channel serializes partial writes, including pastes larger than the PTY buffer.
        writer.write(offset: 0, data: data, queue: .main) { [weak self] _, _, error in
            guard error != 0 else { return }
            MainActor.assumeIsolated {
                guard let self, !self.reader.isCancelled else { return }
                self.finish(.failure(Self.ioError(error)))
            }
        }
    }

    func resize(to size: TerminalSize) {
        guard !reader.isCancelled, process.isRunning else { return }
        var geometry = size.windowSize
        guard ioctl(master, TIOCSWINSZ, &geometry) == 0 else {
            finish(.failure(Self.ioError()))
            return
        }
        // Process doesn't make the outer PTY its controlling tty. Notify just our tmux client.
        kill(process.processIdentifier, SIGWINCH)
    }

    func detach() {
        completion = nil
        closeStreams()
        if process.isRunning { process.terminate() }
    }

    private func readOutput() {
        guard !reader.isCancelled, !rendering else { return }
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        var count: Int
        repeat {
            count = read(master, &buffer, buffer.count)
        } while count < 0 && errno == EINTR
        if count < 0 {
            if errno == EAGAIN && exitStatus == nil { return }
            if errno != EIO && errno != EAGAIN {
                finish(.failure(Self.ioError()))
                return
            }
        }
        guard count > 0 else {
            closeStreams()
            if let exitStatus { finish(.success(exitStatus)) }
            return
        }

        // Acknowledge one chunk at a time so a fast producer cannot outrun Ghostty.
        rendering = true
        reader.suspend()
        let bytes = Data(buffer.prefix(count))
        Task {
            do {
                try await render(bytes)
                guard !reader.isCancelled else { return }
                rendering = false
                reader.resume()
                if exitStatus != nil { readOutput() }
            } catch {
                finish(.failure(error))
            }
        }
    }

    private func exited(_ status: Int32) {
        exitStatus = status
        if reader.isCancelled {
            finish(.success(status))
        } else {
            readOutput()
        }
    }

    private func finish(_ result: Result<Int32, Error>) {
        let notify = completion
        detach()
        notify?(result)
    }

    private func closeStreams() {
        guard !reader.isCancelled else { return }
        reader.cancel()
        if rendering { reader.resume() }
        writer.close(flags: .stop)
        try? slave.close()
    }

    private static func ioError(_ code: Int32 = errno) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
