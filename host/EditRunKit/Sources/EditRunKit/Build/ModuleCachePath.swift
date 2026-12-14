import Foundation

/// Where a build's Swift module cache lives. It holds modules compiled against one SDK, so each SDK version
/// gets its own folder: `caches/ModuleCache-<target>-<sdkVersion>`.
public enum ModuleCachePath {
    public static func url(caches: URL, target: String, sdkVersion: String) -> URL {
        caches.appendingPathComponent("ModuleCache-\(target)-\(safe(sdkVersion))", isDirectory: true)
    }

    /// The version comes from a project manifest, so anything that isn't a plain name character can't reach the path.
    private static func safe(_ version: String) -> String {
        String(version.unicodeScalars.map { scalar in
            scalar.isASCII && (scalar.properties.isAlphabetic || ("0"..."9").contains(Character(scalar)) || "._-".unicodeScalars.contains(scalar))
                ? Character(scalar) : "_"
        })
    }
}
