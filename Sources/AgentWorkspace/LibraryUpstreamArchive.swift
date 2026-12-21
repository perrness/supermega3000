import AgentWorkspaceUpdate
import Darwin
import Foundation

extension LibraryUpstream {
    static func reportData(_ url: URL) throws -> Data {
        guard url.pathExtension.lowercased() == "zip" else {
            return try read(url, limit: reportLimit, name: "upstream report")
        }
        try require(url.isFileURL && !url.pathComponents.contains(".."), "Choose a local report archive.")
        let archive = try WorkflowDirectory.readFile(url.path, name: "upstream report archive", limit: reportLimit)
        let temporary = FileManager.default.temporaryDirectory.appending(path: "upstream-report.XXXXXX")
        var template = Array(temporary.path.utf8CString)
        guard template.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress!) }) != nil,
            let directory = String(bytes: template.dropLast().map { UInt8(bitPattern: $0) }, encoding: .utf8)
        else {
            throw WorkflowError("Cannot create private scratch space for the report archive.")
        }
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let copy = URL(fileURLWithPath: directory).appending(path: "report.zip")
        try archive.write(to: copy, options: .withoutOverwriting)

        func unzip(_ arguments: [String], limit: Int) throws -> Data {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            process.currentDirectoryURL = copy.deletingLastPathComponent()
            process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
            process.arguments = arguments
            do {
                let result = try CommandOutput(
                    process, timeout: 5, limit: limit,
                    cancellation: { try Task.checkCancellation() })
                try require(result.status == 0 && result.stderr.isEmpty, "Cannot read the upstream report archive.")
                return result.stdout
            } catch CommandOutput.Failure.output {
                throw WorkflowError("The upstream archive listing or report exceeds its size limit.")
            } catch CommandOutput.Failure.timeout {
                throw WorkflowError("The upstream archive read timed out.")
            }
        }

        let listing = try unzip(["-Z", "-1", copy.path], limit: 1024)
        let names = String(decoding: listing, as: UTF8.self).split(separator: "\n").map(String.init)
        try require(
            names.sorted() == ["report.json"] || names.sorted() == ["report.json", "summary.md"],
            "Expected report.json and optional summary.md at the archive root.")
        let details = try unzip(["-Z", "-l", copy.path], limit: 4096)
        let rows = String(decoding: details, as: UTF8.self).split(separator: "\n")
        try require(
            names.allSatisfy { name in
                rows.contains { $0.hasPrefix("-") && $0.hasSuffix(" " + name) }
            }, "Archive entries must be regular files.")
        return try unzip(["-p", copy.path, "report.json"], limit: reportLimit)
    }
}
