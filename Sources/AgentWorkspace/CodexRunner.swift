import Darwin
import Foundation

struct CodexRunner: AgentRunning {
    static let timeoutLimit: TimeInterval = 24 * 60 * 60
    static let payloadLimit = 256 * 1024
    static let supportingLimit = 4
    // Codex 0.180.0 starts these by name outside its sandbox. The npm version needs node, every run uses git, and a
    // shell captures the user's setup with the rest.
    static let tools = ["node", "git", "zsh", "bash", "sh", "awk", "env", "sed", "tr", "wc"]

    var environment = TerminalLaunch.appEnvironment()
    // How long to wait for the session record that shows the settings in use.
    var settingsWait = DispatchTimeInterval.seconds(2)
    // How long an agent has to exit after SIGTERM. Codex uses this time to stop its own commands.
    var grace = DispatchTimeInterval.seconds(2)
    var processLimit = 1024

    func run(
        _ request: AgentRunRequest, onEvent: @escaping @Sendable (AgentRunEvent) -> Void
    ) async -> AgentRunResult {
        let cancellation = VerificationCancellation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let run = CodexRun(request, runner: self, cancellation: cancellation, onEvent: onEvent)
                    continuation.resume(returning: run.perform())
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    // Everything else is withheld, including API keys. Tool commands inherit this environment too.
    static func childEnvironment(
        _ inherited: [String: String], directory: String, codexHome: String, temporaryFolder: String,
        avoiding folders: Set<DirectoryID>
    ) -> [String: String] {
        let allowed: Set<String> = [
            "HOME", "USER", "LOGNAME", "SHELL", "LANG",
            "CODEX_CA_CERTIFICATE", "SSL_CERT_FILE", "SSL_CERT_DIR", "NODE_EXTRA_CA_CERTS",
            "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "all_proxy", "no_proxy",
        ]
        var environment = inherited.filter { allowed.contains($0.key) || $0.key.hasPrefix("LC_") }
        environment["PATH"] = toolPath(inherited["PATH"], avoiding: folders)
        environment["CODEX_HOME"] = codexHome
        environment["PWD"] = directory
        environment["TMPDIR"] = temporaryFolder
        return environment
    }

    // Codex runs outside the sandbox, so agents must not be able to choose it. Missing folders are left out too,
    // since an agent could create one.
    static func toolPath(_ path: String?, avoiding folders: Set<DirectoryID>) -> String {
        (path ?? "/usr/bin:/bin").split(separator: ":").compactMap { resolve(String($0), avoiding: folders) }
            .joined(separator: ":")
    }

    // Follows a path one link at a time and returns where it ends. Returns nil if any step on the way is in one of
    // the folders, because whoever can write there could send the path elsewhere later. Every way into a folder
    // visits the folder itself, and its identity is the same however it is spelled.
    static func resolve(_ path: String, avoiding folders: Set<DirectoryID>) -> String? {
        func names(_ path: String) -> [String] { path.utf8.split(separator: 47).map { String(Substring($0)) } }
        guard path.utf8.first == 47 else { return nil }
        var resolved: [String] = []
        var remaining = Array(names(path).reversed())
        var links = 0
        while let name = remaining.popLast() {
            if name == "." { continue }
            if name == ".." {
                _ = resolved.popLast()
                continue
            }
            let step = "/" + (resolved + [name]).joined(separator: "/")
            guard let info = try? fileInfo(step), !folders.contains(DirectoryID(stat: info)) else { return nil }
            guard info.st_mode & S_IFMT == S_IFLNK else {
                resolved.append(name)
                continue
            }
            links += 1
            guard links <= Int(MAXSYMLINKS),
                let target = try? FileManager.default.destinationOfSymbolicLink(atPath: step)
            else { return nil }
            if target.utf8.first == 47 { resolved = [] }
            remaining += names(target).reversed()
        }
        return "/" + resolved.joined(separator: "/")
    }

    // Adds the captured skills to the prompt. Codex never loads the installed copies.
    static func prompt(_ request: AgentRunRequest) throws -> String {
        let folder = try request.output.path + "/" + AgentRunOutput.skillsFolder
        var text = ""
        if let skill = request.skill {
            let marker = "SKILL \(skill.sha256)"
            text += "Follow the \(skill.name) skill below. It is a fixed copy supplied with this request.\n"
            if skill.files.count > 1 {
                text +=
                    "Its supporting files are in \(folder)/\(skill.name). Resolve the skill’s relative paths there. "
                    + "They aren’t executable, so pass a script to its interpreter.\n"
            }
            text += "\n----- BEGIN \(marker) -----\n\(skill.instructions)\n----- END \(marker) -----\n\n"
        }
        if !request.supporting.isEmpty {
            text +=
                "Fixed copies of these skills are supplied with this request. If the request or another skill refers "
                + "to one, read the copy in its folder. Do not use an installed version.\n"
            text += request.supporting.map { "\($0.name): \(folder)/\($0.name)\n" }.joined() + "\n"
        }
        return text + request.prompt
    }

    // Finds the names Codex would load as installed skills. It matches bytes the same way Codex 0.180.0 does.
    static func skillMentions(in prompt: String) throws -> [String] {
        let bytes = Array(prompt.utf8)
        func isName(_ byte: UInt8) -> Bool {
            switch byte {
            case 48...58, 65...90, 95, 97...122, 45: true
            default: false
            }
        }
        var names: Set<String> = []
        var index = 0
        while index < bytes.count {
            index += 1
            guard bytes[index - 1] == UInt8(ascii: "$") else { continue }
            let name = bytes[index...].prefix(while: isName)
            guard !name.isEmpty else { continue }
            if index > 1, bytes[index - 2] == UInt8(ascii: "["), bytes[name.endIndex...].first == UInt8(ascii: "]") {
                let rest = bytes[(name.endIndex + 1)...].drop { [9, 10, 12, 13, 32].contains($0) }
                // A link loads its file directly, which disabling the name wouldn't prevent.
                guard rest.first != UInt8(ascii: "(") else {
                    throw WorkflowError("Remove the skill link for $\(String(decoding: name, as: UTF8.self)).")
                }
            }
            names.insert(String(decoding: name, as: UTF8.self))
            index = name.endIndex
        }
        guard names.count <= 256 else { throw WorkflowError("The prompt mentions more than 256 $names.") }
        return names.sorted()
    }

    // Version managers such as mise choose a tool by the name it was started with, not by its resolved path.
    static func commandLine(_ arguments: [String]) -> [String] { ["codex"] + arguments }

    static func arguments(
        _ request: AgentRunRequest, disabledSkills: [String], writableRoots: [String], schema: String?, payload: String
    ) -> [String] {
        var arguments = [
            "exec", "--json", "--strict-config", "--ignore-user-config", "--ignore-rules",
            "--disable", "apps", "--disable", "plugins", "--disable", "hooks", "--disable", "goals",
            "--no-subagents", "--no-read-memories", "--web-search", "disabled",
            "--sandbox", request.access.rawValue, "--model", request.model, "--effort", request.effort,
        ]
        var settings = [
            #"approval_policy="never""#, "shell_environment_policy.ignore_default_excludes=false",
            "skills.include_instructions=false",
            "developer_instructions=" + TOMLString.encode(request.role.instructions),
        ]
        if !disabledSkills.isEmpty {
            let entries = disabledSkills.map { "{name=\(TOMLString.encode($0)),enabled=false}" }
            settings.append("skills.config=[\(entries.joined(separator: ","))]")
        }
        if request.access == .workspaceWrite {
            let roots = writableRoots.map(TOMLString.encode).joined(separator: ",")
            settings += [
                "sandbox_workspace_write.network_access=false",
                "sandbox_workspace_write.writable_roots=[\(roots)]",
                "sandbox_workspace_write.exclude_slash_tmp=true",
                "sandbox_workspace_write.exclude_tmpdir_env_var=true",
            ]
        }
        arguments += settings.flatMap { ["-c", $0] }
        if let schema { arguments += ["--output-schema", schema] }
        return arguments + ["-o", payload, "-"]
    }
}

// The state of one run. Everything happens on the thread that calls perform().
private final class CodexRun {
    private struct Halt: Error {
        let outcome: AgentRunResult.Outcome
        init(_ kind: AgentRunResult.Failure.Kind, _ message: String) {
            outcome = .failed(failure: .init(kind: kind, message: message))
        }
    }

