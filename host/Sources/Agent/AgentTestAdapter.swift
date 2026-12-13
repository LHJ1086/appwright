import EditRunKit
import Foundation

/// Lets the agent's `test` tool build and run tests through the app's real build pipeline and runtime (`TestRun`'s
/// builder and launcher). Tests builds and launches never touch the app's last build or Run state.
@MainActor
final class AgentTestAdapter: TestBuilding, TestLaunching {
    typealias Guest = BuildOutcome

    private let model: ProjectBuildModel

    init(model: ProjectBuildModel) { self.model = model }

    func buildTests(projectID: UUID) async -> TestBuildOutcome<BuildOutcome> {
        guard let outcome = await model.buildTests(projectID: projectID) else {
            return .unavailable(model.notice ?? "Another build is running.")
        }
        switch outcome.status {
        case .succeeded:
            return .built(outcome)
        case .compileFailed, .linkFailed, .packageFailed, .dependencyFailed:
            let errors = outcome.diagnostics.filter { $0.severity == .error }
            return errors.isEmpty ? .unavailable(outcome.message ?? "The tests build failed.") : .failed(outcome.diagnostics)
        case .needsRestart, .busy, .setupFailed:
            return .unavailable(outcome.message ?? outcome.status.rawValue)
        }
    }

    func runTests(_ guest: BuildOutcome, filter: String?, onStarted: @escaping @Sendable () -> Void) async -> TestGuestEnd {
        await model.launchTests(build: guest, filter: filter, onStarted: onStarted)
    }

    func terminate() async { await model.stopTests() }
}
