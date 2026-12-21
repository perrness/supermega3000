import Darwin
import Foundation

struct TerminalProcessTarget: Equatable, Sendable {
    let pane: pid_t
    let server: pid_t
    var agent: pid_t?
}

struct TerminalApp: Equatable, Identifiable, Sendable {
    let id: pid_t
    let name: String
    var ports: [UInt16]
}

struct TerminalProcessActivity: Equatable, Sendable {
    struct Process: Equatable, Sendable {
        let pid: pid_t
        let parent: pid_t
        let name: String
        let location: LocationPrefixes?
        let foreground: Bool
        let ports: [UInt16]
    }

    var processes: [Process] = []
    var complete = false

    private static let helpers: Set<String> = [
        "bash", "zsh", "sh", "fish", "dash", "ksh", "csh", "tcsh", "login", "tmux",
        "codex", "copilot", "AgentWorkspace", "git", "ssh", "sandbox-exec",
    ]

    private static let runtimes: Set<String> = ["bun", "node", "java", "mvn", "dotnet", "deno"]

    func apps(target: TerminalProcessTarget, roots: [LocationPrefixes]) -> [TerminalApp] {
        let byPID = Dictionary(uniqueKeysWithValues: processes.map { ($0.pid, $0) })
        var groups: [pid_t: TerminalApp] = [:]
        for process in processes {
            guard !Self.helpers.contains(process.name), process.pid != target.agent else { continue }
            var ancestors: [Process] = []
            var parent = byPID[process.parent]
            while let current = parent, ancestors.count < processes.count {
                ancestors.append(current)
                parent = byPID[current.parent]
            }
            let insideAgent = ancestors.contains {
                $0.pid == target.agent || $0.name == "codex" || $0.name == "copilot"
            }
            if process.ports.isEmpty {
                guard !insideAgent, process.pid != target.pane, process.foreground,
                    Self.runtimes.contains(process.name),
                    let location = process.location, roots.contains(where: location.contains)
                else { continue }
            } else if insideAgent
                && process.location.map({ location in
                    roots.contains(where: location.contains)
                }) != true
            {
                // Agent-owned infrastructure outside a verified project is not a project app.
                continue
            }
            let wrapper = ancestors.last {
                Self.runtimes.contains($0.name) && $0.pid != target.agent
                    && $0.location == process.location
            }
            let app = wrapper ?? process
            var group = groups[app.pid] ?? TerminalApp(id: app.pid, name: app.name, ports: [])
            group.ports = Array(Set(group.ports + process.ports)).sorted()
            groups[app.pid] = group
        }
        return groups.values.sorted {
            if $0.ports.isEmpty != $1.ports.isEmpty { return !$0.ports.isEmpty }
            if $0.name != $1.name { return $0.name < $1.name }
            return $0.id < $1.id
        }
    }
}

enum TerminalProcessScanner {
    struct Identity: Equatable {
        let pid: pid_t
        let parent: pid_t
        let second: UInt64
        let microsecond: UInt64
        let group: UInt32
        let foreground: Bool

        init?(_ pid: pid_t) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            let count = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
            guard count == size, info.pbi_pid == UInt32(pid), info.pbi_uid == getuid(), info.pbi_ruid == getuid(),
                info.pbi_start_tvsec > 0, info.pbi_status != SZOMB
            else { return nil }
            self.pid = pid
            parent = pid_t(info.pbi_ppid)
            second = info.pbi_start_tvsec
            microsecond = info.pbi_start_tvusec
            group = info.pbi_pgid
            foreground = group > 0 && group == info.e_tpgid
        }

