import Foundation

/// Which of Swift Testing's runtime pieces a tests build's guest carries in `Frameworks/`: always Testing.framework and
/// lib_TestingInterop.dylib (its @rpath dependency), plus each `_Testing_*` overlay the executable loads, and whatever
/// those load in turn.
public enum TestingEmbed {
    public enum Failure: Error, Equatable { case notMachO }

    /// The install names an embedded item (a `.framework` or `.dylib` URL) loads. Injected so tests needn't build binaries.
    public typealias ItemReader = (URL) throws -> [String]

    static let always: Set<String> = ["Testing.framework", "lib_TestingInterop.dylib"]
    private static let loadCommands: Set<UInt32> = [0xC, 0x8000_0018, 0x8000_001F, 0x8000_0023]  // LOAD, WEAK, REEXPORT, UPWARD

    /// `available` filtered to what the guest needs, in `available`'s order: the executable's loads followed transitively
    /// through every embedded item until nothing new turns up.
    public static func items(executable: Data, available: [URL], reader: ItemReader = readItem) throws -> [URL] {
        let byName = Dictionary(available.map { ($0.lastPathComponent, $0) }, uniquingKeysWith: { first, _ in first })
        var picked = always.intersection(byName.keys)
        var queue = Array(picked) + (try dylibNames(in: executable)).compactMap(bundleName).filter { byName[$0] != nil }
        while let name = queue.popLast() {
            picked.insert(name)
            guard let url = byName[name] else { continue }
            queue += try reader(url).compactMap(bundleName).filter { byName[$0] != nil && !picked.contains($0) && !queue.contains($0) }
        }
        return available.filter { picked.contains($0.lastPathComponent) }
    }

    /// The default reader: the item's binary (`X.framework/X`, or the dylib itself) from disk.
    public static func readItem(_ item: URL) throws -> [String] {
        let binary = item.pathExtension == "framework"
            ? item.appendingPathComponent(item.deletingPathExtension().lastPathComponent) : item
        return try dylibNames(in: Data(contentsOf: binary, options: .alwaysMapped))
    }

    /// Apple ships `_Testing_CoreGraphics` and `_Testing_CoreTransferable` with one CFBundleIdentifier, and installd
    /// refuses an app holding two frameworks with the same one. Every framework in `frameworks` after the first holder
    /// of an ID (by name order) gets `<id>.<framework name>` instead. Runs on the guest's copies, before signing.
    public static func makeBundleIDsUnique(in frameworks: URL) throws {
        let fm = FileManager.default
        let bundles = try fm.contentsOfDirectory(at: frameworks, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "framework" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var seen = Set<String>()
        for bundle in bundles {
            let infoURL = bundle.appendingPathComponent("Info.plist")
            guard let data = try? Data(contentsOf: infoURL),
                  var info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let id = info["CFBundleIdentifier"] as? String else { continue }
            guard seen.contains(id) else { seen.insert(id); continue }
            let unique = "\(id).\(bundle.deletingPathExtension().lastPathComponent.filter { $0.isLetter || $0.isNumber })"
            info["CFBundleIdentifier"] = unique
            seen.insert(unique)
            try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0).write(to: infoURL, options: .atomic)
        }
    }

    /// `@rpath/_Testing_UIKit.framework/_Testing_UIKit` → `_Testing_UIKit.framework`.
    private static func bundleName(_ installName: String) -> String? {
        installName.split(separator: "/").first { $0.hasSuffix(".framework") || $0.hasSuffix(".dylib") }.map(String.init)
    }

    /// Install names of every dylib load command in a 64-bit little-endian Mach-O, or in the first slice of a fat one.
    static func dylibNames(in data: Data) throws -> [String] {
        let bytes = [UInt8](data)
        func u32(_ at: Int, bigEndian: Bool = false) -> UInt32? {
            guard at >= 0, at + 4 <= bytes.count else { return nil }
            let b = bigEndian ? [bytes[at + 3], bytes[at + 2], bytes[at + 1], bytes[at]] : Array(bytes[at..<at + 4])
            return UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
        }
        var base = 0
        if u32(0, bigEndian: true) == 0xCAFE_BABE {  // fat_header, then fat_arch {cputype, subtype, offset, size, align}
            guard let count = u32(4, bigEndian: true), count > 0, let offset = u32(16, bigEndian: true) else { throw Failure.notMachO }
            base = Int(offset)
        } else if u32(0, bigEndian: true) == 0xCAFE_BABF {  // fat_arch_64 {cputype, subtype, offset(64), size(64), align, reserved}
            guard let count = u32(4, bigEndian: true), count > 0, u32(16, bigEndian: true) == 0,
                  let offset = u32(20, bigEndian: true) else { throw Failure.notMachO }
            base = Int(offset)
        }
        guard u32(base) == 0xFEED_FACF, let ncmds = u32(base + 16) else { throw Failure.notMachO }
        var names: [String] = [], offset = base + 32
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
