import Testing
import Foundation
@testable import EditRunKit

/// The spike's sample run (`samples/tests`): 6 tests pass, `roundingBugOnPurpose` fails at TipTests.swift:21.
enum TestingFixtures {
    static func data(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "jsonl", subdirectory: "Fixtures/Testing"))
        return try Data(contentsOf: url)
    }
}

@Suite struct TestEventReportTests {
    @Test func countsPassedAndFailedTestFunctions() throws {
        let report = TestEventReport.parse(try TestingFixtures.data("tips-full"))
        #expect(report.passed == 6)
        #expect(report.failed == 1)
        #expect(report.didFinish)
        #expect(report.runningTest == nil)
        #expect(report.runnerError == nil)
    }

    @Test func aFailureHasItsTestNameProjectLocationAndCapturedValues() throws {
        let failure = try #require(TestEventReport.parse(try TestingFixtures.data("tips-full")).failures.first)
        #expect(failure.test == "SplitTests/roundingBugOnPurpose")
        #expect(failure.location == "Tests/TipTests.swift:21")
        #expect(failure.text.contains("Expectation failed: split(10, 3) == [3,3,3]"))
        #expect(failure.text.contains("split(10, 3) → [4, 3, 3]"))
    }

    /// A run cut off mid-test (a hang or a crash): the stream ends with a half-written line.
    @Test func aTruncatedStreamNamesTheTestThatWasRunning() throws {
        let report = TestEventReport.parse(try TestingFixtures.data("tips-hang"))
        #expect(!report.didFinish)
        #expect(report.runningTest == "mainRunLoopTimerFires")
    }

    @Test func theGeneratedMainsRunnerErrorRecordIsReported() {
        let line = #"{"kind":"appwrightRunnerError","message":"tests unavailable: no Swift Testing entry point"}"#
        let report = TestEventReport.parse(Data((line + "\n").utf8))
        #expect(report.runnerError == "tests unavailable: no Swift Testing entry point")
    }

    @Test func anEmptyStreamIsAnUnfinishedRunWithNoTests() {
        let report = TestEventReport.parse(Data())
        #expect(report.passed == 0 && report.failed == 0 && !report.didFinish)
    }

    private func stream(_ records: [String]) -> Data { Data((records.joined(separator: "\n") + "\n").utf8) }

    private static let suiteRecord = #"{"kind":"test","payload":{"kind":"suite","id":"M.Suite"}}"#
    private static let runEnded = #"{"kind":"event","payload":{"kind":"runEnded"}}"#
    private static func issue(testID: String?) -> String {
        let id = testID.map { #","testID":"\#($0)""# } ?? ""
        return #"{"kind":"event","payload":{"kind":"issueRecorded","issue":{"isFailure":true,"isKnown":false},"messages":[{"text":"boom"}]\#(id)}}"#
    }

    /// A failing suite `init` or trait error is recorded against the suite, not a test function.
    @Test func anIssueRecordedAgainstASuiteIsAFailure() {
        let report = TestEventReport.parse(stream([Self.suiteRecord, Self.issue(testID: "M.Suite"), Self.runEnded]))
        #expect(report.failed == 1)
        #expect(report.failures.count == 1)
    }

    @Test func anIssueWithNoTestIDIsStillAFailure() {
        let report = TestEventReport.parse(stream([Self.issue(testID: nil), Self.runEnded]))
        #expect(report.failed == 1)
        #expect(report.failures.first?.text == "boom")
    }
}
