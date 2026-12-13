import Foundation

/// Runs the project's tests for the `test` tool. The host closes over the project and its `TestRun`.
public typealias AgentTestHandler = @MainActor (_ filter: String?) async throws -> TestRunResult

extension AgentRunner {
    static let testsUnavailableHere = "Tests can't run here. Check the logic by reading the code, or with run."

    /// The `test` tool: no build needed first, and the app's last build and edit state stay as they were. Its time is
    /// left out of the wall time like `run`'s. Nil when the request was cancelled.
    func testTool(filter: String?) async -> (text: String, isError: Bool)? {
        guard let runTests else { return (Self.testsUnavailableHere, false) }
        phase = .tool(name: AgentTools.testName)
        let started = clock()
        runStartedAt = started
        let result: TestRunResult
        do { result = try await runTests(filter) } catch is CancellationError {
            endRun(since: started, tool: AgentTools.testName)
            return nil
        } catch {
            endRun(since: started, tool: AgentTools.testName)
            return ("The tests could not run: \(error.localizedDescription)", true)
        }
        endRun(since: started, tool: AgentTools.testName)
        if Task.isCancelled { return nil }
        switch result.outcome {
        case .buildFailed:
            return (executor.buildFailureText(result.diagnostics), true)
        case .passed, .failed, .crashed, .timedOut, .unavailable, .launchFailed:
            return (result.text, false)
        }
    }
}
