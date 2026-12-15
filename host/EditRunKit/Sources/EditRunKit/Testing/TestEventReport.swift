import Foundation

/// What a tests run's JSONL event stream (Swift Testing's ABI v0 records, written by the generated main) says:
/// counts, failures and, for a run that never finished, the test that was running. Tolerates a half-written last line.
public struct TestEventReport: Equatable, Sendable {
    public struct Failure: Equatable, Sendable {
        /// `Suite/test` (a function without parameters loses its `()`).
        public let test: String
        /// `Tests/TipTests.swift:21`: the project path when the file is in `Tests/`, else the file name.
        public let location: String
        /// The expectation and its captured values, one message per line.
        public let text: String

        public init(test: String, location: String, text: String) {
            self.test = test; self.location = location; self.text = text
        }
    }

    public var passed: Int
    public var failed: Int
    public var failures: [Failure]
    /// The most recently started test function that never ended (a hang or a crash).
    public var runningTest: String?
    /// The stream has Swift Testing's `runEnded` event.
    public var didFinish: Bool
    /// The generated main's `appwrightRunnerError` record: the runner itself failed.
    public var runnerError: String?

    public init(passed: Int = 0, failed: Int = 0, failures: [Failure] = [], runningTest: String? = nil,
                didFinish: Bool = false, runnerError: String? = nil) {
        self.passed = passed; self.failed = failed; self.failures = failures; self.runningTest = runningTest
        self.didFinish = didFinish; self.runnerError = runnerError
    }

    public static func parse(_ data: Data) -> TestEventReport {
        var functions = Set<String>()
        var started: [String] = []
        var ended = Set<String>()
        var failures: [(id: String, failure: Failure)] = []
        var anonymousIssues = 0
        var report = TestEventReport()
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            let payload = record["payload"] as? [String: Any] ?? [:]
            switch (record["kind"] as? String, payload["kind"] as? String) {
            case ("appwrightRunnerError", _):
                report.runnerError = record["message"] as? String ?? "the test runner failed"
            case ("test", "function"):
                if let id = payload["id"] as? String { functions.insert(id) }
            case ("event", "testStarted"):
                if let id = payload["testID"] as? String { started.append(id) }
            case ("event", "testEnded"):
                if let id = payload["testID"] as? String { ended.insert(id) }
            case ("event", "runEnded"):
                report.didFinish = true
            case ("event", "issueRecorded"):
                // Issues recorded against a suite (a failing init, a trait error) or with no test at all still fail the run.
                let testID = payload["testID"] as? String
                if let failure = failure(from: payload, testID: testID) {
                    if testID == nil { anonymousIssues += 1 }
                    failures.append((testID ?? "\u{0}issue\(anonymousIssues)", failure))
                }
            default:
                break
            }
        }
        let endedFunctions = ended.intersection(functions)
        let failedIDs = Set(failures.map(\.id))
        report.failed = failedIDs.count
        report.passed = endedFunctions.subtracting(failedIDs).count
        report.failures = failures.map(\.failure)
        report.runningTest = started.last { functions.contains($0) && !ended.contains($0) }.map(displayName)
        return report
    }

    /// A recorded issue that fails its test (not a known issue or a warning).
    private static func failure(from payload: [String: Any], testID: String?) -> Failure? {
        let issue = payload["issue"] as? [String: Any] ?? [:]
        guard issue["isKnown"] as? Bool != true, issue["isFailure"] as? Bool != false else { return nil }
        let messages = (payload["messages"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
        let source = issue["sourceLocation"] as? [String: Any] ?? [:]
        let line = source["line"] as? Int ?? 0
        return Failure(test: testID.map(displayName) ?? "(outside any test)", location: "\(projectPath(source)):\(line)",
                       text: messages.joined(separator: "\n"))
    }

    /// `Module.Suite/test()/File.swift:5:6` → `Suite/test`.
    static func displayName(_ testID: String) -> String {
        var components = testID.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if let last = components.last, last.split(separator: ":").count == 3, components.count > 1 { components.removeLast() }
        if let dot = components.first?.firstIndex(of: ".") { components[0] = String(components[0][components[0].index(after: dot)...]) }
        if let last = components.last, last.hasSuffix("()") { components[components.count - 1] = String(last.dropLast(2)) }
        return components.joined(separator: "/")
    }

    /// The file as the agent knows it: `Tests/<name>` for a test file, else just its name.
    private static func projectPath(_ source: [String: Any]) -> String {
        let path = (source["filePath"] as? String) ?? (source["fileID"] as? String) ?? "?"
        let url = URL(fileURLWithPath: path)
        let folder = url.deletingLastPathComponent().lastPathComponent
        return folder == BuildMode.testsFolder ? "\(folder)/\(url.lastPathComponent)" : url.lastPathComponent
    }
}
