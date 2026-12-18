import CryptoKit
import Foundation

struct WorkspaceTask: Hashable, Identifiable, Codable, Sendable {
    let id: String

    static let explore = WorkspaceTask(id: "LOCAL-01")
    static let investigate = WorkspaceTask(id: "LOCAL-02")
    static let change = WorkspaceTask(id: "LOCAL-03")
    static let local = [explore, investigate, change]

    private init(id: String) { self.id = id }

    init(cloudID: UUID, issueID: UInt64) {
        let identity = "\(cloudID.uuidString.lowercased()):\(issueID)"
        id = "jira-v1-" + Self.digest(identity)
    }

    init(github repository: GitHubRepository, number: UInt64) {
        id = "github-v1-" + Self.digest("\(repository.slug.lowercased()):\(number)")
    }

    init(repository: LocalRepository) {
        let directories = [repository.directory, repository.gitDirectory].map {
            "\($0.device):\($0.inode):\($0.created):\($0.nanoseconds)"
        }
        id = "repo-v1-" + Self.digest(([repository.path] + directories).joined(separator: ":"))
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    init?(metadata: String) {
        guard
            metadata.wholeMatch(of: /repo-v1-[0-9a-f]{64}/) != nil
                || metadata.wholeMatch(
                    of: /(?:LOCAL-0[123]|(?:jira|github)-v1-[0-9a-f]{64})(?:--repo-v1-[0-9a-f]{64})?/) != nil
        else { return nil }
        id = metadata
    }

    // Keep the provider identity available for reading the issue. The full ID scopes the
    // tmux tag, worktree, workflow and review to one physical main checkout.
    var source: WorkspaceTask {
        guard let separator = id.range(of: "--") else { return self }
        return WorkspaceTask(id: String(id[..<separator.lowerBound]))
    }

    var repositoryID: String? {
        if isRepository { return id }
        guard let separator = id.range(of: "--") else { return nil }
        return String(id[separator.upperBound...])
    }

    func scoped(to repositoryTask: WorkspaceTask?) -> WorkspaceTask {
        guard let repositoryTask, repositoryTask.isRepository else { return source }
        if isRepository { return repositoryTask }
        return WorkspaceTask(id: source.id + "--" + repositoryTask.id)
    }

    func belongs(to repository: LocalRepository) -> Bool {
        repositoryID == WorkspaceTask(repository: repository).id
    }

    var isJira: Bool { id.hasPrefix("jira-v1-") }
    var isGitHub: Bool { id.hasPrefix("github-v1-") }
    var isRepository: Bool { id.hasPrefix("repo-v1-") }
    var isIssue: Bool { isJira || isGitHub }
    var issueSource: String { isGitHub ? "GitHub" : "Jira" }
    var shortLabel: String {
        if isIssue { return "\(issueSource) \(source.id.suffix(8))" }
        if isRepository { return "Repo \(id.suffix(8))" }
        return source.id
    }

    var title: String {
        switch source {
        case .explore: "Explore the codebase"
        case .investigate: "Investigate a bug"
        case .change: "Try a change"
        default: isRepository ? "Repository session" : (isGitHub ? "GitHub issue" : "Jira issue")
        }
    }
}

struct WorkspaceSession: Identifiable, Sendable {
    let id: UUID
    let task: WorkspaceTask
    let program: Program
    let directory: URL
    let worktreeID: UUID?
    var clients = 0
    var observation = ObservationMode.off
    var workflowStep: WorkflowStep?
    var customName: String?
    var activityTime: TimeInterval?
    var creationTime: TimeInterval?

    var displayName: String { customName ?? program.title }
    var nameAndProgram: String { customName.map { "\($0) (\(program.title))" } ?? program.title }
    var socket: String { "aw-" + id.uuidString.lowercased() }

    static func normalizedName(_ input: String) throws -> String? {
        let name = input.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        try WorkflowText.check(name, limit: 512, field: "Session name", allowEmpty: true)
        return name.isEmpty ? nil : name
    }

    static func socketID(_ name: String) -> UUID? {
        guard name.hasPrefix("aw-"), let id = UUID(uuidString: String(name.dropFirst(3))),
            name == "aw-" + id.uuidString.lowercased()
        else { return nil }
        return id
    }

    var tagArguments: [String] {
        var options = [
            ("@agent-workspace-v1", socket),
            ("@aw-task", task.id),
            ("@aw-program", program.rawValue),
            ("@aw-directory", Data(directory.path.utf8).base64EncodedString()),
        ]
        if let worktreeID { options.append(("@aw-worktree-v1", worktreeID.uuidString)) }
        if observation != .off { options.append(("@aw-activity-v1", observation.rawValue)) }
        if let workflowStep { options.append(("@aw-workflow-v1", workflowStep.rawValue)) }
        return options.flatMap { [";", "set-option", "-t", "=workspace:", $0.0, $0.1] }
    }

    static let query = [
        "list-sessions", "-f", "#{==:#{session_name},workspace}", "-F",
        "#{session_name}\t#{session_attached}\t#{pane_dead}\t#{@agent-workspace-v1}\t#{@aw-task}\t#{@aw-program}"
            + "\t#{@aw-directory}\t#{@aw-worktree-v1}\t#{@aw-activity-v1}\t#{@aw-workflow-v1}\t#{@aw-name-v1}"
            + "\t#{session_activity}\t#{session_created}",
    ]