        func sameProcess(as other: Self?) -> Bool {
            guard let other else { return false }
            return pid == other.pid && parent == other.parent && second == other.second
                && microsecond == other.microsecond
        }
    }

    static func scan(_ target: TerminalProcessTarget) -> TerminalProcessActivity {
        guard let root = Identity(target.pane), root.parent == target.server,
            let server = Identity(target.server), !Task.isCancelled
        else { return TerminalProcessActivity() }
        let deadline = ContinuousClock.now + .milliseconds(120)
        let limit = 64
        var queue = [root]
        var visited: Set<pid_t> = [root.pid]
        var records: [pid_t: TerminalProcessActivity.Process] = [:]
        var complete = true
        var index = 0
        while index < queue.count && .now < deadline && !Task.isCancelled {
            let process = queue[index]
            index += 1
            guard process.sameProcess(as: Identity(process.pid)) else {
                complete = false
                continue
            }
            var children = [pid_t](repeating: 0, count: limit)
            errno = 0
            let count = children.withUnsafeMutableBufferPointer {
                proc_listchildpids(process.pid, $0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.stride))
            }
            if count < 0 || count >= limit || (count == 0 && errno != 0) { complete = false }
            for pid in children.prefix(max(0, Int(count))) where pid > 1 && !visited.contains(pid) {
                guard queue.count < limit else {
                    complete = false
                    break
                }
                guard let child = Identity(pid), child.parent == process.pid,
                    (child.second, child.microsecond) >= (process.second, process.microsecond)
                else {
                    complete = false
                    continue
                }
                visited.insert(pid)
                queue.append(child)
            }
            let location = location(process.pid)
            let name = executable(process.pid)
            let sockets = sockets(process.pid, until: deadline)
            if location == nil || name == nil || !sockets.complete { complete = false }
            if let name {
                records[process.pid] = TerminalProcessActivity.Process(
                    pid: process.pid, parent: process.parent, name: name, location: location,
                    foreground: process.foreground, ports: sockets.ports)
            }
        }
        guard !Task.isCancelled, root.sameProcess(as: Identity(root.pid)), server.sameProcess(as: Identity(server.pid))
        else { return TerminalProcessActivity() }
        // Parent order is fixed by the walk. If a parent exited or was reused,
        // drop the entire branch rather than attributing descendants to a new job.
        var validated: Set<pid_t> = []
        let processes = queue.compactMap { process -> TerminalProcessActivity.Process? in
            guard process.pid == root.pid || validated.contains(process.parent),
                process.sameProcess(as: Identity(process.pid))
            else {
                complete = false
                return nil
            }
            validated.insert(process.pid)
            return records[process.pid]
        }
        return TerminalProcessActivity(processes: processes, complete: complete && index == queue.count)
    }

    static func foregroundChild(of parent: Identity) -> Identity? {
        var children = [pid_t](repeating: 0, count: 8)
        let count = children.withUnsafeMutableBufferPointer {
            proc_listchildpids(parent.pid, $0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.stride))
        }
        guard count > 0, count < children.count else { return nil }
        let candidates = children.prefix(Int(count)).compactMap(Identity.init).filter {
            $0.parent == parent.pid && $0.group == parent.group && $0.foreground
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    static func isInsideCheckout(_ root: String, process: Identity) -> Bool {
        guard process.sameProcess(as: Identity(process.pid)), var directory = workingDirectory(process.pid),
            directory.utf8.elementsEqual(root.utf8) || directory.utf8.starts(with: (root + "/").utf8)
        else { return false }
        while !directory.utf8.elementsEqual(root.utf8) {
            // A nested clone or worktree can have its own skill definitions.
            var info = stat()
            guard lstat(directory + "/.git", &info) == -1, errno == ENOENT else { return false }
            directory = (directory as NSString).deletingLastPathComponent
        }
        return true
    }

    private static func location(_ pid: pid_t) -> LocationPrefixes? {
        workingDirectory(pid).flatMap(LocationPrefixes.init)
    }

    private static func workingDirectory(_ pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { bytes in
            String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8)
        }
    }

    private static func executable(_ pid: pid_t) -> String? {
        var bytes = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let count = proc_pidpath(pid, &bytes, UInt32(bytes.count))
        guard count > 0, let path = String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8),
            let name = path.split(separator: "/").last, name.utf8.count <= 255,
            !name.contains(where: \.isNewline)
        else { return nil }
        return String(name)
    }

    private static func sockets(_ pid: pid_t, until deadline: ContinuousClock.Instant)
        -> (ports: [UInt16], complete: Bool)
    {
        let stride = MemoryLayout<proc_fdinfo>.stride
        func read(_ entries: inout [proc_fdinfo]) -> Int32 {
            errno = 0
            let count = entries.withUnsafeMutableBufferPointer {
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count * stride))
            }
            return count == 0 && errno != 0 ? -1 : count
        }
        var entries = [proc_fdinfo](repeating: proc_fdinfo(), count: 256)
        var bytes = read(&entries)
        if Int(bytes) == entries.count * stride, .now < deadline, !Task.isCancelled {
            entries = [proc_fdinfo](repeating: proc_fdinfo(), count: 4096)
            bytes = read(&entries)
        }
        guard bytes >= 0, bytes % Int32(stride) == 0 else { return ([], false) }
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        var ports: Set<UInt16> = []
        var complete = Int(bytes) < entries.count * stride
        for descriptor in entries.prefix(Int(bytes) / stride) where descriptor.proc_fdtype == PROX_FDTYPE_SOCKET {
            guard .now < deadline && !Task.isCancelled else { return (ports.sorted(), false) }
            var info = socket_fdinfo()
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size else {
                complete = false
                continue
            }
            guard info.psi.soi_kind == SOCKINFO_TCP, info.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN else {
                continue
            }
            let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport))
            if port != 0 { ports.insert(port) }
        }
        return (ports.sorted(), complete)
    }
}
