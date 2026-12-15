import Foundation

public enum BuildPlatform: Sendable {
    case device, simulator

    public var sdkName: String { self == .device ? "iphoneos" : "iphonesimulator" }
}

/// Where the toolchain's inputs live: the bundled resource dir and plugins, and the SDKs the
/// locator resolves (the device SDK is downloaded; the simulator SDK is bundled in dev builds).
public struct ToolchainLayout: Sendable {
    public let resources: URL
    public let frameworks: URL
    public let sdks: SDKLocator
    /// The Swift Testing component's pin: tests run only for projects on its SDK version. Nil: no test support.
    public let testingPin: SDKCatalog.Pin?

    public init(resources: URL, frameworks: URL, sdks: SDKLocator, testingPin: SDKCatalog.Pin? = SDKCatalog.testing) {
        self.resources = resources
        self.frameworks = frameworks
        self.sdks = sdks
        self.testingPin = testingPin
    }

    /// The SDK for a platform. On device `projectSDK` picks the version (nil: the newest installed); the simulator
    /// SDK is bundled and has no versions, so it ignores it.
    public func sdkPath(for platform: BuildPlatform, projectSDK: String? = nil) throws -> String {
        guard platform == .device, let projectSDK else { return try sdks.sdkPath(for: platform.sdkName) }
        return try sdks.sdkPath(sdkName: platform.sdkName, version: projectSDK)
    }

    /// The deployment target for this platform: the phone's iOS (the runtime's on the simulator), capped at the
    /// installed SDK. `deviceOS` is passed in so the one resolution feeds the triple, link, plist and prompt.
    public func resolveTarget(platform: BuildPlatform, deviceOS: OperatingSystemVersion,
                              projectSDK: String? = nil) -> GuestTarget.Resolved {
        let installed = platform == .device && projectSDK != nil
            ? sdks.sdkVersion(sdkName: platform.sdkName, version: projectSDK ?? "")
            : sdks.sdkVersion(for: platform.sdkName)
        return GuestTarget.resolve(platform: platform, deviceOS: deviceOS, sdkVersion: installed)
    }

    /// The compile and link environment; throws `SDKLocatorError.notInstalled` without the SDK.
    public func environment(platform: BuildPlatform, minOS: String, sdkVersion: String, projectSDK: String? = nil,
                            moduleCache: URL, compilerID: String) throws -> BuildEnvironment {
        let device = platform == .device
        let res = resources.appendingPathComponent("ResourceDir").path
        let testingDir: URL? = if let projectSDK, case .installed(let dir) = testing(for: platform, projectSDK: projectSDK) {
            dir
        } else { nil }
        return BuildEnvironment(
            triple: device ? "arm64-apple-ios\(minOS)" : "arm64-apple-ios\(minOS)-simulator",
            sdk: try sdkPath(for: platform, projectSDK: projectSDK), resourceDir: res, moduleCachePath: moduleCache.path,
            pluginServerPath: frameworks.appendingPathComponent("libSwiftInProcPluginServer.dylib").path,
            pluginPath: frameworks.path, linkPlatform: device ? "ios" : "ios-simulator", minOS: minOS, sdkVersion: sdkVersion,
            clangRuntime: "\(res)/\(device ? "libclang_rt.ios.a" : "libclang_rt.iossim.a")", compilerID: compilerID,
            testingFrameworksPath: testingDir?.path, testingSupportPaths: testingDir.map(Self.testingSupportFiles) ?? [])
    }

    /// Swift Testing for a project's SDK. Only the SDK the Testing component belongs to has it: a project on another
    /// SDK is told which one to switch to, and never gets another SDK's runtime. The simulator uses the copy bundled
    /// in dev builds; a phone uses the component downloaded beside its SDK (guest tests step 1a).
    public func testing(for platform: BuildPlatform, projectSDK: String) -> TestingAvailability {
        guard let pin = testingPin else { return .missing(detail: "this build of Appwright has no test support") }
        guard pin.sdkVersion == projectSDK else {
            return .missing(detail: "this app builds with iOS SDK \(projectSDK), which has no test support; "
                + "switch it to iOS SDK \(pin.sdkVersion) in Build Settings to run tests")
        }
        guard platform == .device else {
            guard FileManager.default.fileExists(atPath: testingDirectory.appendingPathComponent("Testing.framework").path)
            else { return .missing(detail: "test support for iOS SDK \(pin.sdkVersion) isn't installed on this device") }
            return .installed(testingDirectory)
        }
        guard let root = sdks.testingDirectory(for: pin) else {
            return .missing(detail: "test support for iOS SDK \(pin.sdkVersion) isn't downloaded yet; "
                + "download it in Settings > Signing & Runtime > iOS SDK > iOS \(pin.sdkVersion)")
        }
        return .installed(root.appendingPathComponent(Self.componentFrameworks))
    }

    /// Where the downloaded component keeps its frameworks, in Apple's platform layout.
    static let componentFrameworks = "Library/Frameworks"

    /// Files a tests build embeds from outside the frameworks folder: Apple's layout keeps the interop dylib in
    /// `usr/lib` beside `Library/`, while the bundled simulator copy is flat and needs none.
    static func testingSupportFiles(frameworks: URL) -> [String] {
        let interop = frameworks.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("usr/lib/lib_TestingInterop.dylib")
        return FileManager.default.fileExists(atPath: interop.path) ? [interop.path] : []
    }

    /// Swift Testing's runtime, bundled in simulator builds (scripts/spike/stage-testing.sh); a phone downloads it.
    public static let testingFolder = "Testing"

    /// Where Swift Testing's runtime is staged for tests builds (it may be absent).
    public var testingDirectory: URL { resources.appendingPathComponent(Self.testingFolder) }
}
