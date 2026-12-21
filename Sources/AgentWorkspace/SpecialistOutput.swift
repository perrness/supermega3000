import Foundation

struct SpecialistOutput: Equatable, Sendable {
    var messages: [String] = []
    var truncated = false
}

struct SpecialistOutputReader: Sendable {
    struct Snapshot: Sendable {
        let output: SpecialistOutput
        fileprivate let worker: SpecialistWorker.ID
        fileprivate let revision: TranscriptRevision?
    }

    let codexHome: String
    let copilotHome: String

    init(homes: LibraryCatalog = LibraryCatalog()) {
        codexHome = homes.codexHome
        copilotHome = homes.copilotHome
    }

    func read(_ worker: SpecialistWorker) -> SpecialistOutput? {
        refresh(worker, previous: nil)?.output
    }

    func refresh(_ worker: SpecialistWorker, previous: Snapshot?) -> Snapshot? {
        let previous = previous?.worker == worker.id ? previous : nil
        let deadline = ContinuousClock.now + .seconds(2)
        guard SpecialistEvent.validDigest(worker.id.session), SpecialistEvent.validDigest(worker.id.row) else {
            return nil
        }
        switch worker.program {
        case .codex: return codex(worker, previous: previous, deadline: deadline)
        case .copilot: return copilot(worker, previous: previous, deadline: deadline)
        case .shell: return nil
        }
    }

