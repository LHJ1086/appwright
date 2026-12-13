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

    public init(resources: URL, frameworks: URL, sdks: SDKLocator) {
        self.resources = resources
        self.frameworks = frameworks
        self.sdks = sdks
    }

    public func sdkPath(for platform: BuildPlatform) throws -> String {
        try sdks.sdkPath(for: platform.sdkName)
    }

    /// The deployment target for this platform: the phone's iOS (the runtime's on the simulator), capped at the
    /// installed SDK. `deviceOS` is passed in so the one resolution feeds the triple, link, plist and prompt.
    public func resolveTarget(platform: BuildPlatform, deviceOS: OperatingSystemVersion) -> GuestTarget.Resolved {
        GuestTarget.resolve(platform: platform, deviceOS: deviceOS, sdkVersion: sdks.sdkVersion(for: platform.sdkName))
    }

    /// The compile and link environment; throws `SDKLocatorError.notInstalled` without the SDK.
    public func environment(platform: BuildPlatform, minOS: String, sdkVersion: String, moduleCache: URL,
                            compilerID: String) throws -> BuildEnvironment {
        let device = platform == .device
        let res = resources.appendingPathComponent("ResourceDir").path
        let testing = testingDirectory
        return BuildEnvironment(
            triple: device ? "arm64-apple-ios\(minOS)" : "arm64-apple-ios\(minOS)-simulator",
            sdk: try sdkPath(for: platform), resourceDir: res, moduleCachePath: moduleCache.path,
            pluginServerPath: frameworks.appendingPathComponent("libSwiftInProcPluginServer.dylib").path,
            pluginPath: frameworks.path, linkPlatform: device ? "ios" : "ios-simulator", minOS: minOS, sdkVersion: sdkVersion,
            clangRuntime: "\(res)/\(device ? "libclang_rt.ios.a" : "libclang_rt.iossim.a")", compilerID: compilerID,
            testingFrameworksPath: FileManager.default.fileExists(atPath: testing.appendingPathComponent("Testing.framework").path)
                ? testing.path : nil)
    }

    /// Spike: Swift Testing's runtime, bundled in simulator builds (scripts/spike/stage-testing.sh). Phase 1 fetches the
    /// device copy with the SDK.
    public static let testingFolder = "Testing"

    /// Where Swift Testing's runtime is staged for tests builds (it may be absent).
    public var testingDirectory: URL { resources.appendingPathComponent(Self.testingFolder) }
}
