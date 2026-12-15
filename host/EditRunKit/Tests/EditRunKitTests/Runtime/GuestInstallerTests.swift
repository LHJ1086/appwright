import Testing
import Foundation
@testable import EditRunKit

@Suite struct GuestInstallerTests {
    let fm = FileManager.default
    let sandbox: URL
    let docs: URL

    init() throws {
        sandbox = fm.temporaryDirectory.appendingPathComponent("GuestInstallerTests-\(UUID().uuidString)")
        docs = sandbox.appendingPathComponent("Documents")
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
    }

    /// A built guest bundle as GuestPackager leaves it: an executable plus Info.plist.
    func builtApp(_ marker: String) throws -> URL {
        let app = sandbox.appendingPathComponent("build-\(UUID().uuidString)/Hello.app")
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        try Data(marker.utf8).write(to: app.appendingPathComponent("Hello"))
        let info: [String: Any] = ["CFBundleExecutable": "Hello", "CFBundleIdentifier": "studio.blackpaw.guest.hello"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Info.plist"))
        return app
    }

    func appInfo(_ guest: InstalledGuest) throws -> [String: Any] {
        let data = try Data(contentsOf: guest.appURL.appendingPathComponent("LCAppInfo.plist"))
        return try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test func freshInstallWritesLiveContainerLayout() throws {
        let guest = try GuestInstaller(root: docs).install(app: try builtApp("v1"), bundleId: "studio.blackpaw.guest.hello")

        #expect(guest.appURL == docs.appendingPathComponent("Applications/studio.blackpaw.guest.hello.app"))
        #expect(guest.folderName == "studio.blackpaw.guest.hello.app")
        #expect(fm.fileExists(atPath: guest.appURL.appendingPathComponent("Hello").path))
        #expect(fm.fileExists(atPath: guest.appURL.appendingPathComponent("Info.plist").path))

        var isDir: ObjCBool = false
        #expect(fm.fileExists(atPath: docs.appendingPathComponent("Data/Application/\(guest.dataUUID)").path, isDirectory: &isDir) && isDir.boolValue)
        // AppSceneViewController bookmarks Documents/Tweaks; a missing folder would crash the launch.
        #expect(fm.fileExists(atPath: docs.appendingPathComponent("Tweaks").path, isDirectory: &isDir) && isDir.boolValue)

        let info = try appInfo(guest)
        #expect(info["LCDataUUID"] as? String == guest.dataUUID)
        #expect(info["dontInjectTweakLoader"] as? Bool == true)
        #expect(info["dontLoadTweakLoader"] as? Bool == true)
        #expect(info["lcDisableSecItemHooks"] as? Bool == true)
        let containers = try #require(info["LCContainers"] as? [[String: String]])
        #expect(containers == [["folderName": guest.dataUUID, "name": guest.dataUUID]])
        #expect(UUID(uuidString: guest.dataUUID) != nil)
    }

    @Test func reinstallKeepsDataContainerAndReplacesBinary() throws {
        let installer = GuestInstaller(root: docs)
        let first = try installer.install(app: try builtApp("v1"), bundleId: "studio.blackpaw.guest.hello")
        let dataDir = docs.appendingPathComponent("Data/Application/\(first.dataUUID)")
        let saved = dataDir.appendingPathComponent("Library/Preferences/state.plist")
        try fm.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("tap count".utf8).write(to: saved)
        try Data("stale".utf8).write(to: first.appURL.appendingPathComponent("OldResource"))

        let second = try installer.install(app: try builtApp("v2"), bundleId: "studio.blackpaw.guest.hello")

        #expect(second.dataUUID == first.dataUUID)
        #expect(try Data(contentsOf: saved) == Data("tap count".utf8))
        #expect(try Data(contentsOf: second.appURL.appendingPathComponent("Hello")) == Data("v2".utf8))
        #expect(!fm.fileExists(atPath: second.appURL.appendingPathComponent("OldResource").path))
        #expect(try appInfo(second)["LCPatchRevision"] == nil)  // fresh binary must be re-patched and re-signed
    }

    @Test(arguments: ["../evil", "a/b", "..", ".hidden", "", "studio..x/.."])
    func rejectsUnsafeBundleIds(_ bundleId: String) throws {
        let app = try builtApp("v1")
        #expect(throws: GuestInstallerError.invalidBundleId) {
            try GuestInstaller(root: docs).install(app: app, bundleId: bundleId)
        }
        let installed = (try? fm.contentsOfDirectory(atPath: docs.appendingPathComponent("Applications").path)) ?? []
        #expect(installed.isEmpty)
    }

    @Test func missingSourceAppThrows() throws {
        let missing = sandbox.appendingPathComponent("nope/Hello.app")
        #expect(throws: GuestInstallerError.missingApp) {
            try GuestInstaller(root: docs).install(app: missing, bundleId: "studio.blackpaw.guest.hello")
        }
    }