    private let request: AgentRunRequest
    private let runner: CodexRunner
    private let cancellation: VerificationCancellation
    private let onEvent: (AgentRunEvent) -> Void

    private var redactor = AgentRunRedactor()
    private var recorder: AgentRunRecorder
    private var files: AgentRunFiles?
    private var errors = AgentRunErrorTail()

    // The first cause wins, so later symptoms of stopping can't replace it.
    private var outcome: AgentRunResult.Outcome?
    private var stopRequested = false
    private var processStarted = false
    private var startedAt = Date()
    private var exitCode: Int32?
    private var cleanup = AgentRunResult.Cleanup.notStarted
    private var gaps: [String] = []

    private var prompt = ""
    private var disabledSkills: [String] = []
    private var codexHome = ""
    private var settings: CodexSettings?
    private var session: String?
    private var sessionReader: CodexSessionReader?
    private var settingsConfirmed = false
    private var settingsDeadline: DispatchTime?
    private var settingsCheckTime = DispatchTime.now()
    private var turnCompleted = false
    private var endedMidEvent = false
    private var lastMessage: String?
    private var lastError: String?

    init(
        _ request: AgentRunRequest, runner: CodexRunner, cancellation: VerificationCancellation,
        onEvent: @escaping (AgentRunEvent) -> Void
    ) {
        self.request = request
        self.runner = runner
        self.cancellation = cancellation
        self.onEvent = onEvent
        recorder = AgentRunRecorder(id: request.id, redactor: redactor)
    }

