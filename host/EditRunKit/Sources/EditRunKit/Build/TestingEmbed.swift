import Foundation

/// Which of Swift Testing's runtime pieces a tests build's guest carries in `Frameworks/`: always Testing.framework and
/// lib_TestingInterop.dylib (its @rpath dependency), plus each `_Testing_*` overlay the executable loads. Apple ships
/// `_Testing_CoreGraphics` and `_Testing_CoreTransferable` with one bundle ID, and installd refuses an app holding both.
public enum TestingEmbed {
    public enum Failure: Error, Equatable { case notMachO }

    static let always: Set<String> = ["Testing.framework", "lib_TestingInterop.dylib"]
    private static let loadCommands: Set<UInt32> = [0xC, 0x8000_0018, 0x8000_001F, 0x8000_0023]  // LOAD, WEAK, REEXPORT, UPWARD

    public static func items(executable: Data, available: [URL]) throws -> [URL] {
        let loaded = Set(try dylibNames(in: executable).compactMap(bundleName))
        return available.filter { always.contains($0.lastPathComponent) || loaded.contains($0.lastPathComponent) }
    }

    /// `@rpath/_Testing_UIKit.framework/_Testing_UIKit` → `_Testing_UIKit.framework`.
    private static func bundleName(_ installName: String) -> String? {
        installName.split(separator: "/").first { $0.hasSuffix(".framework") || $0.hasSuffix(".dylib") }.map(String.init)
    }

    /// Install names of every dylib load command in a thin 64-bit little-endian Mach-O.
    static func dylibNames(in data: Data) throws -> [String] {
        let bytes = [UInt8](data)
        func u32(_ at: Int) -> UInt32? {
            guard at >= 0, at + 4 <= bytes.count else { return nil }
            return UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
        }
        guard u32(0) == 0xFEED_FACF, let ncmds = u32(16) else { throw Failure.notMachO }
        var names: [String] = [], offset = 32
        for _ in 0..<ncmds {
            guard let cmd = u32(offset), let size = u32(offset + 4), size >= 8 else { throw Failure.notMachO }
            if loadCommands.contains(cmd), let nameOffset = u32(offset + 8) {
                let start = offset + Int(nameOffset), end = min(offset + Int(size), bytes.count)
                if start < end {
                    let raw = bytes[start..<end].prefix { $0 != 0 }
                    names.append(String(decoding: raw, as: UTF8.self))
                }
            }
            offset += Int(size)
        }
        return names
    }
}
