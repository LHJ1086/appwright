import Testing
import Foundation
@testable import EditRunKit

/// `TestRun` with a fake builder, launcher, locator and clock: nothing compiles, launches or really waits.
@Suite struct TestRunTests {
    actor Calls {
        var builds = 0, launches = 0, terminations = 0
        var sleeps: [Duration] = []
        var filters: [String?] = []
        func built() { builds += 1 }
        func launched(_ filter: String?) { launches += 1; filters.append(filter) }
        func terminated() { terminations += 1 }
        func slept(_ duration: Duration) { sleeps.append(duration) }
    }

    /// Opens once; every wait before or after returns then.
    actor Gate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func open() { isOpen = true; waiters.forEach { $0.resume() }; waiters = [] }
    }

    struct FakeLocator: TestingLocating {
        let availability: TestingAvailability
        func locate(projectID: UUID) async -> TestingAvailability { availability }
    }

    struct FakeBuilder: TestBuilding {
        let outcome: TestBuildOutcome<String>
        let calls: Calls
        func buildTests(projectID: UUID) async -> TestBuildOutcome<String> { await calls.built(); return outcome }
    }

    struct FakeLauncher: TestLaunching {
        let end: TestGuestEnd
        /// The guest runs until it is terminated (a hang).
        var hangs = false
        /// `terminate()` is called but the guest never goes away (exit never confirmed).
        var ignoresTerminate = false
        let calls: Calls
        let gate = Gate()
        func runTests(_ guest: String, filter: String?, onStarted: @escaping @Sendable () -> Void) async -> TestGuestEnd {
            await calls.launched(filter)
            onStarted()
            if hangs { await gate.wait() }
            return end
        }
        func terminate() async { await calls.terminated(); if !ignoresTerminate { await gate.open() } }
    }

    /// A clock whose budget sleep ends at once (the budget runs out immediately); the exit grace never runs out.
    static func instantSleep(_ calls: Calls) -> @Sendable (Duration) async throws -> Void {
        { duration in
            guard duration == TestRun<FakeBuilder, FakeLauncher>.budget else { return try await endlessSleep(duration) }
            await calls.slept(duration)
        }
    }

    /// A clock where every sleep ends at once: the budget and the exit grace both run out.
    static let allInstantSleep: @Sendable (Duration) async throws -> Void = { _ in }

    /// The events of `tips-full` with every test record removed: what a filter that matches nothing leaves.
    static func noTestsEvents() throws -> Data {
        let lines = try TestingFixtures.data("tips-full").split(separator: UInt8(ascii: "\n")).filter { line in
            let payload = (try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])?["payload"] as? [String: Any]
            return payload?["kind"] as? String == "runEnded"
        }
        return Data(lines.joined(separator: [UInt8(ascii: "\n")]))
    }

    /// A clock whose sleeps never end (the budget never runs out); cancellation ends them.
    static let endlessSleep: @Sendable (Duration) async throws -> Void = { _ in
        for await _ in AsyncStream<Void>(Void.self, bufferingPolicy: .unbounded, { _ in }) {}
        throw CancellationError()
    }

    static let phases = TestLaunchPhases(installMs: 120, signMs: 900, launchMs: 300)
    static let installed = FakeLocator(availability: .installed(URL(fileURLWithPath: "/sdk/testing")))

    func run(locator: FakeLocator = installed, build: TestBuildOutcome<String> = .built("guest"), end: TestGuestEnd,
             hangs: Bool = false, sleep: (@Sendable (Duration) async throws -> Void)? = nil,
             filter: String? = nil, calls: Calls) async throws -> TestRunResult {
        let launcher = FakeLauncher(end: end, hangs: hangs, calls: calls)
        let testRun = TestRun(locator: locator, builder: FakeBuilder(outcome: build, calls: calls), launcher: launcher,
                              sleep: sleep ?? Self.endlessSleep)
        return try await testRun.run(projectID: UUID(), filter: filter)
    }

    @Test func aFinishedRunReportsCountsAndFailureText() async throws {
        let calls = Calls()
        let end = TestGuestEnd(kind: .exited(code: 1), events: try TestingFixtures.data("tips-full"), phases: Self.phases)
        let result = try await run(end: end, filter: "SplitTests", calls: calls)
        #expect(result.outcome == .failed)
        #expect(result.text.hasPrefix("6 passed, 1 failed."))
        #expect(result.text.contains("[4, 3, 3]"))
        #expect(result.phases == Self.phases)
        #expect(await calls.filters == ["SplitTests"])
        #expect(await calls.terminations == 0)
    }

    @Test func aRunPastTheBudgetIsTerminatedAndNamesTheRunningTest() async throws {
        let calls = Calls()
        let end = TestGuestEnd(kind: .exited(code: nil), events: try TestingFixtures.data("tips-hang"), phases: Self.phases)
        let result = try await run(end: end, hangs: true, sleep: Self.instantSleep(calls), calls: calls)
        #expect(result.outcome == .timedOut)
        #expect(result.text.hasPrefix("Timed out after 30 s in mainRunLoopTimerFires."))
        #expect(await calls.terminations == 1)
        #expect(await calls.sleeps == [TestRun<FakeBuilder, FakeLauncher>.budget])
    }

    @Test func aCrashNamesTheRunningTestAndTheCrash() async throws {
        let calls = Calls()
        let crash = GuestCrashSummary(kind: .signal, signal: 11, name: "SIGSEGV", reason: "bad access")
        let end = TestGuestEnd(kind: .crashed(crash), events: try TestingFixtures.data("tips-hang"), phases: Self.phases)
        let result = try await run(end: end, calls: calls)
        #expect(result.outcome == .crashed)
        #expect(result.text.contains("crashed in mainRunLoopTimerFires"))
        #expect(result.text.contains("SIGSEGV"))
    }

    /// A guest that exits on its own looks like a crash to the launcher; a finished event stream still stands.
    @Test func aFinishedRunStandsEvenIfTheProcessEndLooksLikeACrash() async throws {
        let end = TestGuestEnd(kind: .crashed(nil), events: try TestingFixtures.data("tips-full"), phases: Self.phases)
        let result = try await run(end: end, calls: Calls())
        #expect(result.outcome == .failed)
        #expect(result.text.hasPrefix("6 passed, 1 failed."))
    }

    @Test func exitCode2IsTestsUnavailable() async throws {
        let end = TestGuestEnd(kind: .exited(code: 2), events: nil, phases: Self.phases)
        let result = try await run(end: end, calls: Calls())
        #expect(result.outcome == .unavailable)
        #expect(result.text.hasPrefix("tests unavailable:"))
    }

    /// Under LiveContainer the exit code isn't visible; the generated main's error record says the same thing.
    @Test func theRunnerErrorRecordIsTestsUnavailable() async throws {
        let line = #"{"kind":"appwrightRunnerError","message":"tests unavailable: no Swift Testing entry point"}"#
        let end = TestGuestEnd(kind: .exited(code: nil), events: Data(line.utf8), phases: Self.phases)
        let result = try await run(end: end, calls: Calls())
        #expect(result.outcome == .unavailable)
        #expect(result.text == "tests unavailable: no Swift Testing entry point")
    }

    @Test(arguments: [TestingAvailability.missing, .mismatch(found: "6.3", want: "6.4.2")])
    func noTestSupportIsUnavailableAndNeverBuilds(_ availability: TestingAvailability) async throws {
        let calls = Calls()
        let end = TestGuestEnd(kind: .exited(code: 0), events: nil, phases: Self.phases)
        let result = try await run(locator: FakeLocator(availability: availability), end: end, calls: calls)
        #expect(result.outcome == .unavailable)
        #expect(result.text.hasPrefix("tests unavailable:"))
        #expect(await calls.builds == 0)
        #expect(await calls.launches == 0)
    }

    @Test func aFailedBuildNeverLaunches() async throws {
        let calls = Calls()
        let diagnostic = Diagnostic(file: "Tests/TipTests.swift", line: 3, column: 1, severity: .error, message: "nope")
        let end = TestGuestEnd(kind: .exited(code: 0), events: nil, phases: Self.phases)
        let result = try await run(build: .failed([diagnostic]), end: end, calls: calls)
        #expect(result.outcome == .buildFailed)
        #expect(result.diagnostics == [diagnostic])
        #expect(await calls.launches == 0)
    }

    @Test func aLaunchThatFailsIsReportedWithItsReason() async throws {
        let end = TestGuestEnd(kind: .launchFailed("sign failed"), events: nil, phases: Self.phases)
        let result = try await run(end: end, calls: Calls())
        #expect(result.outcome == .launchFailed)
        #expect(result.text.contains("sign failed"))
    }

    /// The user opened an app (or something else launched) mid-run: that's not a crash in their tests.
    @Test func aRunInterruptedByAnotherLaunchSaysToRunTestAgain() async throws {
        let end = TestGuestEnd(kind: .interrupted, events: try TestingFixtures.data("tips-hang"), phases: Self.phases)
        let result = try await run(end: end, calls: Calls())
        #expect(result.outcome == .interrupted)
        #expect(result.text == TestRunResult.interruptedText)
    }

    /// A project on an SDK without Testing is turned away by its own SDK before anything builds.
    @Test func aProjectWhoseSDKHasNoTestingIsUnavailableBeforeAnyBuild() async throws {
        let calls = Calls()
        let pin = SDKCatalog.Pin(sdkName: "iphoneos", sdkVersion: "99.0", indexSHA256: String(repeating: "b", count: 64), resourceName: "t")
        let layout = ToolchainLayout(resources: URL(fileURLWithPath: "/nonexistent"), frameworks: URL(fileURLWithPath: "/nonexistent"),
                                     sdks: SDKLocator(sdkRoot: URL(fileURLWithPath: "/nonexistent"), bundleResources: URL(fileURLWithPath: "/nonexistent")),
                                     testingPin: pin)
        let project = UUID()
        let locator = ProjectTestingLocator(layout: layout, platform: .simulator, projectSDK: { $0 == project ? "98.0" : nil })
        let testRun = TestRun(locator: locator, builder: FakeBuilder(outcome: .built("guest"), calls: calls),
                              launcher: FakeLauncher(end: TestGuestEnd(kind: .exited(code: 0), events: nil, phases: Self.phases), calls: calls),
                              sleep: Self.endlessSleep)
        let result = try await testRun.run(projectID: project, filter: nil)
        #expect(result.outcome == .unavailable)
        #expect(result.text.contains("iOS SDK 98.0") && result.text.contains("iOS SDK 99.0"))
        #expect(await calls.builds == 0)
    }

    @Test func aFinishedRunWithNoTestsIsNotAPass() async throws {
        let end = TestGuestEnd(kind: .exited(code: 0), events: try Self.noTestsEvents(), phases: Self.phases)
        let result = try await run(end: end, filter: "NoSuchTests", calls: Calls())
        #expect(result.outcome == .noTests)
        #expect(result.text == TestRunResult.noTestsText)
    }

    /// A guest that ignores the kill must not hold the agent's turn forever.
    @Test func aGuestThatNeverExitsAfterTheBudgetStillResolvesAsTimedOut() async throws {
        let calls = Calls()
        let launcher = FakeLauncher(end: TestGuestEnd(kind: .exited(code: nil), events: nil, phases: Self.phases),
                                    hangs: true, ignoresTerminate: true, calls: calls)
        let testRun = TestRun(locator: Self.installed, builder: FakeBuilder(outcome: .built("guest"), calls: calls),
                              launcher: launcher, sleep: Self.allInstantSleep)
        let result = try await testRun.run(projectID: UUID(), filter: nil)
        await launcher.gate.open()
        #expect(result.outcome == .timedOut)
        #expect(await calls.terminations == 1)
    }

    @Test func aRunThatStoppedTheUsersAppSaysSo() async throws {
        let end = TestGuestEnd(kind: .exited(code: 1), events: try TestingFixtures.data("tips-full"), phases: Self.phases,
                               stoppedRunningApp: true)
        let result = try await run(end: end, calls: Calls())
        #expect(result.text.hasSuffix(TestRunResult.stoppedAppText))
        #expect(TestRunResult.stoppedAppText == "Stopped your running app to run the tests.")
    }

    @Test func aRunThatLeftTheUsersAppAloneSaysNothing() async throws {
        let end = TestGuestEnd(kind: .exited(code: 1), events: try TestingFixtures.data("tips-full"), phases: Self.phases)
        let result = try await run(end: end, calls: Calls())
        #expect(!result.text.contains("Stopped your running app"))
    }
}
