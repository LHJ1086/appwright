import Foundation

/// The `test` tool's text for the agent: counts first, then each failure, capped like the run tool's log tail.
public enum TestResultText {
    public static let maxFailures = 40
    public static let maxBytes = 4096
    /// A failure is shown cut short rather than dropped only when at least this much room is left for it.
    static let minPartialBytes = 160

    public static func render(_ report: TestEventReport) -> String {
        let header = "\(report.passed) passed, \(report.failed) failed."
        var text = header
        var shown = 0
        // Room for the "+N more failures" line, whatever N turns out to be.
        let trailerBytes = "\n\n+\(report.failures.count) more failures".utf8.count
        for failure in report.failures.prefix(maxFailures) {
            let block = "\n\n✗ \(failure.test) (\(failure.location))\n\(failure.text)"
            let isLast = shown + 1 == report.failures.count
            if text.utf8.count + block.utf8.count + (isLast ? 0 : trailerBytes) <= maxBytes {
                text += block
                shown += 1
                continue
            }
            let room = maxBytes - text.utf8.count - trailerBytes - "…".utf8.count
            if room >= minPartialBytes {
                // Cut short, so the agent still sees what failed; it still counts among the ones not shown.
                text += prefix(block, bytes: room) + "…"
            }
            break
        }
        let hidden = report.failures.count - shown
        if hidden > 0 { text += "\n\n+\(hidden) more failures" }
        return text
    }

    /// The longest prefix of `string` that fits in `bytes` of UTF-8 and ends on a character boundary.
    static func prefix(_ string: String, bytes: Int) -> String {
        var result = ""
        var used = 0
        for character in string {
            let size = String(character).utf8.count
            guard used + size <= bytes else { break }
            result.append(character)
            used += size
        }
        return result
    }
}
