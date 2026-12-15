import Foundation

/// Whether this device can run tests: Swift Testing's runtime and overlays, as the build links them.
public enum TestingAvailability: Equatable, Sendable {
    /// The folder holding Testing.framework, its overlays and lib_TestingInterop.dylib.
    case installed(URL)
    /// Not on this device (yet). `detail` says why when the source knows, e.g. "test support is downloading".
    case missing(detail: String? = nil)
    /// Present, but for another toolchain than the one this app ships.
    case mismatch(found: String, want: String)

    public static var missing: TestingAvailability { .missing() }

    /// The agent-facing reason a run can't happen; nil when installed.
    public var unavailableReason: String? {
        switch self {
        case .installed: nil
        case .missing(let detail): detail ?? "test support isn't installed on this device"
        case .mismatch(let found, let want): "test support is for Swift \(found), this app needs \(want)"
        }
    }
}

/// Where Testing comes from for one project: its runtime depends on the project's SDK.
public protocol TestingLocating: Sendable {
    func locate(projectID: UUID) async -> TestingAvailability
}

/// The runtime of the project's own SDK (`ToolchainLayout.testing(for:projectSDK:)`); `projectSDK` reads the project's
/// SDK version from its build settings, nil when the project can't be read.
public struct ProjectTestingLocator: TestingLocating {
    let layout: ToolchainLayout
    let platform: BuildPlatform
    let projectSDK: @Sendable (UUID) async -> String?

    public init(layout: ToolchainLayout, platform: BuildPlatform, projectSDK: @escaping @Sendable (UUID) async -> String?) {
        self.layout = layout; self.platform = platform; self.projectSDK = projectSDK
    }

    public func locate(projectID: UUID) async -> TestingAvailability {
        guard let sdk = await projectSDK(projectID) else { return .missing(detail: "the project's settings couldn't be read") }
        return layout.testing(for: platform, projectSDK: sdk)
    }
}

public enum TestBuildOutcome<Guest: Sendable>: Sendable {
    case built(Guest)
    case failed([Diagnostic])
    /// The build couldn't run (busy, setup failed): the reason in plain words.
    case unavailable(String)
}

/// Does a tests build (`BuildMode.tests`) of a project. The host adapts `BuildService`.
public protocol TestBuilding: Sendable {
    associatedtype Guest: Sendable
    func buildTests(projectID: UUID) async -> TestBuildOutcome<Guest>
}

/// Install, sign and launch times of a tests guest, in ms.
public struct TestLaunchPhases: Codable, Equatable, Sendable {
    public var installMs: Double?
    public var signMs: Double?
    public var launchMs: Double?
    public init(installMs: Double? = nil, signMs: Double? = nil, launchMs: Double? = nil) {
        self.installMs = installMs; self.signMs = signMs; self.launchMs = launchMs
    }
}

/// How a tests guest ended, with what it wrote to its event stream.
public struct TestGuestEnd: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// The process ended. `code` is its exit status when the host can see it (not through LiveContainer).
        case exited(code: Int32?)
        case crashed(GuestCrashSummary?)
        case launchFailed(String)
        /// Another launch (the user opening an app, say) replaced the tests guest before it finished.
        case interrupted
    }
    public var kind: Kind
    public var events: Data?
    public var phases: TestLaunchPhases
    /// The launch stopped an app that was running (one guest runs at a time), so the agent can tell the user.
    public var stoppedRunningApp: Bool
    public init(kind: Kind, events: Data?, phases: TestLaunchPhases, stoppedRunningApp: Bool = false) {
        self.kind = kind; self.events = events; self.phases = phases; self.stoppedRunningApp = stoppedRunningApp
    }
}

/// Runs a built tests guest. The host adapts `GuestLauncher`.
public protocol TestLaunching: Sendable {
    associatedtype Guest: Sendable
    /// Installs, signs and launches the guest in test mode, calls `onStarted` once its process is up, and returns when
    /// it has ended. Must return promptly once `terminate()` is called.
    func runTests(_ guest: Guest, filter: String?, onStarted: @escaping @Sendable () -> Void) async -> TestGuestEnd
    /// Stops the running tests guest.
    func terminate() async
}

/// Which of a tests run's racers finished first.
enum TestRunFinish: Sendable { case ended(TestGuestEnd), budgetSpent, exitGraceSpent }

public struct TestRunResult: Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        case passed, failed, crashed, unavailable
        /// The run finished without running a test: a filter that matches nothing, or no tests in `Tests/`.
        case noTests = "no_tests"
        case timedOut = "timed_out"
        case buildFailed = "build_failed"
        case launchFailed = "launch_failed"
        case interrupted
    }
    public static let interruptedText = "Another launch interrupted the tests before they finished. Run test again."
    public static let noTestsText = "No tests ran — check the filter or add tests under Tests/."
    public static let stoppedAppText = "Stopped your running app to run the tests."
    public var outcome: Outcome
    /// What the agent reads (empty for `buildFailed`: the caller reports diagnostics as the build tool does).
    public var text: String
    public var report: TestEventReport?
    public var diagnostics: [Diagnostic]
    public var phases: TestLaunchPhases?

    public init(outcome: Outcome, text: String, report: TestEventReport? = nil, diagnostics: [Diagnostic] = [],
                phases: TestLaunchPhases? = nil) {
        self.outcome = outcome; self.text = text; self.report = report; self.diagnostics = diagnostics; self.phases = phases
    }
}

