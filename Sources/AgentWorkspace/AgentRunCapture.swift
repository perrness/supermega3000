import Foundation

// One attempt's private files. An attempt is never resumed or overwritten.
struct AgentRunOutput: Sendable {
    enum File: String, CaseIterable, Sendable {
        case request = "request.json"
        case prompt = "prompt.md"
        case schema = "schema.json"
        case events = "events.jsonl"
        case errors = "stderr.log"
        case payload = "payload"
        case result = "result.json"
    }

    static let folder = "AgentRuns"
    static let skillsFolder = "skills"
    static let evidenceFolder = "evidence"

    let store: WorkspaceStore
    let attempt: UUID

    var path: String { get throws { try store.root + "/" + Self.folder + "/" + attempt.uuidString } }

    // Where an agent with write access can save evidence. Read-only runs don't get this folder. Treat its contents as
    // untrusted, since the agent can put anything there, including links to other files.
    var evidence: String { get throws { try path + "/" + Self.evidenceFolder } }

    func create() throws -> AgentRunFiles {
        guard let runs = try store.directory(Self.folder, create: true),
            let directory = try runs.child(attempt.uuidString, create: true)
        else { throw WorkflowError("Could not create a private folder for the agent run.") }
        guard directory.created else { throw WorkflowError("This agent run attempt already exists.") }
        return AgentRunFiles(directory: directory)
    }
}

struct AgentRunFiles {
    let directory: WorkflowDirectory

    func path(_ file: AgentRunOutput.File) -> String { directory.path + "/" + file.rawValue }

    func save(_ data: Data, as file: AgentRunOutput.File) throws {
        guard try directory.publish(data, as: file.rawValue) else {
            throw WorkflowError("\(file.rawValue) already exists.")
        }
    }

    func save(_ value: some Encodable, as file: AgentRunOutput.File) throws {
        try save(Self.encoder.encode(value), as: file)
    }

    func createEvidence() throws -> String {
        guard let folder = try directory.child(AgentRunOutput.evidenceFolder, create: true), folder.created else {
            throw WorkflowError("Could not create the evidence folder.")
        }
        return folder.path
    }

    // Each skill gets its own folder, so links between skills resolve. The main SKILL.md is in the prompt instead.
    func save(_ skill: SkillSnapshot, isMain: Bool) throws {
        for file in skill.files where !isMain || file.path != "SKILL.md" {
            let parts = [AgentRunOutput.skillsFolder, skill.name] + file.path.split(separator: "/").map(String.init)
            let folder = try parts.dropLast().reduce(directory) { parent, name in
                guard let child = try parent.child(name, create: true) else { throw WorkspaceError.stale }
                return child
            }
            guard try folder.publish(file.data, as: parts[parts.count - 1]) else {
                throw WorkflowError("\(file.path) conflicts with another skill file.")
            }
        }
    }

    fileprivate static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

// Splits a stream into lines without holding on to more than one line at a time.
struct AgentRunLines {
    enum Line: Equatable {
        case complete(Data)
        case oversized(bytes: Int)
    }

    static let limit = 1024 * 1024

    private var partial = Data()
    private var skipped = 0

    mutating func append(_ bytes: UnsafeRawBufferPointer, receive: (Line) -> Void) {
        var rest = bytes[...]
        while let newline = rest.firstIndex(of: 10) {
            extend(rest[..<newline])
            receive(take())
            rest = rest[(newline + 1)...]
        }
        extend(rest)
    }

    // Delivers a last line that has no newline.
    mutating func finish(receive: (Line) -> Void) {
        if skipped > 0 || !partial.isEmpty { receive(take()) }
    }

    private mutating func extend(_ bytes: Slice<UnsafeRawBufferPointer>) {
        if skipped == 0, partial.count + bytes.count <= Self.limit {
            partial.append(contentsOf: bytes)
        } else {
            skipped += partial.count + bytes.count
            partial = Data()
        }
    }

    private mutating func take() -> Line {
        defer {
            partial = Data()
            skipped = 0
        }
        return skipped > 0 ? .oversized(bytes: skipped) : .complete(partial)
    }
}

// Keeps the end of stderr, where a failing command usually explains itself.
struct AgentRunErrorTail {
    static let limit = 256 * 1024

    private var data = Data()
    private var total = 0

    mutating func append(_ bytes: UnsafeRawBufferPointer) {
        data.append(contentsOf: bytes)
        total += bytes.count
        if data.count > 2 * Self.limit { data = Data(data.suffix(Self.limit)) }
    }

    func text(redactor: AgentRunRedactor) -> (text: String, droppedBytes: Int) {
        var kept = data.suffix(Self.limit)
        if kept.count < total {
            // The first line may start inside a secret that no longer matches a pattern.
            kept = kept.firstIndex(of: 10).map { kept[($0 + 1)...] } ?? Data()
        }
        return (redactor.redact(String(decoding: kept, as: UTF8.self)), total - kept.count)
    }

    func lastLine(redactor: AgentRunRedactor) -> String? {
        text(redactor: redactor).text.split(whereSeparator: \.isNewline).last.map(String.init)
    }
}

// Numbers, redacts and bounds events before anything outside the runner sees them.
struct AgentRunRecorder {
    static let limit = 1024 * 1024

    let id: AgentRunRequest.ID
    let redactor: AgentRunRedactor
    // The events.jsonl content.
    private(set) var log = Data()
    private(set) var dropped = 0
    private var sequence = 0
    private let encoder = AgentRunFiles.encoder

