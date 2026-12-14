import Foundation

public enum SDKLocatorError: Error, Equatable, Sendable {
    case notInstalled(String)
}

/// Where each SDK lives. The device SDK comes from `Application Support/SDK/<name>-<version>`
/// when its manifest matches the pinned index, else from a bundled `SDK/<name>` (dev builds
/// only). Unpinned SDKs (the simulator SDK) always come from the bundle.
public struct SDKLocator: Sendable {
    public enum Status: Equatable, Sendable {
        case installed(URL, version: String, bytes: Int)
        /// An SDK for a different toolchain is installed; the pinned one is needed.
        case outdated(version: String)
        case missing
    }

    public static let bundledVersion = "bundled"

    public let sdkRoot: URL
    public let bundleResources: URL
    private let pin: @Sendable (String) -> SDKCatalog.Pin?

    public init(sdkRoot: URL, bundleResources: URL, pin: @escaping @Sendable (String) -> SDKCatalog.Pin? = SDKCatalog.newest(sdkName:)) {
        self.sdkRoot = sdkRoot
        self.bundleResources = bundleResources
        self.pin = pin
    }

    /// `Application Support/SDK`, where downloaded SDKs are installed.
    public static func defaultRoot(fileManager: FileManager = .default) -> URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("SDK", isDirectory: true)
    }

    public func status(for sdkName: String) -> Status {
        let bundled = bundleResources.appendingPathComponent("SDK/\(sdkName)")
        let hasBundled = FileManager.default.fileExists(atPath: bundled.path)
        guard let pin = pin(sdkName) else { return hasBundled ? .installed(bundled, version: Self.bundledVersion, bytes: 0) : .missing }
        let current = sdkRoot.appendingPathComponent("\(sdkName)-\(pin.sdkVersion)")
        if let manifest = manifest(in: current), manifest.sdkVersion == pin.sdkVersion, manifest.indexSHA256 == pin.indexSHA256 {
            return .installed(current, version: manifest.sdkVersion, bytes: manifest.installedBytes)
        }
        if hasBundled { return .installed(bundled, version: Self.bundledVersion, bytes: 0) }
        let others = ((try? FileManager.default.contentsOfDirectory(at: sdkRoot, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("\(sdkName)-") }
            .compactMap { manifest(in: $0) }
        return others.first.map { .outdated(version: $0.sdkVersion) } ?? .missing
    }

    public func sdkPath(for sdkName: String) throws -> String {
        guard case let .installed(url, _, _) = status(for: sdkName) else { throw SDKLocatorError.notInstalled(sdkName) }
        return url.path
    }

    /// The SDK's own version: the manifest's for a downloaded SDK, else `Version` from the SDK's `SDKSettings.json`
    /// (bundled SDKs). Nil when neither says.
    public func sdkVersion(for sdkName: String) -> String? {
        guard case let .installed(url, version, _) = status(for: sdkName) else { return nil }
        return version == Self.bundledVersion ? Self.sdkVersion(at: url) : version
    }

    /// `Version` from `<sdk>/SDKSettings.json`; nil when the file is missing or isn't the expected JSON.
    public static func sdkVersion(at sdk: URL) -> String? {
        guard let data = try? Data(contentsOf: sdk.appendingPathComponent("SDKSettings.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = json["Version"] as? String, !version.isEmpty else { return nil }
        return version
    }

    private func manifest(in dir: URL) -> SDKManifest? {
        let url = dir.appendingPathComponent(StagingArea.manifestName)
        return (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(SDKManifest.self, from: $0) }
    }
}