    // MARK: installed(bundleId:)

    func builtApp(_ marker: String, build: Int, executable: String = "Hello") throws -> URL {
        let app = try builtApp(marker)
        let info: [String: Any] = ["CFBundleExecutable": executable, "CFBundleVersion": String(build)]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Info.plist"))
        return app
    }

    @Test func installedRebuildsTheGuestFromDisk() throws {
        let installer = GuestInstaller(root: docs)
        let guest = try installer.install(app: try builtApp("v1", build: 7), bundleId: "studio.blackpaw.guest.hello")
        let app = try installer.installed(bundleId: "studio.blackpaw.guest.hello")
        #expect(app.guest == guest)
        #expect(app.guest.dataUUID == guest.dataUUID)
        #expect(app.buildNumber == 7)
        #expect(app.executable == "Hello")
        let mtime = try fm.attributesOfItem(atPath: guest.appURL.appendingPathComponent("LCAppInfo.plist").path)[.modificationDate] as? Date
        #expect(app.installedAt == mtime)
    }

    @Test func installedWithoutBuildNumberIsNil() throws {
        let installer = GuestInstaller(root: docs)
        _ = try installer.install(app: try builtApp("v1"), bundleId: "studio.blackpaw.guest.hello")
        #expect(try installer.installed(bundleId: "studio.blackpaw.guest.hello").buildNumber == nil)
    }