    private func codex(_ worker: SpecialistWorker, previous: Snapshot?, deadline: ContinuousClock.Instant) -> Snapshot?
    {
        guard let lookup = worker.row.lookup, lookup.matches(worker.id.row) else { return nil }
        let calendar = Calendar(identifier: .gregorian)
        var candidate: (day: String, name: String)?
        var budget = 4096
        for offset in [0, -1, 1] {
            guard let date = calendar.date(byAdding: .day, value: offset, to: worker.lookupDate) else { return nil }
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            guard let year = parts.year, let month = parts.month, let day = parts.day, (1...9999).contains(year) else {
                return nil
            }
            let folder = String(format: "%@/sessions/%04d/%02d/%02d", codexHome, year, month, day)
            guard let names = Self.names(in: folder, budget: &budget, deadline: deadline) else { return nil }
            for name in names where name.hasPrefix("rollout-") && name.hasSuffix(".jsonl") {
                let stem = name.dropLast(6)
                let child = String(stem.suffix(36))
                guard
                    stem.dropLast(36).wholeMatch(
                        of: /rollout-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}-/) != nil,
                    UUID(uuidString: child) != nil,
                    SpecialistEvent.digest(child) == lookup.child
                else { continue }
                guard candidate == nil else { return nil }
                candidate = (folder, name)
            }
        }
        guard let candidate else { return nil }
        var parser = CodexOutputParser(root: worker.id.session, lookup: lookup)
        let end = Self.scan(
            folder: candidate.day, file: candidate.name, previous: previous?.revision, deadline: deadline
        ) { record in
            parser.receive(record)
        }
        return parser.messages.snapshot(end, validated: parser.validated, worker: worker.id, previous: previous)
    }

    private func copilot(_ worker: SpecialistWorker, previous: Snapshot?, deadline: ContinuousClock.Instant)
        -> Snapshot?
    {
        let folder = copilotHome + "/session-state"
        var budget = 4096
        guard let names = Self.names(in: folder, budget: &budget, deadline: deadline),
            let name = names.first(where: { SpecialistEvent.identity($0) == worker.id.session })
        else { return nil }
        var messages = OutputMessages()
        var child = TranscriptIdentity(worker.id.row)
        var validated = false
        let end = Self.scan(
            folder: folder + "/" + name, file: "events.jsonl", previous: previous?.revision, deadline: deadline
        ) { record in
            let type = record["type"] as? String
            let data = record["data"] as? TranscriptRecord
            if !validated {
                guard type == "session.start", SpecialistEvent.identity(data?["sessionId"]) == worker.id.session,
                    record["agentId"] == nil
                else { return false }
                validated = true
                return true
            }
            if type == "session.start" {
                validated = false
                return false
            }
            if type == "assistant.message", child.matches(record["agentId"]),
                Self.visiblePhase(data?["phase"]), let content = data?["content"] as? String
            {
                messages.append(content, id: SpecialistEvent.identity(record["id"]), source: .event)
            }
            return true
        }
        return messages.snapshot(end, validated: validated, worker: worker.id, previous: previous)
    }

    fileprivate static func visiblePhase(_ phase: Any?) -> Bool {
        phase == nil || phase is NSNull
            || ["commentary", "partial_answer", "final_answer", "final", "response"].contains(phase as? String ?? "")
    }

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC

    private static func names(in folder: String, budget: inout Int, deadline: ContinuousClock.Instant) -> [String]? {
        let descriptor = open(folder, directoryFlags)
        if descriptor < 0 { return errno == ENOENT ? [] : nil }
        guard let directory = fdopendir(descriptor) else {
            close(descriptor)
            return nil
        }
        defer { closedir(directory) }
        var names: [String] = []
        while !Task.isCancelled, .now < deadline {
            errno = 0
            guard let entry = readdir(directory) else { return errno == 0 ? names : nil }
            let count = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(bytes: $0.prefix(count), encoding: .utf8)
            }
            if name == "." || name == ".." { continue }
            guard budget > 0 else { return nil }
            budget -= 1
            if let name { names.append(name) }
        }
        return nil
    }

    private static func scan(
        folder: String, file: String, previous: TranscriptRevision?, deadline: ContinuousClock.Instant,
        receive: (TranscriptRecord) -> Bool
    ) -> TranscriptEnd {
        let directory = open(folder, directoryFlags)
        guard directory >= 0 else { return .unavailable }
        defer { close(directory) }
        let fd = openat(directory, file, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return .unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
            info.st_nlink == 1, info.st_size >= 0, !Task.isCancelled
        else { return .unavailable }
        let revision = TranscriptRevision(info)
        if revision == previous { return .unchanged }

        // Both providers can write large tool and image records. Scan continuously
        // from the validated header so intervening session and turn boundaries count.
        let limit = 64 * 1024 * 1024
        let recordLimit = 8 * 1024 * 1024
        var remaining = Int(min(info.st_size, Int64(limit)))
        var partial = Data()
        while remaining > 0 {
            guard !Task.isCancelled else { return .unavailable }
            guard .now < deadline else { return .deadline }
            guard let block = try? handle.read(upToCount: min(remaining, 64 * 1024)), !block.isEmpty else {
                return .unavailable
            }
            remaining -= block.count
            var start = block.startIndex
            while let newline = block[start...].firstIndex(of: 10) {
                guard !Task.isCancelled else { return .unavailable }
                guard .now < deadline else { return .deadline }
                guard partial.count + newline - start <= recordLimit else {
                    return .finished(revision, truncated: true)
                }
                partial.append(contentsOf: block[start..<newline])
                guard let record = (try? JSONSerialization.jsonObject(with: partial)) as? TranscriptRecord else {
                    // An unreadable record could contain a turn boundary.
                    return .finished(revision, truncated: true)
                }
                guard receive(record) else { return .finished(revision, truncated: false) }
                partial.removeAll(keepingCapacity: true)
                start = newline + 1
            }
            guard partial.count + block.endIndex - start <= recordLimit else {
                return .finished(revision, truncated: true)
            }
            partial.append(contentsOf: block[start...])
        }
        return .finished(revision, truncated: info.st_size > limit)
    }
}

private typealias TranscriptRecord = [String: Any]
private enum TranscriptEnd {
    case finished(TranscriptRevision, truncated: Bool)
    case deadline
    case unchanged
    case unavailable
}

fileprivate struct TranscriptRevision: Equatable, Sendable {
    private let device: dev_t
    private let inode: ino_t
    private let size: off_t
    private let modifiedSeconds: Int
    private let modifiedNanos: Int
    private let changedSeconds: Int
    private let changedNanos: Int

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
    }
}

