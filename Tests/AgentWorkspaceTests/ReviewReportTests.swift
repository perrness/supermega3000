import Foundation
import Testing

@testable import AgentWorkspace

struct ReviewReportTests {
    private func parse(_ text: String) throws -> JUnitResults { try JUnitResults.parse(Data(text.utf8)) }

    @Test func countsCasesNotClaimsInSwiftTestingOutput() throws {
        // Swift Testing 2084 --xunit-output counts two executed cases plus one skip.
        let report = try parse(
            """
            <?xml version="1.0" encoding="UTF-8"?>
            <testsuites>
              <testsuite name="TestResults" errors="0" tests="2" failures="1" skipped="1" time="0.000662792">
                <testcase classname="ReportProbeTests.Sample" name="good()" time="9.1209e-05" />
                <testcase classname="ReportProbeTests.Sample" name="later()"><skipped>needs a lab</skipped></testcase>
                <testcase classname="ReportProbeTests.Sample" name="bad()" time="0.00038725">
                  <failure message="Expectation failed: actual == 4 (error): not &lt;equal&gt; &amp; mismatched" />
                </testcase>
              </testsuite>
            </testsuites>
            """)
        #expect(report.counts.tests == 3 && report.counts.skipped == 1 && report.counts.failures == 1)
        #expect(report.uncertain && report.outcome.contains("Failures"))
        #expect(report.exceptions.last?.contains("not <equal> & mismatched") == true)
        #expect(report.exceptions.first?.contains("later()") == true)
        #expect(report.unmarked.count == 1 && report.unmarked.first?.contains("good()") == true)
        let disabled = try parse(
            """
            <testsuites>
              <testsuite name="TestResults" errors="0" tests="0" failures="0" skipped="1" time="0.000266458">
                <testcase classname="ReportProbeTests.Sample" name="later()"><skipped>needs a lab</skipped></testcase>
              </testsuite>
            </testsuites>
            """)
        #expect(disabled.uncertain && disabled.counts.tests == 1 && disabled.outcome.contains("Not run"))
    }

    @Test func reportsFilteredScopeAndTimingWithoutClaimingCoverage() throws {
        let filtered = try parse(
            """
            <testsuites>
              <testsuite name="TestResults" errors="0" tests="1" failures="0" skipped="0" time="0.000411">
                <testcase classname="ReportProbeTests.Sample" name="good()" time="8.8708e-05" />
              </testsuite>
            </testsuites>
            """)
        #expect(filtered.unmarked == ["TestResults / ReportProbeTests.Sample / good() · 8.8708e-05 s"])
        #expect(filtered.outcome == "No failures reported in this file")
        let many = (1...110).map { "<testcase name='case\($0)'/>" }.joined()
        let bounded = try parse("<testsuite tests='110'>\(many)</testsuite>")
        #expect(bounded.counts.tests == 110 && bounded.unmarked.count == 100)
    }

    @Test func preservesErrorsAndSkippedTestsButNotLogs() throws {
        let report = try parse(
            """
            <testsuites tests="3" failures="0" errors="1" skipped="1">
              <testsuite name="first" tests="1" timestamp="2026-12-15T14:30:00Z" time="1.4">
                <properties><property name="ignored" value="private"/></properties>
                <testcase name="server"><error type="timeout"><![CDATA[private trace]]></error></testcase>
                <system-out>all tests passed</system-out>
              </testsuite>
              <testsuite name="other" tests="2">
                <testcase name="active"/><testcase name="hardware"><skipped message="not attached"/></testcase>
              </testsuite>
            </testsuites>
            """)
        #expect(report.counts.errors == 1 && report.counts.skipped == 1 && !report.uncertain)
        #expect(report.suites.joined().contains("2026-12-15T14:30:00Z"))
        #expect(report.exceptions.joined().contains("timeout") && !report.exceptions.joined().contains("private"))
        let empty = try parse("<testsuite tests='0'/>")
        let skipped = try parse("<testsuite tests='1'><testcase name='later'><skipped/></testcase></testsuite>")
        let partial = try parse("<testsuite tests='100'><testcase name='one'/></testsuite>")
        let one = try parse("<testsuite tests='1'><testcase name='one'/></testsuite>")
        #expect(empty.outcome.contains("No tests") && skipped.outcome.contains("Not run"))
        #expect(partial.uncertain && partial.outcome != one.outcome)
    }

    @Test func rejectsUnsupportedAndIncompleteDocumentsInsteadOfPublishingAPrefix() throws {
        let root = "<testsuite tests='1'><testcase name='one'>"
        let end = "</testcase></testsuite>"
        for sample in [
            root, root + end + "<other/>", root + "<flakyFailure/>" + end, root + "<error/><failure/>" + end,
            root + "<skipped/><failure/>" + end, root + "failed" + end, "<html/>",
            "<testsuite tests='1'><testcase name='a' status='notrun'/></testsuite>",
            "<testsuite tests='1'><testcase name='a' time='nan'/></testsuite>",
            "<!DOCTYPE testsuite [<!ENTITY a SYSTEM 'file:///absent'>]>" + root + "&a;" + end,
            "<?xml version='1.0' encoding='UTF-16'?>" + root + end,
        ] {
            #expect(throws: WorkspaceError.self) { try parse(sample) }
        }
        #expect(throws: WorkspaceError.self) { try JUnitResults.parse(Data(repeating: 65, count: 1024 * 1024 + 1)) }
    }

    @Test func losingReplacingOrRedirectingAnImportInvalidatesItsSource() throws {
        let fixture = try GitFixture()
        let source = fixture.root.appendingPathComponent("one.xml")
        let report = "<testsuite tests='1'><testcase name='one'/></testsuite>"
        try Data(report.utf8).write(to: source)
        let imported = try ReviewReport(url: source, snapshot: "observation")
        #expect(imported.matchesSource())
        try Data(report.replacingOccurrences(of: "one", with: "two").utf8).write(to: source)
        #expect(!imported.matchesSource())
        try FileManager.default.removeItem(at: source)
        #expect(!imported.matchesSource())
        let other = fixture.root.appendingPathComponent("else.xml")
        try Data(report.utf8).write(to: other)
        try FileManager.default.createSymbolicLink(at: source, withDestinationURL: other)
        #expect(!imported.matchesSource())
        #expect(throws: WorkflowError.self) { try ReviewReport(url: source, snapshot: "observation") }
    }
}
