import Foundation

/// The hidden tests that judge whether a logic prompt's app got the math right (D5). Each oracle prompt names a
/// function signature; after the agent finishes, the eval writes the oracle into `Tests/`, runs only its suite, and
/// removes it again, so the agent never sees it and the project is left as the agent made it.
public struct EvalOracle: Equatable, Sendable {
    /// One suite name for every oracle: the filter the eval runs, unlikely to clash with an agent's own types.
    public static let suiteName = "AppwrightEvalOracle"
    public static let path = "\(BuildMode.testsFolder)/\(suiteName).swift"

    public let path: String
    public let source: String

    /// The oracle for `prompt`, or nil for a prompt that only gets the launch check.
    public static func oracle(for prompt: String) -> EvalOracle? {
        sources[prompt].map { EvalOracle(path: path, source: $0) }
    }

    /// Removes oracles a killed eval left behind (the runner deletes its own in a `defer`, which a kill skips), and
    /// returns how many. A file at the oracle's path is removed only when it is still exactly an oracle's source.
    @discardableResult
    public static func sweepLeftovers(in store: ProjectStore) -> Int {
        let oracles = Set(sources.values)
        return store.list().projects.filter { project in
            guard let text = try? store.read(path: path, in: project.id), oracles.contains(text) else { return false }
            return (try? store.delete(path: path, in: project.id)) != nil
        }.count
    }

    static let splitBillPrompt = """
    A bill splitter: enter the bill, a tip percentage and the number of people, and show what each person pays. \
    Put the math in `func splitBill(totalCents: Int, tipPercent: Int, people: Int) -> [Int]`: it returns each \
    person's share in cents, the tip is rounded to the nearest cent (halves round up), the shares add up exactly to \
    the bill plus tip, any leftover cents go to the first people, and it returns an empty array when people is less than 1.
    """

    static let recurringDatesPrompt = """
    A reminder planner: pick a start date and a repeat rule (daily, weekly or monthly) and list the next five dates. \
    Put the date math in `func nextOccurrences(from start: Date, rule: String, count: Int, calendar: Calendar) -> [Date]`: \
    rule is "daily", "weekly" or "monthly"; the first date is start itself; a monthly rule that starts on the 29th to \
    31st falls on the last day of a shorter month and returns to the original day after it; an unknown rule or a \
    count below 1 returns an empty array.
    """

    private static let sources: [String: String] = [
        splitBillPrompt: #"""
        import Testing

        @Suite struct AppwrightEvalOracle {
            @Test func anEvenBillSplitsEvenly() {
                #expect(splitBill(totalCents: 10_000, tipPercent: 20, people: 4) == [3_000, 3_000, 3_000, 3_000])
            }
            @Test func leftoverCentsGoToTheFirstPeople() {
                #expect(splitBill(totalCents: 1_000, tipPercent: 0, people: 3) == [334, 333, 333])
            }
            @Test func aHalfCentTipRoundsUp() {
                #expect(splitBill(totalCents: 1_050, tipPercent: 15, people: 2) == [604, 604])
            }
            @Test func noPeopleMeansNoShares() {
                #expect(splitBill(totalCents: 1_000, tipPercent: 10, people: 0).isEmpty)
            }
        }
        """#,
        recurringDatesPrompt: #"""
        import Foundation
        import Testing

        @Suite struct AppwrightEvalOracle {
            private var calendar: Calendar {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = TimeZone(identifier: "UTC")!
                return calendar
            }
            private func day(_ year: Int, _ month: Int, _ day: Int) -> Date {
                calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 9))!
            }

            @Test func dailyCrossesTheMonth() {
                #expect(nextOccurrences(from: day(2026, 1, 30), rule: "daily", count: 3, calendar: calendar)
                        == [day(2026, 1, 30), day(2026, 1, 31), day(2026, 2, 1)])
            }
            @Test func weeklyStepsSevenDays() {
                #expect(nextOccurrences(from: day(2026, 1, 1), rule: "weekly", count: 2, calendar: calendar)
                        == [day(2026, 1, 1), day(2026, 1, 8)])
            }
            @Test func monthlyClampsToShortMonthsAndComesBack() {
                #expect(nextOccurrences(from: day(2026, 1, 31), rule: "monthly", count: 4, calendar: calendar)
                        == [day(2026, 1, 31), day(2026, 2, 28), day(2026, 3, 31), day(2026, 4, 30)])
            }
            @Test func anUnknownRuleOrNoCountGivesNothing() {
                #expect(nextOccurrences(from: day(2026, 1, 1), rule: "yearly", count: 3, calendar: calendar).isEmpty)
                #expect(nextOccurrences(from: day(2026, 1, 1), rule: "daily", count: 0, calendar: calendar).isEmpty)
            }
        }
        """#,
    ]
}