private struct TranscriptIdentity {
    private let digest: String
    private var match: String?
    private var misses: Set<Data> = []

    init(_ digest: String) { self.digest = digest }

    mutating func matches(_ value: Any?) -> Bool {
        guard let text = value as? String, text.utf8.count <= 128 else { return false }
        if let match { return text.utf8.elementsEqual(match.utf8) }
        let bytes = Data(text.utf8)
        if misses.contains(bytes) { return false }
        guard SpecialistEvent.identity(text) == digest else {
            if misses.count < 24 { misses.insert(bytes) }
            return false
        }
        match = text
        misses.removeAll()
        return true
    }
}

private struct OutputMessages {
    enum Source: Hashable { case legacy, event, response }
    private struct Message {
        let text: String
        var id: String?
        var sources: Set<Source>
    }

    private static let byteLimit = 64 * 1024
    private var entries: [Message] = []
    private var bytes = 0
    private var truncated = false

    func contains(_ text: String) -> Bool {
        let display = Self.displayText(text)
        return entries.contains { $0.text == display }
    }

    private static func displayText(_ text: String) -> String {
        let utf8 = text.utf8
        guard utf8.count > byteLimit else { return text }
        var end = utf8.index(utf8.startIndex, offsetBy: byteLimit)
        while utf8[end] & 0xC0 == 0x80 { utf8.formIndex(before: &end) }
        return String(decoding: utf8[..<end], as: UTF8.self)
    }

    mutating func append(_ content: String, id: String?, source: Source) {
        guard !content.isEmpty else { return }
        let text = Self.displayText(content)
        truncated = truncated || text.utf8.count < content.utf8.count
        if let index = entries.firstIndex(where: {
            if let id, let existing = $0.id { return id == existing }
            return $0.text == text && !$0.sources.contains(source)
        }) {
            entries[index].sources.insert(source)
            if entries[index].id == nil { entries[index].id = id }
            return
        }
        let size = text.utf8.count
        while entries.count >= 100 || bytes + size > Self.byteLimit {
            bytes -= entries.removeFirst().text.utf8.count
            truncated = true
        }
        entries.append(Message(text: text, id: id, sources: [source]))
        bytes += size
    }

    func snapshot(
        _ end: TranscriptEnd, validated: Bool, worker: SpecialistWorker.ID, previous: SpecialistOutputReader.Snapshot?
    ) -> SpecialistOutputReader.Snapshot? {
        if case .unchanged = end { return previous }
        guard validated else { return nil }
        let output = SpecialistOutput(messages: entries.map(\.text), truncated: truncated)
        switch end {
        case .finished(let revision, let scanTruncated):
            var result = output
            result.truncated = result.truncated || scanTruncated
            return .init(output: result, worker: worker, revision: revision)
        case .deadline:
            // Retry a time-limited read on the next refresh, even if the file hasn't changed.
            return .init(
                output: SpecialistOutput(messages: output.messages, truncated: true), worker: worker, revision: nil)
        case .unchanged, .unavailable:
            return nil
        }
    }
}

private struct CodexOutputParser {
    let root: String
    let lookup: SpecialistCodexLookup
    private(set) var messages = OutputMessages()
    private(set) var validated = false
    private var child: TranscriptIdentity
    private var turn: TranscriptIdentity
    private var inTurn = false
    private var inheritedRecords = 0
    private var forkParent: String?

    init(root: String, lookup: SpecialistCodexLookup) {
        self.root = root
        self.lookup = lookup
        child = TranscriptIdentity(lookup.child)
        turn = TranscriptIdentity(lookup.turn)
    }