/// One `test` call: check test support, do a tests build, run it with a time budget, and say what happened.
public struct TestRun<Builder: TestBuilding, Launcher: TestLaunching>: Sendable where Builder.Guest == Launcher.Guest {
    /// How long the tests may run once the guest has started (install and signing don't count).
    public static var budget: Duration { .seconds(30) }
    /// How long after the budget kill the run waits for the guest to be gone before it resolves anyway.
    public static var exitGrace: Duration { .seconds(5) }

    let locator: any TestingLocating
    let builder: Builder
    let launcher: Launcher
    let sleep: @Sendable (Duration) async throws -> Void

    public init(locator: any TestingLocating, builder: Builder, launcher: Launcher,
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.locator = locator; self.builder = builder; self.launcher = launcher; self.sleep = sleep
    }

    /// Throws only `CancellationError`, after stopping a guest that was running.
    public func run(projectID: UUID, filter: String?) async throws -> TestRunResult {
        if let reason = await locator.locate(projectID: projectID).unavailableReason { return Self.unavailable(reason) }
        let guest: Builder.Guest
        switch await builder.buildTests(projectID: projectID) {
        case .built(let built): guest = built
        case .failed(let diagnostics): return TestRunResult(outcome: .buildFailed, text: "", diagnostics: diagnostics)
        case .unavailable(let reason): return Self.unavailable(reason)
        }
        try Task.checkCancellation()
        let (end, timedOut) = await withTaskCancellationHandler {
            await runWithinBudget(guest, filter: filter)
        } onCancel: { [launcher] in
            Task { await launcher.terminate() }
        }
        try Task.checkCancellation()
        return Self.result(end: end, timedOut: timedOut)
    }

    /// The guest's run raced against the budget, which starts when the guest does. A timeout terminates the guest; if
    /// its exit is still not confirmed after `exitGrace`, the run resolves as timed out anyway. The racers are
    /// unstructured so a guest that never returns can't hold the result back.
    private func runWithinBudget(_ guest: Builder.Guest, filter: String?) async -> (TestGuestEnd, timedOut: Bool) {
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let (finishes, finish) = AsyncStream<TestRunFinish>.makeStream()
        let launch = Task { [launcher] in
            let end = await launcher.runTests(guest, filter: filter) { startedContinuation.yield(); startedContinuation.finish() }
            startedContinuation.finish()
            finish.yield(.ended(end))
        }
        let budget = Task { [sleep] in
            var iterator = started.makeAsyncIterator()
            guard await iterator.next() != nil, (try? await sleep(Self.budget)) != nil, !Task.isCancelled else { return }
            finish.yield(.budgetSpent)
        }
        var killers: [Task<Void, Never>] = []
        defer { ([launch, budget] + killers).forEach { $0.cancel() } }
        var timedOut = false
        for await next in finishes {
            switch next {
            case .ended(let end):
                return (end, timedOut)
            case .budgetSpent:
                timedOut = true
                killers.append(Task { [launcher] in await launcher.terminate() })
                killers.append(Task { [sleep] in
                    guard (try? await sleep(Self.exitGrace)) != nil, !Task.isCancelled else { return }
                    finish.yield(.exitGraceSpent)
                })
            case .exitGraceSpent:
                return (TestGuestEnd(kind: .exited(code: nil), events: nil, phases: TestLaunchPhases()), true)
            }
        }
        // The stream only ends when this task is cancelled; `run` then throws.
        return (TestGuestEnd(kind: .interrupted, events: nil, phases: TestLaunchPhases()), timedOut)
    }

    static func unavailable(_ reason: String) -> TestRunResult {
        TestRunResult(outcome: .unavailable, text: reason.hasPrefix("tests unavailable") ? reason : "tests unavailable: \(reason)")
    }

    static func result(end: TestGuestEnd, timedOut: Bool) -> TestRunResult {
        let report = end.events.map(TestEventReport.parse) ?? TestEventReport()
        func make(_ outcome: TestRunResult.Outcome, _ text: String) -> TestRunResult {
            let note = end.stoppedRunningApp ? "\n" + TestRunResult.stoppedAppText : ""
            return TestRunResult(outcome: outcome, text: text + note, report: report, phases: end.phases)
        }
        if let error = report.runnerError { return unavailable(error) }
        let where_ = report.runningTest.map { " in \($0)" } ?? ""
        if timedOut {
            let seconds = Int(budget.components.seconds)
            return make(.timedOut, "Timed out after \(seconds) s\(where_).\n" + TestResultText.render(report))
        }
        switch end.kind {
        case .launchFailed(let reason):
            return make(.launchFailed, "The tests couldn't launch: \(reason)")
        case _ where report.didFinish:
            // A finished run stands, whatever happened as the process went away.
            if report.failed > 0 { return make(.failed, TestResultText.render(report)) }
            return report.passed == 0 ? make(.noTests, TestRunResult.noTestsText) : make(.passed, TestResultText.render(report))
        case .interrupted:
            return make(.interrupted, TestRunResult.interruptedText)
        case .exited(code: 2):
            return unavailable("the test runner failed to start")
        case .crashed(let crash):
            return make(.crashed, crashText(crash, where_: where_) + "\n" + TestResultText.render(report))
        case .exited:
            return make(.crashed, "The tests ended early\(where_) without finishing the run.\n" + TestResultText.render(report))
        }
    }

    private static func crashText(_ crash: GuestCrashSummary?, where_: String) -> String {
        guard let crash else { return "The tests crashed\(where_)." }
        let what = [crash.name, crash.reason].filter { !$0.isEmpty }.joined(separator: ": ")
        return "The tests crashed\(where_)" + (what.isEmpty ? "." : ": \(what)")
    }
}