    // The original M1 sessions used the same socket and session names before metadata was added.
    static func isUnmarkedQueryOutput(_ output: String) -> Bool {
        guard output.last == "\n" else { return false }
        let fields = output.dropLast().split(separator: "\t", omittingEmptySubsequences: false)
        return fields.count == 13 && fields[0] == "workspace" && Int(fields[1]).map { $0 >= 0 } == true
            && (fields[2] == "0" || fields[2] == "1") && fields[3...10].allSatisfy { $0.isEmpty }
            && UInt64(fields[11]) != nil && UInt64(fields[12]) != nil
    }

    static func parse(socket: String, output: String, includingDead: Bool = false) -> WorkspaceSession? {
        guard let id = socketID(socket), output.last == "\n" else { return nil }
        let fields = output.dropLast().split(separator: "\t", omittingEmptySubsequences: false)
        guard (7...11).contains(fields.count) || fields.count == 13,
            fields[0] == "workspace", let clients = Int(fields[1]), clients >= 0,
            fields[2] == "0" || (includingDead && fields[2] == "1"),
            fields[3] == socket, let task = WorkspaceTask(metadata: String(fields[4])),
            let program = Program(rawValue: String(fields[5])),
            let bytes = Data(base64Encoded: String(fields[6])), let path = String(data: bytes, encoding: .utf8),
            path.hasPrefix("/"), !path.contains("\0")
        else { return nil }
        let association = fields.count >= 8 ? String(fields[7]) : ""
        let worktreeID = UUID(uuidString: association)
        guard association.isEmpty || worktreeID?.uuidString == association else { return nil }
        let marker = fields.count >= 9 ? String(fields[8]) : ""
        let mode: ObservationMode
        if program == .shell {
            mode = marker == ObservationMode.terminal.rawValue ? .terminal : .off
        } else if marker.isEmpty {
            mode = .off
        } else {
            let parsed = ObservationMode(rawValue: marker)
            mode = parsed == .terminal ? .unavailable : parsed ?? .unavailable
        }
        let step = fields.count >= 10 ? WorkflowStep(rawValue: String(fields[9])) : nil
        var name: String?
        if fields.count >= 11, !fields[10].isEmpty, let data = Data(base64Encoded: String(fields[10])),
            let text = String(data: data, encoding: .utf8)
        {
            name = try? normalizedName(text)
        }
        func timestamp(_ index: Int) -> TimeInterval? {
            guard fields.indices.contains(index), let seconds = UInt64(fields[index]), seconds > 0 else { return nil }
            return TimeInterval(seconds)
        }
        return WorkspaceSession(
            id: id, task: task, program: program, directory: URL(fileURLWithPath: path, isDirectory: true),
            worktreeID: worktreeID, clients: clients, observation: mode, workflowStep: step, customName: name,
            activityTime: timestamp(11), creationTime: timestamp(12))
    }

    func matches(_ other: WorkspaceSession) -> Bool {
        id == other.id && task == other.task && program == other.program && directory.path == other.directory.path
            && worktreeID == other.worktreeID
    }

    // -F evaluates a tmux format, not a shell. Check again inside the server at the point of use.
    private var ownerCheck: String { "#{==:#{@agent-workspace-v1},\(socket)}" }
    private static let attach = "attach-session -E -t =workspace"

    var attachArguments: [String] {
        ["if-shell", "-F", "-t", "=workspace:", ownerCheck, Self.attach]
    }

    func workflowArguments(_ step: WorkflowStep?) -> [String] {
        optionArguments("@aw-workflow-v1", value: step?.rawValue)
    }

    func nameArguments(_ name: String?) -> [String] {
        // The branch of if-shell is parsed as tmux commands. Never interpolate a raw title.
        optionArguments("@aw-name-v1", value: name.map { Data($0.utf8).base64EncodedString() })
    }

    func tabArguments(_ action: TabAction) -> [String] {
        var condition = ownerCheck
        let change: String
        switch action {
        case .create:
            // The original directory and shell are already held by this tmux server.
            // No path or user-supplied text is interpolated into a command.
            let shell = observation == .terminal ? ShellAgent.login : #"exec "$SHELL" -il"#
            change = "new-window -t '=workspace:' -c '#{session_path}' /bin/sh -c '\(shell)'"
        case .select(let id):
            change = "select-window -t @\(id)"
        case .close(let id):
            // Closing the last tab is a session stop and requires its own confirmation.
            condition = "#{&&:\(ownerCheck),#{>:#{session_windows},1}}"
            change = "kill-window -t @\(id)"
        }
        return ["if-shell", "-F", "-t", "=workspace:", condition, "\(change) ; display-message -p updated"]
    }

    private func optionArguments(_ option: String, value: String?) -> [String] {
        let change =
            value.map { "set-option -t =workspace: \(option) \($0)" }
            ?? "set-option -u -t =workspace: \(option)"
        return ["if-shell", "-F", "-t", "=workspace:", ownerCheck, "\(change) ; display-message -p updated"]
    }

    var stopArguments: [String] {
        ["if-shell", "-F", "-t", "=workspace:", ownerCheck, "display-message -p stopped ; kill-session -t =workspace"]
    }

    var attachCommand: String {
        "tmux -N -L \(socket) if-shell -F -t '=workspace:' '\(ownerCheck)' '\(Self.attach)'"
    }
}
