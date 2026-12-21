import Foundation

struct VerificationJUnit: Sendable {
    static let byteLimit = 1024 * 1024

    enum Outcome: String, Sendable {
        case passed = "Passed", failed = "Failed", error = "Error", skipped = "Skipped", unknown = "Unknown"
    }

    struct Test: Identifiable, Sendable {
        struct Identity: Hashable, Sendable {
            let suite: [String]
            let className: String
            let name: String
        }

        let id: Int
        let identity: Identity
        let duration: Double?
        var outcome: Outcome = .passed
        var detail = ""
    }

    struct Suite: Identifiable, Sendable {
        let id: Int
        let names: [String]
        let duration: Double?
        let tests: [Test]
    }

    let suites: [Suite]
    let incomplete: Bool

    init(_ data: Data) throws {
        let invalid = WorkflowError("Malformed, unsupported or oversized JUnit XML.")
        guard data.count <= Self.byteLimit, let text = String(data: data, encoding: .utf8),
            !text.utf8.contains(0), !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY")
        else { throw invalid }
        // XMLParser also sniffs the XML encoding declaration. Only UTF-8 is accepted.
        if let declaration = text.firstMatch(of: /^(?:\u{FEFF})?<\?xml\s[^?]*\?>/),
            let encoding = declaration.output.firstMatch(of: /encoding\s*=\s*['"]([^'"]+)['"]/),
            encoding.1.lowercased() != "utf-8"
        {
            throw invalid
        }
        let parser = XMLParser(data: data)
        let reader = JUnitReader()
        parser.externalEntityResolvingPolicy = .never
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), !reader.invalid, reader.elements.isEmpty else { throw invalid }
        suites = reader.suites.sorted { $0.id < $1.id }
        incomplete = reader.incomplete || suites.allSatisfy { $0.tests.isEmpty }
    }
}

private final class JUnitReader: NSObject, XMLParserDelegate {
    private struct OpenSuite {
        let id: Int
        let names: [String]
        let duration: Double?
        let counts: [String: Int]
        var totals = ["tests": 0, "failures": 0, "errors": 0, "skipped": 0]
        var tests: [VerificationJUnit.Test] = []
    }

    private var openSuites: [OpenSuite] = []
    private var aggregate: [String: Int] = [:]
    private var totals = ["tests": 0, "failures": 0, "errors": 0, "skipped": 0]
    private var nextSuite = 0
    private var seenCases = 0
    private var elementCount = 0
    private var test: VerificationJUnit.Test?
    private var detailDepth: Int?
    private var unsupportedStatus = false
    private(set) var elements: [String] = []
    private(set) var suites: [VerificationJUnit.Suite] = []
    private(set) var incomplete = false
    private(set) var invalid = false

    func parser(
        _ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
        qualifiedName: String?, attributes: [String: String]
    ) {
        let parent = elements.last
        elements.append(name)
        elementCount += 1
        guard elements.count <= 32, elementCount <= 12_000,
            parent != nil || ["testsuite", "testsuites"].contains(name)
        else {
            reject(parser)
            return
        }

        switch (name, parent) {
        case ("testsuites", nil):
            aggregate = counts(attributes)
        case ("testsuite", nil), ("testsuite", "testsuites"), ("testsuite", "testsuite"):
            guard nextSuite < 200, test == nil, let title = identifier(attributes["name"]) else {
                reject(parser)
                return
            }
            openSuites.append(
                OpenSuite(
                    id: nextSuite, names: (openSuites.last?.names ?? []) + [title],
                    duration: duration(attributes["time"]), counts: counts(attributes)))
            nextSuite += 1
        case ("testcase", "testsuite"):
            guard test == nil, let suite = openSuites.last, seenCases < 1_000,
                let name = identifier(attributes["name"]),
                let className = identifier(attributes["classname"] ?? suite.names.last)
            else {
                reject(parser)
                return
            }
            unsupportedStatus = attributes["status"].map { !["run", "passed"].contains($0.lowercased()) } ?? false
            test = .init(
                id: seenCases, identity: .init(suite: suite.names, className: className, name: name),
                duration: duration(attributes["time"]))
            seenCases += 1
        case ("failure", "testcase"), ("error", "testcase"), ("skipped", "testcase"):
            guard test?.outcome == .passed else {
                reject(parser)
                return
            }
            test?.outcome = name == "failure" ? .failed : name == "error" ? .error : .skipped
            detailDepth = elements.count
            let metadata = [attributes["type"], attributes["message"]].compactMap { $0 }.joined(separator: " · ")
            append(metadata.isEmpty ? "" : metadata + "\n")
        case ("failure", "testsuite"), ("error", "testsuite"):
            incomplete = true
        case ("system-out", "testcase"), ("system-err", "testcase"), ("properties", "testcase"):
            break
        case (_, "testcase"), ("failure", _), ("error", _), ("skipped", _):
            incomplete = true
            if test != nil { unsupportedStatus = true }
        case ("testsuites", _), ("testsuite", _), ("testcase", _):
            reject(parser)
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if detailDepth == elements.count { detailDepth = nil }
        switch name {
        case "testcase":
            guard var test, !openSuites.isEmpty else {
                reject(parser)
                return
            }
            self.test = nil
            if unsupportedStatus {
                incomplete = true
                if test.outcome == .passed { test.outcome = .unknown }
            }
            openSuites[openSuites.count - 1].tests.append(test)
            let key =
                switch test.outcome {
                case .failed: "failures"
                case .error: "errors"
                case .skipped: "skipped"
                case .passed: "passed"
                case .unknown: "unknown"
                }
            totals["tests", default: 0] += 1
            totals[key, default: 0] += 1
            for index in openSuites.indices {
                openSuites[index].totals["tests", default: 0] += 1
                openSuites[index].totals[key, default: 0] += 1
            }
        case "testsuite":
            guard let suite = openSuites.popLast() else {
                reject(parser)
                return
            }
            checkCounts(suite.counts, against: suite.totals)
            suites.append(.init(id: suite.id, names: suite.names, duration: suite.duration, tests: suite.tests))
        case "testsuites":
            checkCounts(aggregate, against: totals)
        default:
            break
        }
        _ = elements.popLast()
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { append(string) }

    func parser(_ parser: XMLParser, foundCDATA bytes: Data) {
        append(String(decoding: bytes, as: UTF8.self))
    }

    private func append(_ text: String) {
        guard detailDepth != nil, let count = test?.detail.utf8.count, count < 4096 else { return }
        test?.detail += String(decoding: text.utf8.prefix(4096 - count), as: UTF8.self)
    }

    private func reject(_ parser: XMLParser) {
        invalid = true
        parser.abortParsing()
    }

    private func identifier(_ value: String?) -> String? {
        guard let value, VerificationRecipe.nonblank(value), value.utf8.count <= 1024 else { return nil }
        return value
    }

    private func duration(_ value: String?) -> Double? {
        guard let value else { return nil }
        guard let seconds = Double(value), seconds.isFinite, seconds >= 0 else {
            incomplete = true
            return nil
        }
        return seconds
    }

    private func counts(_ attributes: [String: String]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for key in ["tests", "failures", "errors", "skipped", "disabled"] {
            guard let value = attributes[key] else { continue }
            guard let count = Int(value), count >= 0 else {
                incomplete = true
                continue
            }
            counts[key] = count
        }
        return counts
    }

    private func checkCounts(_ expected: [String: Int], against actual: [String: Int]) {
        if expected.contains(where: { actual[$0.key, default: 0] != $0.value }) { incomplete = true }
    }
}
