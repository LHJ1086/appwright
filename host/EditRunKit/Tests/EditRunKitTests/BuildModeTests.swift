import Testing
import Foundation
@testable import EditRunKit

/// Guest tests (spike): a tests build compiles `Tests/` into the app module and links Swift Testing; an app build never does.
@Suite struct BuildModeTests {
    let env = BuildEnvironment(
        triple: "arm64-apple-ios\(testMinOS)", sdk: "/sdk", resourceDir: "/res", moduleCachePath: "/cache",
        pluginServerPath: "/fw/libSwiftInProcPluginServer.dylib", pluginPath: "/fw",
        linkPlatform: "2", minOS: testMinOS, sdkVersion: "18.0", clangRuntime: "/res/clang_rt.a",
        testingFrameworksPath: "/testing")
    let sources = ["App.swift", "Model.swift", "Tests/TipTests.swift", BuildMode.testMainFileName]
        .map { URL(fileURLWithPath: "/src/\($0)") }

    func frontend(_ mode: BuildMode, env: BuildEnvironment? = nil) throws -> [String] {
        try BuildArgs.frontend(sources: sources, moduleName: "Demo", env: env ?? self.env, output: "/o/out.o", mode: mode)
    }

    @Test func appModeNeverCompilesOrLinksTests() throws {
        let args = try frontend(.app) + BuildArgs.link(objects: ["/o/out.o"], output: "/o/out", env: env, mode: .app)
        #expect(!args.contains { $0.contains("/Tests/") || $0.hasSuffix(BuildMode.testMainFileName) })
        #expect(!args.contains("Testing"))
        #expect(!args.contains("-entry-point-function-name"))
        #expect(!args.contains("/testing"))
        #expect(args.contains("/src/App.swift") && args.contains("/src/Model.swift"))
    }

    @Test func testsModeCompilesTestsAndLinksTesting() throws {
        let fe = try frontend(.tests(filter: nil))
        #expect(fe.contains("/src/Tests/TipTests.swift"))
        #expect(fe.contains("/src/\(BuildMode.testMainFileName)"))
        #expect(fe.containsPair("-F", "/testing"))
        #expect(fe.containsPair("-entry-point-function-name", BuildMode.appEntryPoint))
        let link = BuildArgs.link(objects: ["/o/out.o"], output: "/o/out", env: env, mode: .tests(filter: nil))
        #expect(link.containsPair("-F", "/testing"))
        #expect(link.containsPair("-framework", "Testing"))
        #expect(link.containsPair("-rpath", "@executable_path/Frameworks"))
        #expect(link.suffix(2) == ["-o", "/o/out"])
    }

    @Test func testsModeWithoutTestingFrameworksFailsClosed() throws {
        let bare = BuildEnvironment(triple: env.triple, sdk: env.sdk, resourceDir: env.resourceDir, moduleCachePath: env.moduleCachePath,
                                    pluginServerPath: env.pluginServerPath, pluginPath: env.pluginPath, linkPlatform: env.linkPlatform,
                                    minOS: env.minOS, sdkVersion: env.sdkVersion, clangRuntime: env.clangRuntime)
        #expect(throws: BuildArgsError.testingUnavailable) { try frontend(.tests(filter: nil), env: bare) }
    }

    @Test func theTwoModesHaveDifferentCacheKeys() throws {
        let files = [(name: "App.swift", contents: Data("app".utf8))]
        func key(_ mode: BuildMode) throws -> String {
            let args = try frontend(mode) + BuildArgs.link(objects: ["/o/out.o"], output: "/o/out", env: env, mode: mode)
            return SourceDigest.compute(files: files, salt: args)
        }
        #expect(try key(.app) != key(.tests(filter: nil)))
    }

    @Test func snapshotIncludesTestsFolderOnlyInTestsMode() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BuildModeTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        let p = try store.create(name: "Tips")
        let tests = store.directory(p.id).appendingPathComponent(BuildMode.testsFolder)
        try FileManager.default.createDirectory(at: tests, withIntermediateDirectories: true)
        try Data("import Testing".utf8).write(to: tests.appendingPathComponent("TipTests.swift"))

        let app = try store.snapshotSources(of: p.id, to: root.appendingPathComponent("app"), mode: .app)
        #expect(!app.contains { $0.path.contains("/\(BuildMode.testsFolder)/") })
        let withTests = try store.snapshotSources(of: p.id, to: root.appendingPathComponent("tests"), mode: .tests(filter: nil))
        #expect(withTests.map(\.lastPathComponent).contains("TipTests.swift"))
        #expect(withTests.count == app.count + 1)
    }
}

private extension Array where Element == String {
    func containsPair(_ flag: String, _ value: String) -> Bool {
        indices.contains { self[$0] == flag && $0 + 1 < count && self[$0 + 1] == value }
    }
}
