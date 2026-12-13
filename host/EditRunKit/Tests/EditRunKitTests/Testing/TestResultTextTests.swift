import Testing
import Foundation
@testable import EditRunKit

@Suite struct TestResultTextTests {
    func report(failures count: Int, text: String = "Expectation failed: a == b") -> TestEventReport {
        let failures = (0..<count).map {
            TestEventReport.Failure(test: "S/t\($0)", location: "Tests/T.swift:\($0 + 1)", text: text)
        }
        return TestEventReport(passed: 3, failed: count, failures: failures, didFinish: true)
    }

    @Test func countsComeFirstThenEachFailure() throws {
        let text = TestResultText.render(TestEventReport.parse(try TestingFixtures.data("tips-full")))
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.first == "6 passed, 1 failed.")
        #expect(text.contains("SplitTests/roundingBugOnPurpose (Tests/TipTests.swift:21)"))
        #expect(text.contains("split(10, 3) → [4, 3, 3]"))
    }

    @Test func showsAtMostFortyFailuresAndSaysHowManyMore() {
        let text = TestResultText.render(report(failures: 100, text: "x"))
        #expect(text.contains("S/t39 "))
        #expect(!text.contains("S/t40 "))
        #expect(text.hasSuffix("+60 more failures"))
    }

    @Test func staysWithinTheByteBudgetAndCutsOnACharacterBoundary() {
        let text = TestResultText.render(report(failures: 3, text: String(repeating: "é→", count: 3000)))
        #expect(text.utf8.count <= TestResultText.maxBytes)
        #expect(!text.contains("\u{FFFD}"))
        #expect(text.contains("more failures"))
    }

    @Test func aPassingRunIsOneLine() {
        #expect(TestResultText.render(TestEventReport(passed: 4, failed: 0, failures: [], didFinish: true)) == "4 passed, 0 failed.")
    }
}