    init(id: AgentRunRequest.ID, redactor: AgentRunRedactor) {
        self.id = id
        self.redactor = redactor
    }

    mutating func record(
        _ kind: AgentRunEvent.Kind, from source: AgentRunEvent.Source, at time: Date = Date()
    ) -> AgentRunEvent {
        sequence += 1
        let event = AgentRunEvent(
            id: id, sequence: sequence, time: time, source: source, kind: kind.mapText { redactor.excerpt($0) })
        if let line = try? encoder.encode(event), log.count + line.count < Self.limit {
            log.append(line)
            log.append(10)
        } else {
            dropped += 1
        }
        return event
    }
}

// Best effort. Unknown credential formats pass through.
struct AgentRunRedactor: Sendable {
    static let marker = "[redacted]"
    static let textLimit = 4 * 1024

    // ICU repeats `[set]*` in constant space, while `+` and possessive forms can overflow on long input.
    private static let patterns: [(NSRegularExpression, String)] = [
        (#"(?i)(authorization["']?\s*[:=]\s*["']?(?:(?:basic|bearer|token)\s\s*)?)[^\s"',][^\s"',]*"#, "$1" + marker),
        (#"(?i)\b(bearer\s\s*)[a-z0-9+/._~=-]{16}[a-z0-9+/._~=-]*"#, "$1" + marker),
        (#"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]*\.[A-Za-z0-9_-]*\.[A-Za-z0-9_.-]*"#, marker),
        (
            #"(?<![A-Za-z0-9])(?:sk-|[sr]k_(?:live|test)_|gh[oprsu]_|github_pat_|glpat-|npm_|xox[a-z]-|AIza|ATATT)"#
                + #"[A-Za-z0-9_=-]{16}[A-Za-z0-9_=-]*"#, marker
        ),
        (#"(?<![A-Za-z0-9])(?:AKIA|ASIA)[A-Z0-9]{16}(?![A-Za-z0-9])"#, marker),
        (#"(://)[^\s/@"'][^\s/@"']*@"#, "$1" + marker + "@"),
    ].map { (try! NSRegularExpression(pattern: $0), $1) }

    private static let keyBoundary = try! NSRegularExpression(
        pattern: "-----(BEGIN|END) [A-Z0-9 ]{0,40}PRIVATE KEY(?: BLOCK)?-----")

    private let secrets: [String]

    // Takes the environment given to the agent, which can carry proxy credentials.
    init(environment: [String: String] = [:]) {
        var secrets: Set<String> = []
        for (name, value) in environment where name.lowercased().hasSuffix("_proxy") {
            let address = value.range(of: "://").map { value[$0.upperBound...] } ?? value[...]
            guard let at = address.lastIndex(of: "@") else { continue }
            let user = String(address[..<at])
            for form in [user, user.removingPercentEncoding ?? user] {
                secrets.insert(form)
                secrets.insert(Data(form.utf8).base64EncodedString())
                if let colon = form.firstIndex(of: ":") { secrets.insert(String(form[form.index(after: colon)...])) }
            }
        }
        // Replacing very short values would mangle ordinary text.
        self.secrets = secrets.filter { $0.utf8.count >= 4 }.sorted { $0.utf8.count > $1.utf8.count }
    }

    func redact(_ text: String) -> String {
        var result = Self.redactKeys(text)
        for secret in secrets {
            result = result.replacingOccurrences(of: secret, with: Self.marker, options: .literal)
        }
        for (pattern, replacement) in Self.patterns {
            guard let replaced = Self.replace(pattern, in: result, with: replacement) else { return Self.marker }
            result = replaced
        }
        return result
    }

    // Returns nil if the matcher gave up. NSRegularExpression's own replacement would return the text unchanged.
    private static func replace(_ pattern: NSRegularExpression, in text: String, with template: String) -> String? {
        let source = text as NSString
        var result = ""
        var position = 0
        var failed = false
        pattern.enumerateMatches(
            in: text, options: .reportCompletion, range: NSRange(location: 0, length: source.length)
        ) { match, flags, _ in
            if flags.contains(.internalError) { failed = true }
            guard let match else { return }
            result += source.substring(with: NSRange(position..<match.range.location))
            result += pattern.replacementString(for: match, in: text, offset: 0, template: template)
            position = NSMaxRange(match.range)
        }
        if failed { return nil }
        return position == 0 ? text : result + source.substring(from: position)
    }

    // Redacts the whole text first, since a cut secret might no longer match.
    func excerpt(_ text: String) -> String {
        let text = redact(text)
        guard text.utf8.count > Self.textLimit else { return text }
        let ellipsis = "…"
        var end = text.utf8.index(text.startIndex, offsetBy: Self.textLimit - ellipsis.utf8.count)
        while text.utf8[end] & 0xC0 == 0x80 { text.utf8.formIndex(before: &end) }
        return text[..<end] + ellipsis
    }

    // A key with a missing BEGIN or END line is redacted to the start or end of the text.
    private static func redactKeys(_ text: String) -> String {
        let source = text as NSString
        let boundaries = keyBoundary.matches(in: text, range: NSRange(location: 0, length: source.length))
        var result = ""
        var position = 0
        var inKey = false
        for boundary in boundaries {
            if source.substring(with: boundary.range(at: 1)) == "END" {
                result += marker
                position = NSMaxRange(boundary.range)
                inKey = false
            } else if !inKey {
                result += source.substring(with: NSRange(position..<boundary.range.location))
                position = boundary.range.location
                inKey = true
            }
        }
        return result + (inKey ? marker : source.substring(from: position))
    }
}
