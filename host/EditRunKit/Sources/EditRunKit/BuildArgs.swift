import Foundation

public enum BuildArgsError: Error, Equatable, LocalizedError {
    case noSources
    /// A tests build needs Swift Testing's frameworks, which this install doesn't have.
    case testingUnavailable
    public var errorDescription: String? {
        switch self {
        case .noSources: "The project has no .swift files to build."
        case .testingUnavailable: "Tests are unavailable: Swift Testing isn't installed."
        }
    }
}

/// Everything the arg builders need from the runtime environment (paths are plain strings).
public struct BuildEnvironment: Equatable, Sendable {
    public let triple, sdk, resourceDir, moduleCachePath: String
    public let pluginServerPath, pluginPath: String
    public let linkPlatform, minOS, sdkVersion, clangRuntime: String
    /// Identifies the exact compiler that wrote `.swiftmodule` files; a cache-key input for package builds only.
    public let compilerID: String
    /// The folder holding Testing.framework, _Testing_Foundation.framework and lib_TestingInterop.dylib; nil when absent.
    public let testingFrameworksPath: String?
    /// Testing runtime files outside that folder that a tests build also embeds (the interop dylib in Apple's layout).
    public let testingSupportPaths: [String]

    public init(triple: String, sdk: String, resourceDir: String, moduleCachePath: String,
                pluginServerPath: String, pluginPath: String,
                linkPlatform: String, minOS: String, sdkVersion: String, clangRuntime: String,
                compilerID: String = ToolchainInfo.swiftVersion, testingFrameworksPath: String? = nil,
                testingSupportPaths: [String] = []) {
        self.triple = triple; self.sdk = sdk; self.resourceDir = resourceDir
        self.moduleCachePath = moduleCachePath
        self.pluginServerPath = pluginServerPath; self.pluginPath = pluginPath
        self.linkPlatform = linkPlatform; self.minOS = minOS
        self.sdkVersion = sdkVersion; self.clangRuntime = clangRuntime
        self.compilerID = compilerID
        self.testingFrameworksPath = testingFrameworksPath
        self.testingSupportPaths = testingSupportPaths
    }
}

public enum ToolchainInfo {
    /// The vendored frontend's version. `.swiftmodule` files are only valid for the exact compiler that wrote them, so
    /// this must change with every toolchain bump.
    public static let swiftVersion = "swiftlang-6.4.2.1.9"

    /// The cache identity of the exact compiler: its version plus the stamps of everything it is built from. The frontend
    /// offers no version call, so a toolchain bump that forgets `swiftVersion` still changes the stamps (the app's version,
    /// its binary, the toolchain resources and frameworks) and so every cached module's key.
    public static func compilerID(stamps: [String]) -> String { ([swiftVersion] + stamps).joined(separator: "|") }

    /// Bundle version, then the stamps of the app binary, the toolchain resources and the toolchain frameworks.
    public static func stamps(info: [String: Any], executable: URL?, resources: URL?, frameworks: URL?) -> [String] {
        ["\(info["CFBundleShortVersionString"] ?? "")/\(info["CFBundleVersion"] ?? "")",
         fileStamp(executable), fileStamp(resources), fileStamp(frameworks)]
    }

    /// Modification time and size of `url`; `-` when it can't be read.
    public static func fileStamp(_ url: URL?) -> String {
        guard let url, let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return "-" }
        return "\((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)/\(a[.size] as? Int ?? 0)"
    }
}

