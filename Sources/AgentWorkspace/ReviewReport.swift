import Foundation

struct ReviewReport: Sendable {
    let id = UUID()
    let url: URL
    let imported = Date()
    let snapshot: String
    let digest: String
    let results: JUnitResults

    init(url: URL, snapshot: String) throws {
        let bytes = try Self.read(url)
        self.url = url
        self.snapshot = snapshot
        digest = WorkflowText.hash(bytes)
        results = try JUnitResults.parse(bytes)
    }

    func matchesSource() -> Bool {
        guard let data = try? Self.read(url) else { return false }
        return WorkflowText.hash(data) == digest
    }

    private static func read(_ url: URL) throws -> Data {
        guard url.isFileURL, url.pathExtension.lowercased() == "xml", !url.pathComponents.contains("..") else {
            throw WorkspaceError("Choose one local JUnit XML file.")
        }
        return try WorkflowDirectory.readFile(url.path, name: "Test report", limit: JUnitResults.limit)
    }
}

struct JUnitResults: Sendable {
    static let limit = 1024 * 1024

    struct Counts: Sendable {
        var tests = 0
        var failures = 0
        var errors = 0
        var skipped = 0

        func agrees(with fields: [String: String]) -> Bool {
            for (key, number) in [("tests", tests), ("failures", failures), ("errors", errors), ("skipped", skipped)] {
                if let value = fields[key], Int(value) != number { return false }
            }
            return true
        }
    }

    var counts = Counts()
    var suites: [String] = []
    var exceptions: [String] = []
    var unmarked: [String] = []
    var uncertain = false

    var outcome: String {
        if counts.errors + counts.failures > 0 { return "Failures or errors reported" }
        if counts.tests > 0 && counts.tests == counts.skipped { return "Not run · all observed cases skipped" }
        if uncertain { return "Partial or inconsistent report" }
        if counts.tests == 0 { return "No tests reported" }
        if counts.skipped > 0 { return "Partial · some skipped" }
        return "No failures reported in this file"
    }

    static func parse(_ bytes: Data) throws -> JUnitResults {
        guard bytes.count <= limit, !bytes.contains(0), var xml = String(data: bytes, encoding: .utf8),
            bytes.range(of: Data("<!DOCTYPE".utf8)) == nil, bytes.range(of: Data("<!ENTITY".utf8)) == nil
        else { throw WorkspaceError("Use UTF-8 XML without DTDs or entities, at most 1 MiB.") }
        if xml.first == "\u{FEFF}" { xml.removeFirst() }
        if xml.hasPrefix("<?xml"), let end = xml.range(of: "?>") {
            let header = xml[..<end.lowerBound].lowercased()
            if header.contains("encoding"), header.firstMatch(of: /encoding\s*=\s*["']utf-8["']/) == nil {
                throw WorkspaceError("Only UTF-8 XML is supported.")
            }
        }
        let parser = XMLParser(data: bytes)
        parser.externalEntityResolvingPolicy = .never
        parser.shouldResolveExternalEntities = false
        let reader = JUnitReader()
        parser.delegate = reader
        guard parser.parse(), parser.parserError == nil, reader.valid, reader.stack.isEmpty else {
            throw WorkspaceError(
                "Invalid or unsupported JUnit XML. Use flat suites, named cases and standard outcomes.")
        }
        return reader.results
    }
}

// A deliberately small grammar. Never treat an unfamiliar child (e.g. flakyFailure) as a passing case.
private final class JUnitReader: NSObject, XMLParserDelegate {
    var results = JUnitResults()
    var stack: [String] = []
    var valid = true
    private var root: [String: String] = [:]
    private var suite: [String: String] = [:]
    private var counts = JUnitResults.Counts()
    private var test = ""
    private var outcome: String?
    private var elements = 0

    private func reject(_ parser: XMLParser) {
        valid = false
        parser.abortParsing()
    }

    private func display(_ value: String) -> String {
        let text = String(value.unicodeScalars.prefix(320))
        return ReviewFile.display(text) + (text.utf8.count < value.utf8.count ? "…" : "")
    }

    private func duration(_ time: String?) -> String? {
        guard let time else { return "" }
        guard let seconds = Double(time), seconds.isFinite, seconds >= 0 else { return nil }
        return " · \(display(time)) s"
    }

    func parser(
        _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
        attributes fields: [String: String]
    ) {
        elements += 1
        guard elements <= 20_000, fields.count <= 32, stack.count < 5 else { return reject(parser) }
        let parent = stack.last
        switch name {
        case "testsuites", "testsuite":
            guard parent == nil || (parent == "testsuites" && name == "testsuite"),
                results.suites.count < 128, let elapsed = duration(fields["time"])
            else { return reject(parser) }
            let known = [
                "name", "tests", "errors", "failures", "skipped", "time", "timestamp", "hostname", "package",
                "id", "assertions", "file",
            ]
            if !fields.keys.allSatisfy(known.contains) { results.uncertain = true }
            var label = display(fields["name"] ?? (name == "testsuite" ? "Unnamed suite" : "Report"))
            if let timestamp = fields["timestamp"] { label += " · " + display(timestamp) }
            label += elapsed
            if name == "testsuites" {
                root = fields
                if !fields.isEmpty { results.suites.append(label) }
            } else {
                results.suites.append(label)
                suite = fields
                counts = JUnitResults.Counts()
            }
        case "testcase":
            guard parent == "testsuite", let value = fields["name"],
                !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, results.counts.tests < 5000,
                fields.keys.allSatisfy(["name", "classname", "time", "assertions", "file", "line"].contains),
                let elapsed = duration(fields["time"])
            else { return reject(parser) }
            let parts = [suite["name"], fields["classname"], value].compactMap { $0.map(display) }
            test = parts.joined(separator: " / ") + elapsed
            outcome = nil
            counts.tests += 1
            results.counts.tests += 1
        case "error", "failure", "skipped":
            guard parent == "testcase", outcome == nil else { return reject(parser) }
            outcome = name
            switch name {
            case "error":
                counts.errors += 1
                results.counts.errors += 1
            case "failure":
                counts.failures += 1
                results.counts.failures += 1
            default:
                counts.skipped += 1
                results.counts.skipped += 1
            }
            if results.exceptions.count < 100 {
                let message = (fields["message"] ?? fields["type"]).map { ": " + display($0) } ?? ""
                results.exceptions.append("\(name.capitalized) · \(test)\(message)")
            }
        case "system-out", "system-err", "properties":
            guard parent == "testcase" || parent == "testsuite" else { return reject(parser) }
        case "property":
            guard parent == "properties" else { return reject(parser) }
        default: return reject(parser)
        }
        stack.append(name)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard stack.popLast() == name else { return reject(parser) }
        if name == "testcase", outcome == nil, results.unmarked.count < 100 {
            results.unmarked.append(test)
        } else if name == "testsuite" {
            // Some producers (including Swift Testing) exclude skipped cases from "tests".
            if suite["tests"] == nil || !counts.agrees(with: suite) { results.uncertain = true }
        } else if name == "testsuites", !results.counts.agrees(with: root) {
            results.uncertain = true
        }
    }

    private var acceptsText: Bool {
        guard let name = stack.last else { return false }
        return ["failure", "error", "skipped", "system-out", "system-err", "property"].contains(name)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if !acceptsText && !string.allSatisfy(\.isWhitespace) { reject(parser) }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        if !acceptsText { reject(parser) }
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        reject(parser)
    }
}
