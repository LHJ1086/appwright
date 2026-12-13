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
        let picked = try TestingEmbed.items(executable: exe, available: available).map(\.lastPathComponent)
        #expect(picked == ["Testing.framework", "lib_TestingInterop.dylib"])
    }

    @Test func embedsAnOverlayTheExecutableLoads() throws {
        let exe = macho(["@rpath/Testing.framework/Testing", "@rpath/_Testing_UIKit.framework/_Testing_UIKit"])
        let picked = try TestingEmbed.items(executable: exe, available: available).map(\.lastPathComponent)
        #expect(picked == ["Testing.framework", "_Testing_UIKit.framework", "lib_TestingInterop.dylib"])
    }

    @Test func weakLoadsCount() throws {
        let exe = macho(["@rpath/_Testing_CoreGraphics.framework/_Testing_CoreGraphics"], cmd: 0x8000_0018)
        #expect(try TestingEmbed.items(executable: exe, available: available).map(\.lastPathComponent)
            .contains("_Testing_CoreGraphics.framework"))
    }

    @Test func notAMachOThrows() {
        #expect(throws: TestingEmbed.Failure.self) { try TestingEmbed.items(executable: Data("nope".utf8), available: available) }
    }
}
