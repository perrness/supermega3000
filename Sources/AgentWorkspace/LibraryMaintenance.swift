import CryptoKit
import Darwin
import Foundation

struct LibraryMaintenance: Sendable {
    struct Selection: Equatable, Sendable {
        let project: LibraryCheckout
        let source: LibraryCheckout
        let client: Program
        var skipped: Set<String> = []
    }

    enum Action: Equatable, Sendable { case preview, apply, evaluate }

    struct Invocation: Equatable, Sendable {
        let directory: String
        let executable: String
        let arguments: [String]
        let environment: [String: String]

        fileprivate static func directoryCommand(_ directory: String) -> String { "cd " + quote(directory) + " && " }

        var terminal: String {
            let settings = environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            return Self.directoryCommand(directory) + "/usr/bin/env -i "
                + (settings + [executable] + arguments).map(Self.quote).joined(separator: " ")
        }

        fileprivate static func quote(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
    }

    struct Result: Equatable, Sendable {
        let status: Int32
        let lines: [String]
        let recognized: Bool
        var cleanPreview: Bool { status == 0 && recognized }
    }

    struct Preview: Equatable, Sendable {
        fileprivate let selection: Selection
        fileprivate let invocation: Invocation
        fileprivate let fingerprint: SHA256.Digest
        let result: Result
    }

    private static let execution = NSLock()
    private static let previewFooter = "Preview only. Run with --apply to make these changes."
    private static let planPrefixes = [
        "Skip bundled skill  ", "Already copied  ", "Already linked  ", "Link  ", "Copy  ", "Migrate  ", "Retire  ",
    ]
    private static let conflictPrefixes = ["Conflict  ", "Need write and search access  "]

    let profiles: LibraryProfileStore
    let catalog: LibraryCatalog
    let environment: [String: String]

    init(
        profiles: LibraryProfileStore, home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = TerminalLaunch.appEnvironment()
    ) {
        self.profiles = profiles
        self.catalog = LibraryCatalog(home: home, environment: environment)
        self.environment = environment
    }

    func executable(_ name: String) -> String? {
        TerminalLaunch.find(name, in: environment["PATH"] ?? "")
    }

    func invocation(_ action: Action, _ selection: Selection) throws -> Invocation {
        // Apple's system stub can precede a complete Python installation on Finder's PATH.
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let preferred = path.filter { $0 != "/usr/bin" } + path.filter { $0 == "/usr/bin" }
        guard let python = TerminalLaunch.find("python3", in: preferred.joined(separator: ":")) else {
            throw LaunchError.missing("python3")
        }
        var env = ["HOME": catalog.home, "CODEX_HOME": catalog.codexHome, "COPILOT_HOME": catalog.copilotHome]
        env["PATH"] = (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }
            .joined(separator: ":")
        let arguments: [String]
        if action == .evaluate {
            arguments = ["-B", "-m", "unittest", "discover", "-s", "evals", "-v"]
        } else {
            guard let client = selection.client.executable else { throw WorkspaceError.stale }
            arguments =
                ["-B", "scripts/link.py", "--client", client]
                + selection.skipped.sorted().flatMap { ["--skip-skill", $0] }
                + (action == .apply ? ["--apply"] : [])
        }
        return Invocation(directory: selection.source.path, executable: python, arguments: arguments, environment: env)
    }

    func fallback(_ action: Action, _ selection: Selection) -> String {
        let prefix = Invocation.directoryCommand(selection.source.path)
        if action == .evaluate { return prefix + "python3 -B -m unittest discover -s evals -v" }
        let options =
            ["python3", "-B", "scripts/link.py", "--client", selection.client.executable ?? ""]
            + selection.skipped.sorted().flatMap { ["--skip-skill", $0] }
        return prefix + options.map(Invocation.quote).joined(separator: " ")
    }

    func preview(_ selection: Selection) throws -> Preview {
        try exclusively { try readPreview(selection, matching: nil) }
    }

