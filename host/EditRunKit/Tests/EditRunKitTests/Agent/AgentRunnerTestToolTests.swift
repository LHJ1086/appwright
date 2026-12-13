import Testing
import Foundation
@testable import EditRunKit

private final class StubBuilder: AgentBuilding, @unchecked Sendable {
    func build(projectID: UUID) async -> AgentBuildResult { .succeeded }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_000)
    var now: Date { lock.withLock { current } }
    func advance(by seconds: Double) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

/// Stands in for the host's `TestRun`: hands out results in order and records each filter it was given.
@MainActor
private final class TestProbe {
    var results: [TestRunResult]
    private(set) var filters: [String?] = []
    var advance: (() -> Void)?
    init(_ results: [TestRunResult]) { self.results = results }
    var handler: AgentTestHandler {
        { [self] filter in
            filters.append(filter)
            advance?()
            return results.isEmpty ? TestRunResult(outcome: .passed, text: "1 passed, 0 failed.") : results.removeFirst()
        }
    }
}

/// Always opens, but lets the test look at the runner while it waits; `cancels` makes the wait end as cancelled.
@MainActor
private final class Gate: AgentForegroundGate {
    private(set) var reasons: [AgentPauseReason] = []
    var onWait: (() -> Void)?
    var cancels = false
    func waitUntilReady(for reason: AgentPauseReason) async throws {
        reasons.append(reason)
        onWait?()
        if cancels { throw CancellationError() }
    }
}

private func call(_ id: String, _ name: String, _ json: String) -> ContentBlock {
    .toolUse(id: id, name: name, input: try? JSONValue.parse(json), rawInput: json)
}
private func tools(_ blocks: ContentBlock...) -> ScriptedBackend.Step {
    .turn(AgentTurn(content: blocks, stopReason: .toolUse, usage: TokenUsage(), servedModel: "claude-opus-5-5"))
}
private let done: ScriptedBackend.Step =
    .turn(AgentTurn(content: [.text("Done.")], stopReason: .endTurn, usage: TokenUsage(), servedModel: "claude-opus-5-5"))

private func results(_ message: AgentMessage?) -> [(id: String, text: String, isError: Bool)] {
    (message?.content ?? []).compactMap { block in
        if case .toolResult(let id, let text, let isError, _, _) = block { (id, text, isError) } else { nil }
    }
}

@MainActor
private func makeRunner(_ steps: [ScriptedBackend.Step], probe: TestProbe?, clock: Clock = Clock(),
                        runApp: AgentRunHandler? = nil, gate: Gate? = nil) throws -> (AgentRunner, ScriptedBackend) {
    let store = ProjectStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("TestTool-\(UUID().uuidString)"))
    let project = try store.create(name: "T")
    let backend = ScriptedBackend(steps)
    let executor = ProjectToolExecutor(store: store, projectID: project.id, builder: StubBuilder(), isKnownSymbol: { _ in true })
    let runner = AgentRunner(backend: backend, executor: executor, model: .opus, clock: { clock.now },
                             runApp: runApp, foregroundGate: gate, test: probe?.handler)
    return (runner, backend)
}

