import Testing
import Foundation
@testable import EditRunKit

/// A tests build embeds Swift Testing in the guest. Apple ships two overlays with the same bundle ID, which installd
/// rejects, so only the overlays the executable actually loads go in.
@Suite struct TestingEmbedTests {
    /// A minimal 64-bit Mach-O whose only load commands are LC_LOAD_DYLIB (or `cmd`) for each name.
    func macho(_ dylibs: [String], cmd: UInt32 = 0xC) -> Data {
        var cmds = Data()
        for name in dylibs {
            var bytes = Array(name.utf8) + [0]
            while (24 + bytes.count) % 8 != 0 { bytes.append(0) }
            for v in [cmd, UInt32(24 + bytes.count), 24, 0, 0, 0] { withUnsafeBytes(of: v.littleEndian) { cmds.append(contentsOf: $0) } }
            cmds.append(contentsOf: bytes)
        }
        var header = Data()
        for v in [0xFEEDFACF, 0x0100000C, 0, 2, UInt32(dylibs.count), UInt32(cmds.count), 0, 0] as [UInt32] {
            withUnsafeBytes(of: v.littleEndian) { header.append(contentsOf: $0) }
        }
        return header + cmds
    }

    let available = ["Testing.framework", "_Testing_UIKit.framework", "_Testing_CoreGraphics.framework",
                     "_Testing_CoreTransferable.framework", "lib_TestingInterop.dylib"].map { URL(fileURLWithPath: "/t/\($0)") }

    @Test func embedsTestingAndItsInteropButNoUnloadedOverlay() throws {
        let exe = macho(["/usr/lib/libSystem.B.dylib", "@rpath/Testing.framework/Testing"])
        let picked = try TestingEmbed.items(executable: exe, available: available, reader: reader([:])).map(\.lastPathComponent)
        #expect(picked == ["Testing.framework", "lib_TestingInterop.dylib"])
    }

    @Test func embedsAnOverlayTheExecutableLoads() throws {
        let exe = macho(["@rpath/Testing.framework/Testing", "@rpath/_Testing_UIKit.framework/_Testing_UIKit"])
        let picked = try TestingEmbed.items(executable: exe, available: available, reader: reader([:])).map(\.lastPathComponent)
        #expect(picked == ["Testing.framework", "_Testing_UIKit.framework", "lib_TestingInterop.dylib"])
    }

    @Test func weakLoadsCount() throws {
        let exe = macho(["@rpath/_Testing_CoreGraphics.framework/_Testing_CoreGraphics"], cmd: 0x8000_0018)
        #expect(try TestingEmbed.items(executable: exe, available: available, reader: reader([:])).map(\.lastPathComponent)
            .contains("_Testing_CoreGraphics.framework"))
    }

    /// A fake load-command reader: what each embedded item (by bundle name) loads.
    func reader(_ loads: [String: [String]]) -> TestingEmbed.ItemReader {
        { url in loads[url.lastPathComponent] ?? [] }
    }

    @Test func anOverlayThatLoadsAnotherOverlayPullsInBoth() throws {
        let exe = macho(["@rpath/Testing.framework/Testing", "@rpath/_Testing_UIKit.framework/_Testing_UIKit"])
        let loads = ["_Testing_UIKit.framework": ["@rpath/_Testing_CoreGraphics.framework/_Testing_CoreGraphics"],
                     "_Testing_CoreGraphics.framework": ["@rpath/Testing.framework/Testing", "/usr/lib/libobjc.A.dylib"]]
        let picked = try TestingEmbed.items(executable: exe, available: available, reader: reader(loads)).map(\.lastPathComponent)
        #expect(picked == ["Testing.framework", "_Testing_UIKit.framework", "_Testing_CoreGraphics.framework",
                           "lib_TestingInterop.dylib"])
    }

    @Test func aDependencyCycleEnds() throws {
        let exe = macho(["@rpath/_Testing_UIKit.framework/_Testing_UIKit"])
        let loads = ["_Testing_UIKit.framework": ["@rpath/_Testing_CoreGraphics.framework/_Testing_CoreGraphics"],
                     "_Testing_CoreGraphics.framework": ["@rpath/_Testing_UIKit.framework/_Testing_UIKit"]]
        let picked = try TestingEmbed.items(executable: exe, available: available, reader: reader(loads)).map(\.lastPathComponent)
        #expect(Set(picked) == ["Testing.framework", "_Testing_UIKit.framework", "_Testing_CoreGraphics.framework",
                                "lib_TestingInterop.dylib"])
    }

    /// The staged binaries are fat (arm64 + arm64e); the reader takes the load commands from the first slice.
    @Test func readsLoadCommandsFromAFatBinary() throws {
        let slice = macho(["@rpath/Testing.framework/Testing"])
        var fat = Data()
        let sliceOffset: UInt32 = 4096
        for v in [0xCAFEBABE, 1, 0x0100000C, 0, sliceOffset, UInt32(slice.count), 12] as [UInt32] {
            withUnsafeBytes(of: v.bigEndian) { fat.append(contentsOf: $0) }
        }
        fat.append(Data(count: Int(sliceOffset) - fat.count))
        fat.append(slice)
        #expect(try TestingEmbed.dylibNames(in: fat) == ["@rpath/Testing.framework/Testing"])
    }

    /// Apple ships `_Testing_CoreGraphics` and `_Testing_CoreTransferable` with one CFBundleIdentifier; installd refuses
    /// an app that holds both, so the embedded copies are made unique before signing.
    @Test func noTwoEmbeddedItemsShareABundleID() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("TestingEmbedTests-\(UUID().uuidString)/Frameworks")
        defer { try? fm.removeItem(at: dir.deletingLastPathComponent()) }
        let shared = "com.apple.dt.swift-testing.overlay.CoreGraphics"
        for (name, id) in [("_Testing_CoreGraphics", shared), ("_Testing_CoreTransferable", shared),
                           ("Testing", "com.apple.dt.swift-testing")] {
            let framework = dir.appendingPathComponent("\(name).framework")
            try fm.createDirectory(at: framework, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .binary, options: 0)
                .write(to: framework.appendingPathComponent("Info.plist"))
        }
        try TestingEmbed.makeBundleIDsUnique(in: dir)
        let ids = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).map { framework -> String in
            let data = try Data(contentsOf: framework.appendingPathComponent("Info.plist"))
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            return try #require(plist?["CFBundleIdentifier"] as? String)
        }
        #expect(Set(ids).count == 3)
        #expect(ids.contains(shared) && ids.contains("com.apple.dt.swift-testing"))
    }

    @Test func theTestsGuestHasItsOwnBundleID() {
        let app = "studio.blackpaw.guest.pa1b2c3d4"
        let tests = BuildMode.testsBundleID(for: app)
        #expect(tests != app)
        #expect(GuestInstaller.isSafeBundleId(tests))
    }

    @Test func notAMachOThrows() {
        #expect(throws: TestingEmbed.Failure.self) { try TestingEmbed.items(executable: Data("nope".utf8), available: available) }
    }
}
