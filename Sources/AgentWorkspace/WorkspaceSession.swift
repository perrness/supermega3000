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
        let digest = SHA256.hash(data: Data(identity.utf8))
        id = "jira-v1-" + digest.map { String(format: "%02x", $0) }.joined()
    }

    init?(metadata: String) {
        guard
            Self.local.contains(where: { $0.id == metadata }) || metadata.wholeMatch(of: /jira-v1-[0-9a-f]{64}/) != nil
        else { return nil }
        id = metadata
    }

    var isJira: Bool { !Self.local.contains(self) }

    var title: String {
        switch self {
        case .explore: "Explore the codebase"
        case .investigate: "Investigate a bug"
        case .change: "Try a change"
        default: "Jira issue"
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

    var socket: String { "aw-" + id.uuidString.lowercased() }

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
        return options.flatMap { [";", "set-option", "-t", "=workspace:", $0.0, $0.1] }
    }

    static let query = [
        "list-sessions", "-f", "#{==:#{session_name},workspace}", "-F",
        "#{session_name}\t#{session_attached}\t#{pane_dead}\t#{@agent-workspace-v1}\t#{@aw-task}\t#{@aw-program}\t#{@aw-directory}\t#{@aw-worktree-v1}\t#{@aw-activity-v1}",
    ]

    static func parse(socket: String, output: String) -> WorkspaceSession? {
        guard let id = socketID(socket), output.last == "\n" else { return nil }
        let fields = output.dropLast().split(separator: "\t", omittingEmptySubsequences: false)
        guard (7...9).contains(fields.count), fields[0] == "workspace", let clients = Int(fields[1]), clients >= 0,
            fields[2] == "0", fields[3] == socket, let task = WorkspaceTask(metadata: String(fields[4])),
            let program = Program(rawValue: String(fields[5])),
            let bytes = Data(base64Encoded: String(fields[6])), let path = String(data: bytes, encoding: .utf8),
            path.hasPrefix("/"), !path.contains("\0")
        else { return nil }
        let association = fields.count >= 8 ? String(fields[7]) : ""
        let worktreeID = UUID(uuidString: association)
        guard association.isEmpty || worktreeID?.uuidString == association else { return nil }
        let marker = fields.count == 9 ? String(fields[8]) : ""
        let mode = marker.isEmpty || program == .shell ? .off : ObservationMode(rawValue: marker) ?? .unavailable
        return WorkspaceSession(
            id: id, task: task, program: program, directory: URL(fileURLWithPath: path, isDirectory: true),
            worktreeID: worktreeID, clients: clients, observation: mode)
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

    var stopArguments: [String] {
        ["if-shell", "-F", "-t", "=workspace:", ownerCheck, "display-message -p stopped ; kill-session -t =workspace"]
    }

    var attachCommand: String {
        "tmux -N -L \(socket) if-shell -F -t '=workspace:' '\(ownerCheck)' '\(Self.attach)'"
    }
}
