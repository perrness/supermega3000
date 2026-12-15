import Foundation

enum LocalTask: String, CaseIterable, Identifiable, Sendable {
    case explore = "LOCAL-01"
    case investigate = "LOCAL-02"
    case change = "LOCAL-03"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .explore: "Explore the codebase"
        case .investigate: "Investigate a bug"
        case .change: "Try a change"
        }
    }
}

struct WorkspaceSession: Identifiable, Sendable {
    let id: UUID
    let task: LocalTask
    let program: Program
    let directory: URL
    var clients = 0

    var socket: String { "aw-" + id.uuidString.lowercased() }

    static func socketID(_ name: String) -> UUID? {
        guard name.hasPrefix("aw-"), let id = UUID(uuidString: String(name.dropFirst(3))),
            name == "aw-" + id.uuidString.lowercased()
        else { return nil }
        return id
    }

    var tagArguments: [String] {
        let options = [
            ("@agent-workspace-v1", socket),
            ("@aw-task", task.id),
            ("@aw-program", program.rawValue),
            ("@aw-directory", Data(directory.path.utf8).base64EncodedString()),
        ]
        return options.flatMap { [";", "set-option", "-t", "=workspace:", $0.0, $0.1] }
    }

    static let query = [
        "list-sessions", "-f", "#{==:#{session_name},workspace}", "-F",
        "#{session_name}\t#{session_attached}\t#{pane_dead}\t#{@agent-workspace-v1}\t#{@aw-task}\t#{@aw-program}\t#{@aw-directory}",
    ]

    static func parse(socket: String, output: String) -> WorkspaceSession? {
        guard let id = socketID(socket), output.last == "\n" else { return nil }
        let fields = output.dropLast().split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count == 7, fields[0] == "workspace", let clients = Int(fields[1]), clients >= 0,
            fields[2] == "0", fields[3] == socket, let task = LocalTask(rawValue: String(fields[4])),
            let program = Program(rawValue: String(fields[5])),
            let bytes = Data(base64Encoded: String(fields[6])), let path = String(data: bytes, encoding: .utf8),
            path.hasPrefix("/"), !path.contains("\0")
        else { return nil }
        return WorkspaceSession(
            id: id, task: task, program: program, directory: URL(fileURLWithPath: path, isDirectory: true),
            clients: clients)
    }

    func matches(_ other: WorkspaceSession) -> Bool {
        id == other.id && task == other.task && program == other.program && directory.path == other.directory.path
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
