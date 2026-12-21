import Foundation
import Testing

@testable import AgentWorkspace

struct BundleResourceTests {
    private let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    @Test func manifestCopiesEveryAppResourceAndBundleContainsIt() throws {
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: scratch) }

        let source = repository.appendingPathComponent("Sources/AgentWorkspace/Resources")
        let entries = try files.contentsOfDirectory(atPath: source.path).filter { $0 != ".DS_Store" }
        let result = try command("/usr/bin/env", ["swift", "package", "--scratch-path", scratch.path, "dump-package"])
        try #require(result.status == 0, "\(String(decoding: result.stderr, as: UTF8.self))")

        let manifest = try #require(try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
        let targets = try #require(manifest["targets"] as? [[String: Any]])
        let target = try #require(targets.first { $0["name"] as? String == "AgentWorkspace" })
        let resources = try #require(target["resources"] as? [[String: Any]])
        let copyPaths = resources.compactMap { resource -> String? in
            guard let rule = resource["rule"] as? [String: Any], rule["copy"] != nil else { return nil }
            return resource["path"] as? String
        }
        #expect(copyPaths.sorted() == entries.map { "Resources/\($0)" }.sorted())

        let bundled = try #require(Assets.bundle.resourceURL)
        let paths = try files.subpathsOfDirectory(atPath: source.path)
        for path in paths where path.split(separator: "/").last != ".DS_Store" {
            let original = source.appendingPathComponent(path)
            let copied = bundled.appendingPathComponent(path)
            var isDirectory: ObjCBool = false
            try #require(files.fileExists(atPath: original.path, isDirectory: &isDirectory), "\(path)")
            if isDirectory.boolValue {
                var copiedIsDirectory: ObjCBool = false
                #expect(
                    files.fileExists(atPath: copied.path, isDirectory: &copiedIsDirectory)
                        && copiedIsDirectory.boolValue,
                    "\(path)")
            } else {
                #expect(files.contentsEqual(atPath: original.path, andPath: copied.path), "\(path)")
            }
        }
    }

    @Test func resourceSyncRequiresGhosttyAndRemovesStaleResources() throws {
        let files = FileManager.default
        let fixture = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let contents = fixture.appendingPathComponent("Fixture.app/Contents")
        let resources = contents.appendingPathComponent("Resources")
        try files.createDirectory(at: resources, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: fixture) }

        let stale = resources.appendingPathComponent("Stale.bundle/old.txt")
        try files.createDirectory(at: stale.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: stale)
        let outsideResources = contents.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: outsideResources)

        let bin = fixture.appendingPathComponent("build")
        let arguments = ["Support/copy-resources.sh", bin.path, contents.path]
        let missing = try command("/bin/bash", arguments)
        #expect(missing.status != 0)
        #expect(files.fileExists(atPath: stale.path))

        let ghostty = bin.appendingPathComponent("GhosttyKit_GhosttyTerminal.bundle")
        try files.createDirectory(at: ghostty, withIntermediateDirectories: true)
        let marker = Data("Ghostty".utf8)
        try marker.write(to: ghostty.appendingPathComponent("marker.txt"))

        let copied = try command("/bin/bash", arguments)
        try #require(copied.status == 0, "\(String(decoding: copied.stderr, as: UTF8.self))")
        #expect(!files.fileExists(atPath: stale.deletingLastPathComponent().path))
        #expect(files.fileExists(atPath: outsideResources.path))
        #expect(
            try Data(
                contentsOf: resources.appendingPathComponent(
                    "GhosttyKit_GhosttyTerminal.bundle/marker.txt")) == marker)
        #expect(files.fileExists(atPath: resources.appendingPathComponent("Shell/zsh/.zshenv").path))

        let redirected = fixture.appendingPathComponent("RedirectedResources")
        try files.moveItem(at: resources, to: redirected)
        let sentinel = redirected.appendingPathComponent("sentinel.txt")
        try marker.write(to: sentinel)
        try files.createSymbolicLink(at: resources, withDestinationURL: redirected)

        let symlink = try command("/bin/bash", arguments)
        #expect(symlink.status != 0)
        #expect(try Data(contentsOf: sentinel) == marker)
    }

    private func command(_ executable: String, _ arguments: [String]) throws -> CommandOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = repository
        return try CommandOutput(process, timeout: 30, limit: 1024 * 1024)
    }
}
