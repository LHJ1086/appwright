#if DEBUG
import EditRunKit
import Foundation

/// Guest tests spike (`-tests-e2e app|tests [-tests-e2e-touch]`): one build of the bundled
/// `Samples/tests` project through the real `BuildService`, in app or tests mode. The project is kept between launches
/// so the module cache stays warm; `-tests-e2e-touch` appends a comment to Model.swift so the build isn't skipped.
/// Writes `Documents/tests-e2e/<mode>.json` (the outcome and the guest's path), then the app exits.
/// `-tests-e2e-rounds <n>` (with `-tests-e2e tests`) instead alternates n touched app and tests builds in this one process,
/// as an editing user would, and writes `rounds.json` with each build's compile+link ms.
/// `scripts/sim-tests-e2e.sh` installs and runs the guest.
struct TestsE2E {
    static let flag = "-tests-e2e"
    static let projectName = "Tests E2E"
    /// `-tests-e2e-sample <name>` picks `Samples/<name>` (default `tests`); each sample gets its own project.
    static let sampleFlag = "-tests-e2e-sample"

    let mode: BuildMode
    let modeName: String
    let touch: Bool
    var rounds: Int? = nil
    var sample = "tests"

    static func fromLaunchArguments(_ args: [String]) -> TestsE2E? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        let sample = args.firstIndex(of: sampleFlag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } ?? "tests"
        guard sample.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return nil }
        switch args[i + 1] {
        case "app": return TestsE2E(mode: .app, modeName: "app", touch: args.contains("-tests-e2e-touch"), sample: sample)
        case "tests":
            let rounds = args.firstIndex(of: "-tests-e2e-rounds").flatMap { args.indices.contains($0 + 1) ? Int(args[$0 + 1]) : nil }
            return TestsE2E(mode: .tests, modeName: "tests", touch: args.contains("-tests-e2e-touch"), rounds: rounds,
                            sample: sample)
        default: return nil
        }
    }

    struct Record: Encodable {
        let mode: String
        let status: String
        let message: String?
        let appPath: String?
        let bundleId: String?
        let phases: [PhaseTiming]
        let diagnostics: [Diagnostic]
        let runDirectory: String?
        let setupError: String?
        /// The project's LastBuild (finish time and summary) before and after this build.
        var lastBuildBefore: String? = nil
        var lastBuildAfter: String? = nil
    }

    private static func lastBuildStamp(_ store: ProjectStore, _ id: UUID) -> String {
        guard let last = try? store.lastBuild(id) else { return "none" }
        return "\(last.finishedAt.timeIntervalSince1970) \(last.summary)"
    }

    struct Round: Encodable { let app: Int; let tests: Int; let appStatus: String; let testsStatus: String }

    /// Compile + link ms of one touched build in this process.
    private func timedBuild(_ mode: BuildMode, paths: BuildPaths, service: BuildService) async throws -> (Int, String) {
        let id = try TestsE2E(mode: mode, modeName: "", touch: true)
            .prepareProject(store: ProjectStore(root: paths.projectsRoot), samples: paths.resources.appendingPathComponent("Samples/tests"))
        let outcome = await service.build(projectID: id, buildNumber: Int(Date().timeIntervalSince1970) % 100_000, mode: mode)
        let ms = outcome.phases.filter { [.frontend, .link].contains($0.phase) }.reduce(0) { $0 + $1.milliseconds }
        return (Int(ms), outcome.status.rawValue)
    }

    func run() async {
        let paths = BuildPaths.live()
        if let rounds {
            let service = BuildService(paths: paths)
            var out: [Round] = []
            for _ in 0..<rounds {
                guard let app = try? await timedBuild(.app, paths: paths, service: service),
                      let tests = try? await timedBuild(mode, paths: paths, service: service) else { break }
                out.append(Round(app: app.0, tests: tests.0, appStatus: app.1, testsStatus: tests.1))
            }
            let dir = Runner.live().documents.appendingPathComponent("tests-e2e")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? JSONEncoder().encode(out).write(to: dir.appendingPathComponent("rounds.json"), options: .atomic)
            return
        }
        let out = Runner.live().documents.appendingPathComponent("tests-e2e")
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let record: Record
        do {
            let store = ProjectStore(root: paths.projectsRoot)
            let id = try prepareProject(store: store, samples: paths.resources.appendingPathComponent("Samples/\(sample)"))
            let before = Self.lastBuildStamp(store, id)
            let outcome = await BuildService(paths: paths).build(projectID: id, buildNumber: Int(Date().timeIntervalSince1970) % 100_000, mode: mode)
            record = Record(mode: modeName, status: outcome.status.rawValue, message: outcome.message, appPath: outcome.guest?.appPath,
                            bundleId: outcome.guest?.bundleId, phases: outcome.phases, diagnostics: outcome.diagnostics,
                            runDirectory: outcome.runDirectory, setupError: nil,
                            lastBuildBefore: before, lastBuildAfter: Self.lastBuildStamp(store, id))
        } catch {
            record = Record(mode: modeName, status: "setupFailed", message: nil, appPath: nil, bundleId: nil, phases: [],
                            diagnostics: [], runDirectory: nil, setupError: "\(error)")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(record).write(to: out.appendingPathComponent("\(modeName).json"), options: .atomic)
    }

    /// The sample's top-level files become the project's only files; its `Tests/` folder is copied as is.
    fileprivate func prepareProject(store: ProjectStore, samples: URL) throws -> UUID {
        let fm = FileManager.default
        let name = sample == "tests" ? Self.projectName : "\(Self.projectName) \(sample)"
        var project = try store.list().projects.first { $0.name == name } ?? store.create(name: name)
        // Tests run only on the SDK the Testing component belongs to; a project made before multi-SDK is on 27.2.
        let testing = SDKCatalog.testing.sdkVersion
        if project.build.sdkVersion != testing {
            var settings = project.build
            settings.sdkVersion = testing
            project = try store.setBuildSettings(project.id, settings)
        }
        let dir = store.directory(project.id)
        let files = try fm.contentsOfDirectory(atPath: samples.path).filter { $0.hasSuffix(".swift") }.sorted()
        // Exactly the sample's files: a template's App.swift left beside a main.swift sample would be a second entry.
        let sources = try files.map { name in
            let text = try String(contentsOf: samples.appendingPathComponent(name), encoding: .utf8)
            return (name: name, contents: touch && name == "Model.swift" ? text + "// touch \(Date().timeIntervalSince1970)\n" : text)
        }
        try store.replaceSources(of: project.id, with: sources)
        let tests = dir.appendingPathComponent(BuildMode.testsFolder)
        try? fm.removeItem(at: tests)
        try fm.copyItem(at: samples.appendingPathComponent(BuildMode.testsFolder), to: tests)
        return project.id
    }
}
#endif