    mutating func receive(_ record: TranscriptRecord) -> Bool {
        let type = record["type"] as? String
        guard let payload = record["payload"] as? TranscriptRecord else { return validated && !inTurn }
        if !validated {
            guard type == "session_meta", SpecialistEvent.identity(payload["id"]) == lookup.child,
                SpecialistEvent.identity(payload["session_id"]) == root,
                let source = payload["source"] as? TranscriptRecord,
                let subagent = source["subagent"] as? TranscriptRecord,
                let spawn = subagent["thread_spawn"] as? TranscriptRecord,
                let parent = SpecialistEvent.identity(spawn["parent_thread_id"]), parent != lookup.child,
                parent == root || (spawn["depth"] as? Int ?? 0) > 1
            else { return false }
            if let ordinal = payload["subagent_history_start_ordinal"], !(ordinal is NSNull) {
                guard let firstLocalRecord = ordinal as? Int, firstLocalRecord >= 1,
                    SpecialistEvent.identity(payload["forked_from_id"]) == parent,
                    SpecialistEvent.identity(payload["parent_thread_id"]) == parent
                else { return false }
                // The first metadata record belongs to the child. The provider's ordinal
                // counts that record and all copied ancestor records preceding local activity.
                inheritedRecords = firstLocalRecord - 1
                forkParent = parent
            }
            validated = true
            return true
        }
        if inheritedRecords > 0 {
            inheritedRecords -= 1
            if type == "session_meta" {
                guard let inherited = SpecialistEvent.identity(payload["id"]),
                    inherited == forkParent || inherited == root,
                    SpecialistEvent.identity(payload["session_id"]) == root
                else {
                    validated = false
                    return false
                }
            }
            return true
        }
        if type == "session_meta" {
            validated = false
            return false
        }
        switch type {
        case "event_msg": return event(payload)
        case "response_item":
            if inTurn, payload["type"] as? String == "message", payload["role"] as? String == "assistant",
                matchesTurnIfPresent(payload), matchesThreadIfPresent(payload),
                let content = Self.text(payload, kind: "output_text")
            {
                messages.append(content, id: SpecialistEvent.identity(payload["id"]), source: .response)
            }
            return true
        default: return true
        }
    }

    private mutating func event(_ payload: TranscriptRecord) -> Bool {
        switch payload["type"] as? String {
        case "task_started", "turn_started":
            guard matchesThreadIfPresent(payload) else { return !inTurn }
            let matches = turn.matches(payload["turn_id"])
            if inTurn { return matches }
            inTurn = matches
        case "task_complete", "task_completed", "turn_complete", "turn_completed", "turn_aborted", "task_aborted":
            guard inTurn else { return true }
            if turn.matches(payload["turn_id"]), matchesThreadIfPresent(payload),
                let text = payload["last_agent_message"] as? String, !messages.contains(text)
            {
                messages.append(text, id: nil, source: .event)
            }
            return false
        case "item_completed":
            if inTurn, turn.matches(payload["turn_id"]), child.matches(payload["thread_id"]),
                let item = payload["item"] as? TranscriptRecord, item["type"] as? String == "AgentMessage",
                let content = Self.text(item, kind: "Text")
            {
                messages.append(content, id: SpecialistEvent.identity(item["id"]), source: .event)
            }
        case "agent_message":
            if inTurn, matchesTurnIfPresent(payload), matchesThreadIfPresent(payload),
                SpecialistOutputReader.visiblePhase(payload["phase"]), let text = payload["message"] as? String
            {
                messages.append(text, id: SpecialistEvent.identity(payload["id"]), source: .legacy)
            }
        default: break
        }
        return true
    }

    private mutating func matchesThreadIfPresent(_ payload: TranscriptRecord) -> Bool {
        payload["thread_id"] == nil || child.matches(payload["thread_id"])
    }

    private mutating func matchesTurnIfPresent(_ payload: TranscriptRecord) -> Bool {
        if let id = payload["turn_id"], !turn.matches(id) { return false }
        let metadata = payload["internal_chat_message_metadata_passthrough"] as? TranscriptRecord
        if let id = metadata?["turn_id"], !turn.matches(id) { return false }
        return true
    }

    private static func text(_ payload: TranscriptRecord, kind: String) -> String? {
        guard SpecialistOutputReader.visiblePhase(payload["phase"]),
            let content = payload["content"] as? [TranscriptRecord]
        else { return nil }
        return content.compactMap { $0["type"] as? String == kind ? $0["text"] as? String : nil }.joined()
    }
}