public enum BuildArgs {
    /// Whole-module frontend invocation: all files are plain inputs (no `-primary-file`), which is
    /// what `swiftc -wmo -###` emits for the frontend (verified: no extra WMO flag is added).
    public static func frontend(sources: [URL], moduleName: String, env: BuildEnvironment,
                                output: String, importPaths: [String] = [], extraFlags: [String] = [],
                                settings: BuildSettings = .default, mode: BuildMode = .app) throws -> [String] {
        let sources = mode.isTests ? sources : sources.filter { !BuildMode.isTestOnly($0) }
        guard !sources.isEmpty else { throw BuildArgsError.noSources }
        var testFlags: [String] = []
        if mode.isTests {
            guard let testing = env.testingFrameworksPath else { throw BuildArgsError.testingUnavailable }
            testFlags = ["-F", testing, "-entry-point-function-name", BuildMode.appEntryPoint]
        }
        var args = ["-c"] + sources.map(\.path)
        args += ["-target", env.triple, "-sdk", env.sdk, "-resource-dir", env.resourceDir,
                 "-module-name", moduleName, settings.optimization == .release ? "-O" : "-Onone",
                 "-swift-version", String(settings.swiftMode.rawValue)]
        if settings.effectiveConcurrency != .minimal { args.append("-strict-concurrency=\(settings.effectiveConcurrency.rawValue)") }
        args += ["-module-cache-path", env.moduleCachePath,
                 "-diagnostic-style", "llvm", "-no-color-diagnostics",
                 // swiftc's driver passes this; the bare frontend defaults it off, hiding SwiftUI overlays (VideoPlayer, Map).
                 "-enable-cross-import-overlays"]
        args += settings.customFlags.flatMap { ["-D", $0] }
        // Only the app's own main.swift makes this a top-level-code module; a test file named main.swift doesn't.
        if !sources.contains(where: { $0.lastPathComponent == "main.swift" && !BuildMode.isTestOnly($0) }) {
            args.append("-parse-as-library")
        }
        args += importPaths.flatMap { ["-I", $0] }
        args += extraFlags + testFlags
        args += ["-in-process-plugin-server-path", env.pluginServerPath, "-plugin-path", env.pluginPath]
        args += ["-o", output]
        return args
    }

    /// One library module of a Swift package: emits `moduleOut` and `objectOut` from a single frontend call.
    /// `importPaths` are the directories holding the `.swiftmodule` of each dependency, in dependency order.
    public static func module(sources: [URL], moduleName: String, swiftVersion: Int, settings: [String],
                              importPaths: [String], env: BuildEnvironment,
                              objectOut: String, moduleOut: String) throws -> [String] {
        guard !sources.isEmpty else { throw BuildArgsError.noSources }
        var args = ["-c"] + sources.map(\.path)
        args += ["-parse-as-library", "-target", env.triple, "-sdk", env.sdk, "-resource-dir", env.resourceDir,
                 "-module-name", moduleName, "-Onone", "-swift-version", String(swiftVersion),
                 "-module-cache-path", env.moduleCachePath,
                 "-diagnostic-style", "llvm", "-no-color-diagnostics", "-enable-cross-import-overlays"]
        args += importPaths.flatMap { ["-I", $0] }
        args += settings
        args += ["-emit-module-path", moduleOut, "-o", objectOut]
        return args
    }

    public static func link(object: String, output: String, env: BuildEnvironment) -> [String] {
        link(objects: [object], output: output, env: env)
    }

    /// A tests build also links Swift Testing, found in the guest's own `Frameworks/` at run time.
    public static func link(objects: [String], output: String, env: BuildEnvironment, mode: BuildMode = .app) -> [String] {
        let testing = mode.isTests ? env.testingFrameworksPath.map {
            ["-F", $0, "-framework", "Testing", "-rpath", "@executable_path/Frameworks"]
        } ?? [] : []
        return ["-arch", "arm64", "-platform_version", env.linkPlatform, env.minOS, env.sdkVersion,
         "-syslibroot", env.sdk, "-L\(env.sdk)/usr/lib/swift", "-rpath", "/usr/lib/swift"]
            + objects + testing + ["-lSystem", env.clangRuntime, "-fixup_chains",
         "-headerpad_max_install_names", "-adhoc_codesign", "-o", output]
    }
}