    func apply(_ selection: Selection, preview: Preview) throws -> Result {
        try exclusively {
            guard preview.result.cleanPreview, preview.selection == selection else {
                throw WorkflowError("The installer preview changed. Review a fresh preview before applying.")
            }
            guard try readPreview(selection, matching: preview) == preview else {
                throw WorkflowError("The installer preview changed. Review a fresh preview before applying.")
            }
            let command = try invocation(.apply, selection)
            try verify(selection, action: .apply)
            guard try fingerprint(command) == preview.fingerprint,
                command.executable == preview.invocation.executable,
                command.environment == preview.invocation.environment
            else {
                throw WorkflowError("The installer inputs changed. Review a fresh preview before applying.")
            }
            try verify(selection, action: .apply)
            return try run(command, action: .apply)
        }
    }

    func evaluate(_ selection: Selection) throws -> Result {
        try exclusively {
            let command = try invocation(.evaluate, selection)
            try verify(selection, action: .evaluate)
            let before = try fingerprint(command)
            try verifyPython(command)
            try verify(selection, action: .evaluate)
            guard try fingerprint(command) == before else { throw WorkspaceError.stale }
            let result = try run(command, action: .evaluate)
            try verify(selection, action: .evaluate)
            guard try fingerprint(command) == before else {
                throw WorkflowError("The evaluation inputs changed during the run. Results are unverified.")
            }
            return result
        }
    }

    private func exclusively<T>(_ operation: () throws -> T) throws -> T {
        guard Self.execution.try() else { throw WorkflowError("Another Library maintenance command is running.") }
        defer { Self.execution.unlock() }
        try Task.checkCancellation()
        return try operation()
    }

    private func readPreview(_ selection: Selection, matching previous: Preview?) throws -> Preview {
        let command = try invocation(.preview, selection)
        try verify(selection, action: .preview)
        let before = try fingerprint(command)
        if let previous, command != previous.invocation || before != previous.fingerprint {
            throw WorkflowError("The installer inputs changed. Review a fresh preview before applying.")
        }
        try verifyPython(command)
        try verify(selection, action: .preview)
        guard try fingerprint(command) == before else { throw WorkspaceError.stale }
        let result = try run(command, action: .preview)
        try verify(selection, action: .preview)
        guard try fingerprint(command) == before else {
            throw WorkflowError("The skills checkout or Python changed during preview.")
        }
        return Preview(selection: selection, invocation: command, fingerprint: before, result: result)
    }

    private func verify(_ selection: Selection, action: Action) throws {
        guard try profiles.profile(for: selection.project)?.trustedSource == selection.source,
            LibraryCatalog.verifiesTrustedSource(selection.source)
        else {
            throw WorkflowError("Choose an available trusted skills checkout in Project Profile.")
        }
        if action != .evaluate {
            guard let client = selection.client.executable, executable(client) != nil else {
                throw LaunchError.missing(selection.client.executable ?? selection.client.title)
            }
            _ = try WorkflowDirectory.readFile(
                selection.source.path + "/scripts/link.py",
                name: "scripts/link.py", limit: 2 * 1024 * 1024)
        }
    }

