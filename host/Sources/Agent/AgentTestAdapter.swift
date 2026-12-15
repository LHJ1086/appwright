import EditRunKit
import Foundation

/// Lets the agent's `test` tool build and run tests through the app's real build pipeline and runtime (`TestRun`'s
/// builder and launcher). A tests build leaves the app's last build alone, and a tests guest installs in its own
/// slot; but a launch still stops whatever guest is running (one at a time), so `runTests` reports when it did.
@MainActor
final class AgentTestAdapter: TestBuilding, TestLaunching {
    typealias Guest = BuildOutcome

    private let model: ProjectBuildModel
    /// The tests launch this adapter started, once the launcher has numbered it.
    private var launchID: Int?
    /// `terminate()` came before the launch had an ID: stop it as soon as it gets one.
    private var stopRequested = false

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
        case .needsRestart, .busy, .setupFailed, .sdkMissing:
            return .unavailable(outcome.message ?? outcome.status.rawValue)
        }
    }

    func runTests(_ guest: BuildOutcome, filter: String?, onStarted: @escaping @Sendable () -> Void) async -> TestGuestEnd {
        launchID = nil
        // Not reset here: a stop that arrived just before this call must still reach the launch. It resets after.
        defer { launchID = nil; stopRequested = false }
        return await model.launchTests(build: guest, filter: filter, onLaunchID: { [weak self] id in
            guard let self else { return }
            launchID = id
            if stopRequested { Task { await self.model.stopTests(launchID: id) } }
        }, onStarted: onStarted)
    }

    /// Stops only this adapter's tests launch, never the latest launch (which may be the user's own app).
    func terminate() async {
        guard let launchID else { stopRequested = true; return }
        await model.stopTests(launchID: launchID)
    }
}