    func perform() -> AgentRunResult {
        var reservation: CheckoutReservation?
        var temporaryFolder: String?
        attempt {
            try validate()
            guard let acquired = try reserve() else {
                throw Halt(.checkoutBusy, CheckoutReservation.busy.localizedDescription)
            }
            reservation = acquired
            let folder = try makeTemporaryFolder()
            temporaryFolder = folder
            try execute(temporaryFolder: folder)
        }
        if case .unproven = cleanup {
            // A process may still be using the checkout and temporary folder. Keep both until the app exits.
        } else {
            if let temporaryFolder, (try? FileManager.default.removeItem(atPath: temporaryFolder)) == nil {
                record(.notice(message: "Could not remove the run’s temporary folder."))
            }
            reservation?.release()
        }
        return result()
    }

    private func attempt(_ body: () throws -> Void) {
        do { try body() } catch {
            // Cancelling can also surface as a failed check or launch.
            if cancellation.requested, !processStarted { settle(.cancelled) }
            if let halt = error as? Halt { settle(halt.outcome) }
            settle(.failed(failure: .init(kind: .launch, message: error.localizedDescription)))
        }
    }

    // MARK: Before launch

    private func validate() throws {
        guard request.id.stage.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,63}/) != nil else {
            throw Halt(.invalidRequest, "Use up to 64 letters, digits, dots, dashes or underscores for the stage ID.")
        }
        guard request.timeout.isFinite, request.timeout > 0, request.timeout <= CodexRunner.timeoutLimit else {
            throw Halt(.invalidRequest, "Choose a timeout of up to 24 hours.")
        }
        guard !request.prompt.isEmpty, request.prompt.utf8.count <= WorkflowText.promptLimit else {
            throw Halt(.invalidRequest, "Enter a prompt of up to \(WorkflowText.promptLimit / 1024) KiB.")
        }
        let skills = (request.skill.map { [$0] } ?? []) + request.supporting
        guard request.supporting.count <= CodexRunner.supportingLimit else {
            throw Halt(.invalidRequest, "Choose up to \(CodexRunner.supportingLimit) supporting skills.")
        }
        // Each name becomes a folder, and the disk may not distinguish case.
        guard skills.allSatisfy({ $0.name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,63}/) != nil }),
            Set(skills.map { $0.name.lowercased() }).count == skills.count
        else {
            throw Halt(
                .invalidRequest,
                "Give each skill its own name of up to 64 letters, digits, dots, dashes or underscores.")
        }
        do {
            prompt = try CodexRunner.prompt(request)
            disabledSkills = try CodexRunner.skillMentions(in: prompt)
        } catch { throw Halt(.invalidRequest, error.localizedDescription) }
        guard request.provider == .codex else {
            throw Halt(.unsupported, "\(request.provider.rawValue) can’t run managed agents.")
        }
        guard !["ultra", "persistent"].contains(request.effort) else {
            throw Halt(.unsupported, "Managed runs don’t support \(request.effort) effort.")
        }
        guard LibraryCatalog.verifies(request.checkout) else {
            throw Halt(.invalidRequest, WorkspaceError.stale.localizedDescription)
        }
        let home = LibraryCatalog(
            home: runner.environment["HOME"] ?? NSHomeDirectory(), environment: runner.environment
        ).codexHome
        guard let physicalHome = try? physicalPath(home), let storage = try? request.store.root else {
            throw Halt(.invalidRequest, "Could not find the Codex home folder or the app’s storage.")
        }
        codexHome = physicalHome
        let checkout = request.checkout.path
        // Older managed worktrees sit elsewhere in the app's storage and are fine to use.
        for folder in [codexHome, storage + "/" + AgentRunOutput.folder]
        where containsPath(checkout, folder) || containsPath(folder, checkout) {
            throw Halt(.invalidRequest, "The checkout overlaps Codex or app storage. Choose another checkout.")
        }
    }

    private func reserve() throws -> CheckoutReservation? {
        do {
            return try CheckoutReservation.acquire(request.checkout.path, identity: request.checkout.directory)
        } catch {
            throw Halt(.invalidRequest, error.localizedDescription)
        }
    }

    // Uses the user's private temporary folder. /tmp is shared and stays closed to the sandbox.
    private func makeTemporaryFolder() throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0,
            let parent = try? physicalPath(buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) })
        else { throw Halt(.launch, "Could not find the user’s temporary folder.") }
        var template = Array((parent + "/supermega3000-run.XXXXXX").utf8CString)
        let folder = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress!).map { String(cString: $0) } }
        guard let folder else { throw Halt(.launch, "Could not create a private temporary folder.") }
        return folder
    }

    private func execute(temporaryFolder: String) throws {
        let environment = CodexRunner.childEnvironment(
            runner.environment, directory: request.checkout.path, codexHome: codexHome,
            temporaryFolder: temporaryFolder, avoiding: try agentFolders())
        redactor = AgentRunRedactor(environment: environment)
        recorder = AgentRunRecorder(id: request.id, redactor: redactor)

        let files: AgentRunFiles
        do { files = try request.output.create() } catch {
            throw Halt(.invalidRequest, error.localizedDescription)
        }
        self.files = files
        try files.save(request, as: .request)
        try files.save(Data(prompt.utf8), as: .prompt)
        if let skill = request.skill { try files.save(skill, isMain: true) }
        for skill in request.supporting { try files.save(skill, isMain: false) }
        if let schema = request.outputSchema { try files.save(schema, as: .schema) }
        // Codex keeps the private mode of a file that already exists.
        try files.save(Data(), as: .payload)
        let writableRoots = request.access == .workspaceWrite ? [temporaryFolder, try files.createEvidence()] : []

        guard let executable = try tool("codex", environment) else {
            throw Halt(.missingExecutable, LaunchError.missing("codex").localizedDescription)
        }
        for name in CodexRunner.tools { _ = try tool(name, environment) }
        let version = try supportedVersion(executable, environment)
        try checkModel(executable, environment)
        let settings = CodexSettings(
            directory: request.checkout.path, model: request.model, effort: request.effort, access: request.access,
            writableRoots: writableRoots)
        self.settings = settings
        record(
            .prepared(
                configuration: .init(
                    executable: executable, version: version, directory: request.checkout.path, model: request.model,
                    effort: request.effort, access: request.access)))

        let arguments = CodexRunner.arguments(
            request, disabledSkills: disabledSkills, writableRoots: writableRoots,
            schema: request.outputSchema.map { _ in files.path(.schema) }, payload: files.path(.payload))
        try launch(executable, arguments: arguments, environment: environment, files: files)
    }

    // Folders this or an earlier agent could write.
    private func agentFolders() throws -> Set<DirectoryID> {
        let runs = try fileInfo(request.store.root + "/" + AgentRunOutput.folder).map(DirectoryID.init(stat:))
        return Set([request.checkout.directory, runs].compactMap { $0 })
    }

    // Codex runs by the path returned here, so changing a link later can't replace it.
    private func tool(_ name: String, _ environment: [String: String]) throws -> String? {
        guard let found = TerminalLaunch.find(name, in: environment["PATH"] ?? "") else { return nil }
        guard let path = CodexRunner.resolve(found, avoiding: try agentFolders()) else {
            throw Halt(
                .invalidRequest,
                "The \(name) command is reached through the checkout or an earlier run’s files, where an agent could "
                    + "change it. It would run outside the sandbox. Install \(name) elsewhere or choose another checkout."
            )
        }
        return path
    }

    private func supportedVersion(_ executable: String, _ environment: [String: String]) throws -> String {
        let output = String(decoding: try probe(executable, ["--version"], environment), as: UTF8.self)
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = text.wholeMatch(of: /codex-cli (([0-9]{1,6})\.([0-9]{1,6})\.([0-9]{1,6})(-\S+)?)/),
            let major = Int(match.2), let minor = Int(match.3)
        else { throw Halt(.unsupported, "Could not read the Codex version.") }
        // 0.180.0 introduced the options and session records this runner depends on.
        let supported = (major, minor) > (0, 180) || ((major, minor) == (0, 180) && (match.4 != "0" || match.5 == nil))
        guard supported else { throw Halt(.unsupported, "Update Codex to 0.180.0 or later. Found \(match.1).") }
        return String(match.1)
    }

    // Codex accepts unknown models and efforts without an error.
    private func checkModel(_ executable: String, _ environment: [String: String]) throws {
        let output = try probe(executable, ["debug", "models", "--bundled"], environment)
        guard let catalog = (try? JSONSerialization.jsonObject(with: output)) as? [String: Any],
            let models = catalog["models"] as? [[String: Any]]
        else { throw Halt(.unsupported, "Could not read the models Codex supports.") }
        guard let model = models.first(where: { $0["slug"] as? String == request.model }) else {
            throw Halt(.unsupported, "The installed Codex doesn’t list the model \(request.model).")
        }
        let levels = model["supported_reasoning_levels"] as? [[String: Any]] ?? []
        guard levels.contains(where: { $0["effort"] as? String == request.effort }) else {
            throw Halt(.unsupported, "\(request.model) doesn’t support \(request.effort) effort.")
        }
    }

    // Runs outside the checkout and stops with the run.
    private func probe(
        _ executable: String, _ arguments: [String], _ environment: [String: String]
    ) throws -> Data {
        let limit = 8 * 1024 * 1024
        let directory = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw Halt(.launch, "Could not open a working folder.") }
        defer { close(directory) }
        let process = OwnedProcess(
            executable: executable, argv: CodexRunner.commandLine(arguments), environment: environment,
            directory: directory,
            deadline: .now() + .seconds(15), grace: .milliseconds(350))
        var output = Data()
        var errors = AgentRunErrorTail()
        let completion = try process.run(
            stop: { self.cancellation.requested || output.count > limit },
            output: { output.append(contentsOf: $0) }, errors: { errors.append($0) })
        guard completion.status == .exited(0), completion.stop == nil, completion.readProblem == nil else {
            let reason = completion.stop == .deadline ? "It timed out." : errors.lastLine(redactor: redactor) ?? ""
            throw Halt(.unsupported, "codex \(arguments[0]) failed. \(reason)")
        }
        return output
    }

    // MARK: While running

    private func launch(
        _ executable: String, arguments: [String], environment: [String: String], files: AgentRunFiles
    ) throws {
        let directory = open(request.checkout.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard directory >= 0 else { throw Halt(.invalidRequest, WorkspaceError.stale.localizedDescription) }
        defer { close(directory) }
        guard try DirectoryID(descriptor: directory) == request.checkout.directory else {
            throw Halt(.invalidRequest, WorkspaceError.stale.localizedDescription)
        }
        let input = open(files.path(.prompt), O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard input >= 0 else { throw Halt(.launch, "Could not open the saved prompt.") }
        defer { close(input) }

        let process = OwnedProcess(
            executable: executable, argv: CodexRunner.commandLine(arguments), environment: environment,
            directory: directory,
            input: input, deadline: .now() + request.timeout, grace: runner.grace, processLimit: runner.processLimit)
        var lines = AgentRunLines()
        let completion = try process.run(
            stop: { self.shouldStop() },
            launched: { pid, date in
                self.processStarted = true
                self.startedAt = date
                self.record(.launched(pid: pid, startedAt: date))
            },
            stopping: { self.stopping($0) },
            output: { lines.append($0) { self.receive($0) } },
            errors: { self.errors.append($0) })
        lines.finish { line in
            // A crash can cut off the last event. How Codex exited explains more than the cut does.
            if case .complete(let data) = line, CodexEvent(data) == nil { endedMidEvent = true } else { receive(line) }
        }
        cleanup = completion.cleanupProblem.map { .unproven(reason: $0) } ?? .complete
        settle(try finished(completion, files: files))
    }

    private func shouldStop() -> Bool {
        if cancellation.requested {
            settle(.cancelled)
            return true
        }
        if let settingsDeadline, !settingsConfirmed, !stopRequested, .now() >= settingsCheckTime {
            let expired = DispatchTime.now() >= settingsDeadline
            checkSettings(final: false)
            if expired, !settingsConfirmed {
                halt(.settingsUnconfirmed, "Codex didn’t record the settings it is using.")
            }
            settingsCheckTime = .now() + .milliseconds(100)
        }
        return stopRequested
    }

    private func stopping(_ stop: OwnedProcess.Stop) {
        if stop == .deadline { settle(.timedOut) }
        let reason =
            switch outcome {
            case .cancelled: "Cancelled."
            case .timedOut: "The run reached its time limit."
            case .failed(let failure): failure.message
            case .finished, nil: "Stopped."
            }
        record(.stopping(reason: reason))
    }

    private func receive(_ line: AgentRunLines.Line) {
        guard case .complete(let data) = line else {
            if case .oversized(let bytes) = line { gap("Skipped an event of \(bytes) bytes.") }
            return
        }
        guard let event = CodexEvent(data) else {
            fail(.stream, "Codex sent an event that couldn’t be read.")
            return
        }
        switch event {
        case .threadStarted(let id):
            guard session == nil, UUID(uuidString: id) != nil, let settings else {
                fail(.stream, "Codex reported an unexpected session.")
                return
            }
            session = id
            sessionReader = CodexSessionReader(
                codexHome: codexHome, session: id, started: startedAt, settings: settings)
            record(.session(id: id), from: .providerStream)
        case .turnStarted:
            turnCompleted = false
            record(.turnStarted, from: .providerStream)
            settingsDeadline = settingsDeadline ?? .now() + runner.settingsWait
        case .turnCompleted:
            turnCompleted = true
            record(.turnEnded(problem: nil), from: .providerStream)
        case .turnFailed(let message):
            record(.turnEnded(problem: message), from: .providerStream)
            fail(.provider, message)
        case .error(let message):
            lastError = message
            record(.notice(message: message), from: .providerStream)
        case .activity(let activity):
            if activity.kind == .message, let text = activity.text { lastMessage = text }
            record(.activity(activity: activity), from: .providerStream)
        case .notice(let message): record(.notice(message: message), from: .providerStream)
        case .gap(let reason): gap(reason, from: .providerStream)
        case .rerouted(let message):
            record(.notice(message: message), from: .providerStream)
            halt(.modelRerouted, message)
        case .unrecognized(let type): record(.unrecognized(type: type), from: .providerStream)
        }
    }

    private func checkSettings(final: Bool) {
        switch sessionReader?.check(final: final) {
        case .confirmed:
            if !settingsConfirmed { record(.settingsConfirmed, from: .providerRecord) }
            settingsConfirmed = true
        case .mismatch(let setting):
            settingsConfirmed = false
            halt(.settingsMismatch, "Codex ran with a different \(setting) than requested.")
        case .unreadable:
            settingsConfirmed = false
            halt(.settingsUnconfirmed, "Codex’s session record couldn’t be read.")
        case .pending, nil:
            if final { settingsConfirmed = false }
        }
    }

    // MARK: Results

    // Reads the payload only after every owned process is gone, so nothing can still be writing it.
    private func finished(
        _ completion: OwnedProcess.Completion, files: AgentRunFiles
    ) throws -> AgentRunResult.Outcome {
        if case .exited(let code) = completion.status { exitCode = code }
        if let outcome { return outcome }
        if case .unproven(let reason) = cleanup {
            throw Halt(.output, "The result wasn’t read because the agent may still be running. " + reason)
        }
        let detail = lastError ?? errors.lastLine(redactor: redactor) ?? ""
        switch completion.status {
        case .exited(0): break
        case .exited(let code): throw Halt(.exit, "Codex exited with code \(code). \(detail)")
        case .signalled(let signal): throw Halt(.exit, "Codex was terminated by signal \(signal). \(detail)")
        case .unavailable(let problem): throw Halt(.exit, problem)
        }
        if let problem = completion.readProblem { throw Halt(.stream, problem) }
        guard !endedMidEvent else { throw Halt(.stream, "Codex’s last event was incomplete.") }
        guard turnCompleted else { throw Halt(.stream, "Codex exited without completing its turn.") }
        checkSettings(final: true)
        if let outcome { return outcome }
        guard settingsConfirmed else {
            throw Halt(.settingsUnconfirmed, "Codex didn’t record the settings it used.")
        }

        let payload: Data?
        do {
            payload = try files.directory.read(
                AgentRunOutput.File.payload.rawValue, limit: CodexRunner.payloadLimit)
        } catch { throw Halt(.output, error.localizedDescription) }
        guard let payload, !payload.isEmpty else { throw Halt(.output, "Codex returned an empty result.") }
        return .finished(payload: .init(payload))
    }

    private func result() -> AgentRunResult {
        if recorder.dropped > 0 { gaps.append("\(recorder.dropped) events didn’t fit in the saved log.") }
        if let files {
            let errors = errors.text(redactor: redactor)
            if errors.droppedBytes > 0 {
                gaps.append("The first \(errors.droppedBytes) bytes of stderr weren’t saved.")
            }
            save(.events) { try files.save(recorder.log, as: .events) }
            save(.errors) { try files.save(Data(errors.text.utf8), as: .errors) }
        }
        var outcome = outcome ?? .failed(failure: .init(kind: .launch, message: "The run didn’t start."))
        if case .failed(let failure) = outcome {
            outcome = .failed(failure: .init(kind: failure.kind, message: redactor.excerpt(failure.message)))
        }
        var result = AgentRunResult(
            id: request.id, outcome: outcome, processStarted: processStarted, exitCode: exitCode,
            session: session.map(redactor.excerpt), cleanup: cleanup, gaps: gaps.map(redactor.excerpt),
            lastMessage: lastMessage.map(redactor.excerpt))
        guard let files else { return result }
        result.artifacts = AgentRunOutput.File.allCases.map(files.path)
            .filter { FileManager.default.fileExists(atPath: $0) }
        let path = files.path(.result)
        result.artifacts.append(path)
        do { try files.save(result, as: .result) } catch {
            result.artifacts.removeLast()
            result.gaps.append("Could not save \(AgentRunOutput.File.result.rawValue).")
        }
        return result
    }

    private func save(_ file: AgentRunOutput.File, _ body: () throws -> Void) {
        do { try body() } catch { gaps.append("Could not save \(file.rawValue).") }
    }

    private func record(_ kind: AgentRunEvent.Kind, from source: AgentRunEvent.Source = .runner) {
        onEvent(recorder.record(kind, from: source))
    }

    private func gap(_ reason: String, from source: AgentRunEvent.Source = .runner) {
        gaps.append(reason)
        record(.gap(reason: reason), from: source)
    }

    private func settle(_ outcome: AgentRunResult.Outcome) {
        if self.outcome == nil { self.outcome = outcome }
    }

    private func fail(_ kind: AgentRunResult.Failure.Kind, _ message: String) {
        settle(.failed(failure: .init(kind: kind, message: message)))
    }

    private func halt(_ kind: AgentRunResult.Failure.Kind, _ message: String) {
        fail(kind, message)
        stopRequested = true
    }
}
