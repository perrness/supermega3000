import Foundation

// A tmux window ID is stable for the life of the server. The displayed
// window index can be reused immediately after a tab is closed.
struct TerminalTab: Equatable, Identifiable, Sendable {
    let id: UInt32
    let index: UInt32
    let active: Bool
    let pane: UInt32
    let agent: ShellAgent?
    var processTarget: TerminalProcessTarget? = nil

    var title: String {
        let name = agent?.program == .copilot ? "Copilot" : agent?.program.title ?? "Terminal"
        return "\(name) \(UInt64(index) + 1)"
    }

    static let query = [
        "list-panes", "-s", "-t", "=workspace:", "-f", "#{pane_active}", "-F",
        "#{@agent-workspace-v1}\t#{window_id}\t#{window_index}\t#{window_active}\t#{pane_id}\t#{@aw-agent-v1}\t#{pane_pid}\t#{pid}",
    ]

    static func parse(_ output: String, session: WorkspaceSession) throws -> [Self] {
        guard output.last == "\n" else { throw LaunchError.unavailable }
        var ids = Set<UInt32>()
        let tabs = try output.dropLast().split(separator: "\n", omittingEmptySubsequences: false).map { row in
            let fields = row.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 8, fields[0] == session.socket, fields[1].first == "@",
                let id = UInt32(fields[1].dropFirst()), ids.insert(id).inserted,
                let index = UInt32(fields[2]), fields[3] == "0" || fields[3] == "1",
                fields[4].first == "%", let pane = UInt32(fields[4].dropFirst())
            else { throw LaunchError.unavailable }
            let agent = session.observation == .terminal ? ShellAgent.parse(String(fields[5])) : nil
            let target: TerminalProcessTarget?
            if let pid = Int32(fields[6]), pid > 1, let server = Int32(fields[7]), server > 1 {
                target = TerminalProcessTarget(pane: pid, server: server, agent: agent?.pid)
            } else {
                target = nil
            }
            return Self(
                id: id, index: index, active: fields[3] == "1", pane: pane,
                agent: agent.flatMap { $0.isForeground ? $0 : nil }, processTarget: target)
        }
        guard tabs.filter(\.active).count == 1 else { throw LaunchError.unavailable }
        return tabs
    }
}

struct TerminalSnapshot: Sendable {
    let tabs: [TerminalTab]
    var signals: [UUID: AgentActivity] = [:]
    var specialists: [UUID: SpecialistSnapshot] = [:]
    var locations: [UUID: [HookLocation]] = [:]
}

enum TabAction: Sendable {
    case create
    case select(UInt32)
    case close(UInt32)
}