    // Cover working files, including untracked imports and skill support files. Git history and
    // administrative data are not installer inputs. Bound both traversal and reads.
    private func fingerprint(_ command: Invocation) throws -> SHA256.Digest {
        let root = URL(fileURLWithPath: command.directory, isDirectory: true)
        var readError = false
        let error = WorkflowError("Cannot verify the trusted checkout files or Python executable.")
        guard
            let files = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: nil,
                errorHandler: { _, _ in
                    readError = true
                    return false
                })
        else { throw error }
        var entries: [String] = []
        for case let url as URL in files {
            try Task.checkCancellation()
            if url.path == command.directory + "/.git" {
                files.skipDescendants()
                continue
            }
            guard !url.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw error }
            guard entries.count < 4096 else {
                throw WorkflowError("The trusted checkout exceeds the verification limit.")
            }
            entries.append(url.path)
        }
        guard !readError, let python = try fileInfo(physicalPath(command.executable)) else { throw error }
        var hash = SHA256()
        hash.update(
            data: Data(
                "\(python.st_dev):\(python.st_ino):\(python.st_ctimespec.tv_sec):\(python.st_ctimespec.tv_nsec)\n".utf8)
        )
        var remaining = 24 * 1024 * 1024
        for path in entries.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            try Task.checkCancellation()
            guard let info = try fileInfo(path) else { throw error }
            let kind = info.st_mode & S_IFMT
            hash.update(data: Data("\(kind):\(path.utf8.count):\(path)\n".utf8))
            if kind == S_IFDIR { continue }
            guard kind == S_IFREG else { throw error }
            let data = try WorkflowDirectory.readFile(
                path, name: "checkout file", limit: min(remaining, 4 * 1024 * 1024))
            remaining -= data.count
            hash.update(data: Data("\(data.count):".utf8))
            hash.update(data: data)
        }
        return hash.finalize()
    }

    private func verifyPython(_ command: Invocation) throws {
        let probe = Invocation(
            directory: command.directory, executable: command.executable, arguments: ["--version"],
            environment: command.environment)
        let output = try capture(probe, timeout: 5, limit: 1024)
        let version = String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard output.status == 0, let match = version.wholeMatch(of: /Python ([0-9]+)\.([0-9]+)\.[0-9]+[a-z0-9]*/),
            let major = Int(match.1), let minor = Int(match.2), major > 3 || (major == 3 && minor >= 11)
        else {
            throw WorkflowError(
                "Library maintenance requires Python 3.11 or newer. Check the Python on the app’s PATH.")
        }
    }

    private func capture(
        _ command: Invocation, timeout: TimeInterval, limit: Int, cancellable: Bool = true
    ) throws -> CommandOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.currentDirectoryURL = URL(fileURLWithPath: command.directory, isDirectory: true)
        process.arguments = command.arguments
        process.environment = command.environment
        do {
            // A terminated installer may lose the chance to restore a staged role.
            // Cancel up to launch, then allow the write command to finish within its timeout.
            try Task.checkCancellation()
            return try CommandOutput(
                process, timeout: timeout, limit: limit,
                cancellation: cancellable ? { try Task.checkCancellation() } : nil)
        } catch CommandOutput.Failure.timeout {
            throw WorkflowError("The maintenance command timed out.")
        } catch CommandOutput.Failure.output {
            throw WorkflowError("The maintenance command exceeded the output limit.")
        }
    }

    private func run(_ command: Invocation, action: Action) throws -> Result {
        let output = try capture(
            command, timeout: action == .evaluate ? 120 : 30, limit: 128 * 1024,
            cancellable: action != .apply)
        let stdout = String(decoding: output.stdout, as: UTF8.self)
        let lines = stdout.split(separator: "\n").map(String.init)
        let plan = lines.filter { line in Self.planPrefixes.contains(where: line.hasPrefix) }
        let conflicts = lines.filter { line in Self.conflictPrefixes.contains(where: line.hasPrefix) }
        switch action {
        case .preview:
            let recognized =
                lines.last == Self.previewFooter && plan.count == lines.count - 1
                && output.stdout.last == 10 && String(data: output.stdout, encoding: .utf8) != nil
                && !stdout.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) && $0 != "\n" }
            return Result(
                status: output.status, lines: plan + conflicts,
                recognized: output.stderr.isEmpty && recognized)
        case .apply:
            let summary = lines.filter {
                $0.wholeMatch(of: /Created [0-9]+ links\. Roles: [0-9]+ copied, [0-9]+ migrated, [0-9]+ retired\./)
                    != nil
            }
            return Result(
                status: output.status, lines: plan + conflicts + summary,
                recognized: summary.count == 1 && output.stderr.isEmpty && conflicts.isEmpty)
        case .evaluate:
            let summary = String(decoding: output.stderr, as: UTF8.self).split(separator: "\n").map(String.init)
                .filter {
                    $0.wholeMatch(of: /Ran [0-9]+ tests? in [0-9.]+s|OK( \(skipped=[0-9]+\))?|FAILED \([a-z=0-9, ]+\)/)
                        != nil
                }
            let ranTests = summary.contains { $0.hasPrefix("Ran ") && !$0.hasPrefix("Ran 0 ") }
            let succeeded = summary.last.map { $0 == "OK" || $0.hasPrefix("OK (skipped=") } ?? false
            return Result(status: output.status, lines: summary, recognized: ranTests && succeeded)
        }
    }
}