    @Test func installedThrowsWhenMissing() throws {
        #expect(throws: GuestInstallerError.notInstalled) {
            try GuestInstaller(root: docs).installed(bundleId: "studio.blackpaw.guest.nope")
        }
    }

    @Test func installedThrowsWithoutLCAppInfo() throws {
        let installer = GuestInstaller(root: docs)
        let guest = try installer.install(app: try builtApp("v1"), bundleId: "studio.blackpaw.guest.hello")
        try fm.removeItem(at: guest.appURL.appendingPathComponent("LCAppInfo.plist"))
        #expect(throws: GuestInstallerError.notInstalled) {
            try installer.installed(bundleId: "studio.blackpaw.guest.hello")
        }
    }

    @Test func installedRefusesAFifoInfoPlistInsteadOfHanging() throws {
        let installer = GuestInstaller(root: docs)
        let guest = try installer.install(app: try builtApp("v1", build: 7), bundleId: "studio.blackpaw.guest.hello")
        let plist = guest.appURL.appendingPathComponent("Info.plist")
        try fm.removeItem(at: plist)
        #expect(mkfifo(plist.path, 0o644) == 0)
        #expect(throws: GuestInstallerError.notInstalled) {
            try installer.installed(bundleId: "studio.blackpaw.guest.hello")
        }
    }

    @Test func installedRefusesAnOversizedInfoPlist() throws {
        let installer = GuestInstaller(root: docs)
        let guest = try installer.install(app: try builtApp("v1", build: 7), bundleId: "studio.blackpaw.guest.hello")
        var info: [String: Any] = ["CFBundleExecutable": "Hello", "CFBundleVersion": "7"]
        info["Padding"] = String(repeating: "x", count: GuestInstaller.maxPlistBytes + 1)
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: guest.appURL.appendingPathComponent("Info.plist"))
        #expect(throws: GuestInstallerError.notInstalled) {
            try installer.installed(bundleId: "studio.blackpaw.guest.hello")
        }
    }

    @Test func installedRefusesASymlinkedInfoPlist() throws {
        let installer = GuestInstaller(root: docs)
        let guest = try installer.install(app: try builtApp("v1", build: 7), bundleId: "studio.blackpaw.guest.hello")
        let plist = guest.appURL.appendingPathComponent("Info.plist")
        let elsewhere = sandbox.appendingPathComponent("elsewhere.plist")
        try fm.moveItem(at: plist, to: elsewhere)
        try fm.createSymbolicLink(at: plist, withDestinationURL: elsewhere)
        #expect(throws: GuestInstallerError.notInstalled) {
            try installer.installed(bundleId: "studio.blackpaw.guest.hello")
        }
    }

    @Test func installedThrowsOnInvalidBundleId() throws {
        #expect(throws: GuestInstallerError.invalidBundleId) {
            try GuestInstaller(root: docs).installed(bundleId: "../evil")
        }
    }

    @Test func installedThrowsWhenDataUUIDIsNotAUUID() throws {
        let installer = GuestInstaller(root: docs)
        let guest = try installer.install(app: try builtApp("v1"), bundleId: "studio.blackpaw.guest.hello")
        let bad = try PropertyListSerialization.data(fromPropertyList: ["LCDataUUID": "../x"], format: .binary, options: 0)
        try bad.write(to: guest.appURL.appendingPathComponent("LCAppInfo.plist"))
        try fm.removeItem(at: GuestInstaller.ownershipURL(root: docs))  // an install from before the host kept records
        #expect(throws: GuestInstallerError.notInstalled) {
            try installer.installed(bundleId: "studio.blackpaw.guest.hello")
        }
    }

    @Test func installedBundleIDsSkipsStagingAndSymlinks() throws {
        let installer = GuestInstaller(root: docs)
        _ = try installer.install(app: try builtApp("a"), bundleId: "studio.blackpaw.guest.b")
        _ = try installer.install(app: try builtApp("b"), bundleId: "studio.blackpaw.guest.a")
        let apps = docs.appendingPathComponent("Applications")
        try fm.createDirectory(at: apps.appendingPathComponent(".studio.blackpaw.guest.c.app.staging"), withIntermediateDirectories: true)
        try fm.createDirectory(at: apps.appendingPathComponent(".hidden.app"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: apps.appendingPathComponent("studio.blackpaw.guest.link.app"),
                                  withDestinationURL: sandbox)
        try Data().write(to: apps.appendingPathComponent("studio.blackpaw.guest.file.app"))
        try fm.createDirectory(at: apps.appendingPathComponent("not-a-bundle"), withIntermediateDirectories: true)
        #expect(installer.installedBundleIDs() == ["studio.blackpaw.guest.a", "studio.blackpaw.guest.b"])
    }

    @Test func installedBundleIDsIsEmptyWithoutApplicationsFolder() {
        #expect(GuestInstaller(root: docs).installedBundleIDs().isEmpty)
    }

    /// A tests build installs in its own slot: the user's app keeps its bytes and its data.
    @Test func theTestsSlotLeavesTheAppSlotAndItsContainerUntouched() throws {
        let installer = GuestInstaller(root: docs)
        let appID = "studio.blackpaw.guest.hello"
        let app = try installer.install(app: try builtApp("app"), bundleId: appID)
        let saved = docs.appendingPathComponent("Data/Application/\(app.dataUUID)/state")
        try Data("user data".utf8).write(to: saved)

        let tests = try installer.install(app: try builtApp("tests"), bundleId: BuildMode.testsBundleID(for: appID))

        #expect(tests.appURL != app.appURL)
        #expect(tests.dataUUID != app.dataUUID)
        #expect(try Data(contentsOf: app.appURL.appendingPathComponent("Hello")) == Data("app".utf8))
        #expect(try Data(contentsOf: saved) == Data("user data".utf8))
        #expect(try appInfo(app)["LCDataUUID"] as? String == app.dataUUID)
    }

    func plantDataUUID(_ uuid: String, in guest: InstalledGuest) throws {
        let url = guest.appURL.appendingPathComponent("LCAppInfo.plist")
        var info = try appInfo(guest)
        info["LCDataUUID"] = uuid
        info["LCContainers"] = [["folderName": uuid, "name": uuid]]
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0).write(to: url)
    }

    /// Agent-written tests run in the tests slot and can write its LCAppInfo.plist: naming the app's container there
    /// must never hand them the user's data on the next install.
    @Test func aTamperedTestsSlotPlistNeverMapsToTheAppsContainer() throws {
        let installer = GuestInstaller(root: docs)
        let appID = "studio.blackpaw.guest.hello"
        let testsID = BuildMode.testsBundleID(for: appID)
        let app = try installer.install(app: try builtApp("app"), bundleId: appID)
        let first = try installer.install(app: try builtApp("tests"), bundleId: testsID)

        try plantDataUUID(app.dataUUID, in: first)
        let again = try installer.install(app: try builtApp("tests"), bundleId: testsID)
        #expect(again.dataUUID == first.dataUUID, "the slot keeps the container the host recorded for it")
        #expect(try installer.installed(bundleId: testsID).guest.dataUUID == first.dataUUID)

        // Even with no host record for the slot (lost or never written), the plist is never trusted for the tests slot.
        try fm.removeItem(at: GuestInstaller.ownershipURL(root: docs))
        try plantDataUUID(app.dataUUID, in: again)
        let fresh = try installer.install(app: try builtApp("tests"), bundleId: testsID)
        #expect(fresh.dataUUID != app.dataUUID)
        #expect(try appInfo(fresh)["LCDataUUID"] as? String == fresh.dataUUID)
        #expect(try installer.install(app: try builtApp("app"), bundleId: appID).dataUUID == app.dataUUID)
    }

    @Test func aContainerRecordedForAnotherSlotIsNeverReused() throws {
        let installer = GuestInstaller(root: docs)
        let appID = "studio.blackpaw.guest.hello"
        let app = try installer.install(app: try builtApp("app"), bundleId: appID)
        // An app installed before the host kept records: its plist is adopted once, unless another slot owns that UUID.
        try fm.removeItem(at: GuestInstaller.ownershipURL(root: docs))
        let other = try installer.install(app: try builtApp("other"), bundleId: "studio.blackpaw.guest.other")
        try plantDataUUID(app.dataUUID, in: other)
        #expect(try installer.install(app: try builtApp("app"), bundleId: appID).dataUUID == app.dataUUID)
        #expect(try installer.install(app: try builtApp("other"), bundleId: "studio.blackpaw.guest.other").dataUUID != app.dataUUID)
    }

    /// Drops one slot's ownership record, as if it had been installed before records existed (or its record was lost).
    func forgetRecord(of bundleId: String) throws {
        let url = GuestInstaller.ownershipURL(root: docs)
        var owners = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: String])
        owners[bundleId] = nil
        try PropertyListSerialization.data(fromPropertyList: owners, format: .binary, options: 0).write(to: url)
    }

    @Test func anUnrecordedTestsSlotNamingTheAppsUUIDNeverCostsTheAppItsData() throws {
        let installer = GuestInstaller(root: docs)
        let appID = "studio.blackpaw.guest.hello"
        let testsID = BuildMode.testsBundleID(for: appID)
        let app = try installer.install(app: try builtApp("app"), bundleId: appID)
        let saved = docs.appendingPathComponent("Data/Application/\(app.dataUUID)/state")
        try Data("user data".utf8).write(to: saved)
        let tests = try installer.install(app: try builtApp("tests"), bundleId: testsID)
        try plantDataUUID(app.dataUUID, in: tests)
        // Neither slot has a record: the app migrates from its own plist, and the tests slot's plist doesn't count.
        try fm.removeItem(at: GuestInstaller.ownershipURL(root: docs))

        let again = try installer.install(app: try builtApp("app"), bundleId: appID)
        #expect(again.dataUUID == app.dataUUID)
        #expect(try Data(contentsOf: docs.appendingPathComponent("Data/Application/\(again.dataUUID)/state")) == Data("user data".utf8))
        #expect(try installer.install(app: try builtApp("tests"), bundleId: testsID).dataUUID != app.dataUUID)
    }

    @Test func anAppsRecordSurvivesAnythingATestsSlotPlistSays() throws {
        let installer = GuestInstaller(root: docs)
        let appID = "studio.blackpaw.guest.hello"
        let testsID = BuildMode.testsBundleID(for: appID)
        let app = try installer.install(app: try builtApp("app"), bundleId: appID)
        let tests = try installer.install(app: try builtApp("tests"), bundleId: testsID)
        try plantDataUUID(app.dataUUID, in: tests)

        #expect(try installer.install(app: try builtApp("app"), bundleId: appID).dataUUID == app.dataUUID)
        try forgetRecord(of: testsID)
        #expect(try installer.install(app: try builtApp("app"), bundleId: appID).dataUUID == app.dataUUID)
        #expect(try installer.installed(bundleId: appID).guest.dataUUID == app.dataUUID)
    }
}
