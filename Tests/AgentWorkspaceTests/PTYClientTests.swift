import Foundation
import Testing

@testable import AgentWorkspace

@Test func rejectsInvalidWebViewGeometry() {
    #expect(TerminalSize(columns: 0, rows: 24) == nil)
    #expect(TerminalSize(columns: 80, rows: -1) == nil)
    #expect(TerminalSize(columns: 65536, rows: 24) == nil)
    #expect(TerminalSize(columns: 80, rows: 65536) == nil)
}

@Test @MainActor
func realPTYTransportsInputResizesAndDrainsOutputBeforeExit() async throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [
        "-c",
        #"stty -echo; stty size; IFS= read -r text; stty size; printf '<%s>' "$text"; exit 7"#,
    ]
    var output = Data()
    var exit: Result<Int32, Error>?
    let size = try #require(TerminalSize(columns: 90, rows: 25))
    let client = try PTYClient(
        process: process, size: size, render: { output.append($0) }, completion: { exit = $0 })
    defer { client.detach() }
    try await waitUntil { output.contains(10) }
    try #require(String(decoding: output, as: UTF8.self).contains("25 90"))

    client.resize(to: try #require(TerminalSize(columns: 120, rows: 40)))
    client.send(Data("hello \u{2603}\r".utf8))
    try await waitUntil { exit != nil }
    let result = try #require(exit)
    #expect(try result.get() == 7)
    let text = String(decoding: output, as: UTF8.self).replacingOccurrences(of: "\r", with: "")
    #expect(text.hasSuffix("40 120\n<hello \u{2603}>"))
}

@Test @MainActor
func resizeWhileRendererIsBusyKeepsTheLastOutputAfterExit() async throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", "stty -echo; printf ready; read -r answer; stty size; printf done"]
    var output = Data()
    var exit: Result<Int32, Error>?
    let client = try PTYClient(
        process: process, size: try #require(TerminalSize(columns: 90, rows: 25)),
        render: { bytes in
            output.append(bytes)
            // A Ghostty write can be outstanding when Review resizes the pane and the client exits.
            if output == Data("ready".utf8) { try await waitUntil { !process.isRunning } }
        },
        completion: { exit = $0 })
    defer { client.detach() }
    try await waitUntil { output == Data("ready".utf8) }
    client.resize(to: try #require(TerminalSize(columns: 44, rows: 32)))
    client.send(Data("finish\r".utf8))
    try await waitUntil { exit != nil }
    let result = try #require(exit)
    #expect(try result.get() == 0)
    #expect(String(decoding: output, as: UTF8.self).replacingOccurrences(of: "\r", with: "") == "ready32 44\ndone")
}

@Test @MainActor
func largePasteSurvivesPartialWritesAndSlowRendering() async throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", "stty raw -echo; printf '>'; head -c 131072"]
    var output = Data()
    var exit: Result<Int32, Error>?
    let size = try #require(TerminalSize(columns: 80, rows: 24))
    let client = try PTYClient(
        process: process, size: size,
        render: { bytes in
            try await Task.sleep(for: .milliseconds(1))
            output.append(bytes)
        },
        completion: { exit = $0 })
    defer { client.detach() }
    try await waitUntil { !output.isEmpty }
    let paste = Data(String(repeating: "0123456789abcdef", count: 8192).utf8)
    client.send(paste)
    try await waitUntil { exit != nil }
    let result = try #require(exit)
    #expect(try result.get() == 0)
    #expect(output.dropFirst().elementsEqual(paste))
}

@Test(.enabled(if: PrivateTmux.available, "Requires tmux on PATH"))
@MainActor func nonzeroShellExitDoesNotLeaveAnAttachedDeadPane() async throws {
    let tmux = try PrivateTmux()
    defer { tmux.cleanup() }
    let session = try await tmux.startLegacy(.explore)
    let process = try await tmux.manager.attachment(to: session)
    var output = Data()
    var exit: Result<Int32, Error>?
    let client = try PTYClient(
        process: process, size: tmux.size,
        render: { output.append($0) }, completion: { exit = $0 })
    defer { client.detach() }
    try await waitUntil { !output.isEmpty }
    client.send(Data("printf 'live-%s\\n' shell\r".utf8))
    try await waitUntil { String(decoding: output, as: UTF8.self).contains("live-shell") }
    client.send(Data("exit 7\r".utf8))
    try await waitUntil { exit != nil }
    _ = try #require(exit).get()
    #expect(try await tmux.manager.discover().isEmpty)
}

@MainActor
func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<500 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(condition(), "Timed out waiting for the terminal")
}