@MainActor @Suite struct AgentRunnerTestToolTests {
    @Test func testNeedsNoBuildAndPassesTheFilterThrough() async throws {
        let probe = TestProbe([TestRunResult(outcome: .failed, text: "1 passed, 1 failed.\n\n✗ evenSplit() (Tests/TipTests.swift:12)\nExpectation failed")])
        let (runner, backend) = try makeRunner([tools(call("t1", "test", #"{"filter":"evenSplit"}"#)), tools(call("t2", "test", "{}")), done], probe: probe)
        await runner.run(prompt: "x")
        #expect(probe.filters == ["evenSplit", nil])
        let first = try #require(results(backend.requests[1].messages.last).first)
        #expect(!first.isError, "failing tests are a result to act on, not a tool error")
        #expect(first.text.hasPrefix("1 passed, 1 failed."))
    }

    @Test func aTestRunLeavesTheLastBuildAloneSoRunStillNeedsABuild() async throws {
        var runs = 0
        let (runner, backend) = try makeRunner([tools(call("t", "test", "{}")), tools(call("r", "run", "{}")), done],
                                               probe: TestProbe([]), runApp: { _ in runs += 1; return AgentAppRunReport(outcome: .running) })
        await runner.run(prompt: "x")
        let run = try #require(results(backend.requests[2].messages.last).first)
        #expect(run.text == AgentAppRunResultText.buildFirst)
        #expect(runs == 0)
    }

    @Test func aTestRunAfterABuildDoesNotMakeRunBuildAgain() async throws {
        var runs = 0
        let (runner, backend) = try makeRunner(
            [tools(call("b", "build", "{}")), tools(call("t", "test", "{}")), tools(call("r", "run", "{}")), done, done],
            probe: TestProbe([]), runApp: { _ in runs += 1; return AgentAppRunReport(outcome: .running) })
        await runner.run(prompt: "x")
        let run = try #require(results(backend.requests[3].messages.last).first)
        #expect(run.text != AgentAppRunResultText.buildFirst)
        #expect(runs >= 1)
    }

    @Test func theTestRunsTimeIsLeftOutOfTheWallTime() async throws {
        let clock = Clock()
        let probe = TestProbe([])
        probe.advance = { clock.advance(by: 25) }
        let (runner, _) = try makeRunner([tools(call("t", "test", "{}")), done], probe: probe, clock: clock)
        await runner.run(prompt: "x")
        #expect(runner.wallTimeSeconds < 1)
    }

    @Test func aFailedTestsBuildReadsLikeAFailedBuild() async throws {
        let diagnostic = Diagnostic(file: "Tests/TipTests.swift", line: 3, column: 5, severity: .error, message: "cannot find 'tip' in scope")
        let probe = TestProbe([TestRunResult(outcome: .buildFailed, text: "", diagnostics: [diagnostic])])
        let (runner, backend) = try makeRunner([tools(call("t", "test", "{}")), done], probe: probe)
        await runner.run(prompt: "x")
        let result = try #require(results(backend.requests[1].messages.last).first)
        #expect(result.isError)
        #expect(result.text == BuildFeedback.failure([diagnostic], source: { _ in nil }))
    }

    @Test func withoutAHandlerTheToolSaysTestsAreUnavailable() async throws {
        let (runner, backend) = try makeRunner([tools(call("t", "test", "{}")), done], probe: nil)
        await runner.run(prompt: "x")
        let result = try #require(results(backend.requests[1].messages.last).first)
        #expect(result.text == AgentRunner.testsUnavailableHere)
    }

    /// The tests guest shows on screen like the app, so `test` waits for the foreground as `run` does, with a
    /// checkpointed resume point that replays the call.
    @Test func testWaitsForTheForegroundFirstAndCanResumeFromThere() async throws {
        let gate = Gate()
        let probe = TestProbe([])
        let (runner, backend) = try makeRunner([tools(call("w", "write_file", #"{"name":"A.swift","contents":"x"}"#),
                                                      call("t", "test", "{}")), done], probe: probe, gate: gate)
        var phaseAtWait: AgentRunner.Phase?
        var pauseAtWait: AgentPause?
        var testsAtWait = -1
        gate.onWait = { phaseAtWait = runner.phase; pauseAtWait = runner.pausePoint; testsAtWait = probe.filters.count }
        await runner.run(prompt: "x")
        #expect(gate.reasons == [.run])
        #expect(phaseAtWait == .paused(.run))
        #expect(testsAtWait == 0)
        guard case .run(let id, let partial)? = pauseAtWait else { Issue.record("no resume point"); return }
        #expect(id == "t")
        #expect(partial.map(\.toolUseID) == ["w"])
        #expect(probe.filters == [nil])
        #expect(runner.pausePoint == nil)
        #expect(results(backend.requests[1].messages.last).map(\.id) == ["w", "t"])
    }

    @Test func aCancelledForegroundWaitNeverRunsTheTests() async throws {
        let gate = Gate()
        gate.cancels = true
        let probe = TestProbe([])
        let (runner, _) = try makeRunner([tools(call("t", "test", "{}")), done], probe: probe, gate: gate)
        await runner.run(prompt: "x")
        #expect(probe.filters.isEmpty)
        #expect(runner.outcome == .cancelled)
    }

    @Test func eachRunLeavesACardWithItsCounts() async throws {
        var report = TestEventReport()
        report.passed = 4
        report.failed = 1
        let probe = TestProbe([TestRunResult(outcome: .failed, text: "4 passed, 1 failed.", report: report)])
        let (runner, _) = try makeRunner([tools(call("t", "test", "{}")), done], probe: probe)
        await runner.run(prompt: "x")
        #expect(runner.log.map(\.kind).contains(.ranTests(passed: 4, failed: 1, outcome: .failed)))
    }
}
