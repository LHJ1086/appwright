import Foundation
import Testing
@testable import EditRunKit

/// Swift Testing installs per SDK version, beside the SDK it belongs to (guest tests step 1a, D2, D3).
@Suite struct TestingComponentTests {
    private struct Session: AppleSessionProvider {
        func downloadCookie() async throws -> AppleDownloadCookie { AppleDownloadCookie(name: "ADCDownloadAuth", value: "test-cookie")! }
    }
    private struct Bytes: SDKIndexSource { let data: Data; func bytes() async throws -> Data { data } }

    private let dir: TempDir
    private let xip: Data
    private let sdkPin: SDKCatalog.Pin
    private let testingPin: SDKCatalog.Pin
    private var sdkRoot: URL { dir.url.appendingPathComponent("SDK") }
    private var bundle: URL { dir.url.appendingPathComponent("App.app") }

    init() throws {
        dir = try TempDir("testing-component")
        xip = try SDKFixture.xip()
        sdkPin = SDKCatalog.Pin(sdkName: "iphoneos", sdkVersion: "99.0", indexSHA256: try SDKFixture.indexSHA256(), resourceName: "sample-index")
        testingPin = SDKCatalog.Pin(sdkName: "iphoneos", sdkVersion: "99.0", indexSHA256: try SDKFixture.testingIndexSHA256(),
                                    resourceName: "sample-testing-index")
    }

    private func installer(_ transport: any RangeTransport, testing: Bool = true) throws -> SDKInstaller {
        SDKInstaller(loader: SDKIndexLoader(bundled: Bytes(data: try SDKFixture.indexBytes()), remote: nil, pin: sdkPin),
                     testingLoader: testing
                        ? SDKIndexLoader(bundled: Bytes(data: try SDKFixture.testingIndexBytes()), remote: nil, pin: testingPin) : nil,
                     session: Session(), transport: transport, sdkRoot: sdkRoot,
                     config: SDKDownloadConfig(concurrency: 4, retry: RetryPolicy(delays: [])))
    }

    private func locator() -> SDKLocator {
        SDKLocator(sdkRoot: sdkRoot, bundleResources: bundle, catalog: SDKCatalog.Catalog(pins: [sdkPin]))
    }

    private func layout() -> ToolchainLayout {
        ToolchainLayout(resources: bundle, frameworks: bundle.appendingPathComponent("Frameworks"), sdks: locator(), testingPin: testingPin)
    }

    @Test func aDownloadInstallsTheSDKAndItsTestingBesideIt() async throws {
        try await installer(FixtureTransport(data: xip)).start()
        #expect(try FileManager.default.contentsOfDirectory(atPath: sdkRoot.path).sorted() == ["iphoneos-99.0", "iphoneos-99.0-testing"])
        let index = try SDKIndex.decode(SDKFixture.testingIndexBytes())
        let root = sdkRoot.appendingPathComponent("iphoneos-99.0-testing")
        for file in index.files {
            #expect(sha256Hex(try Data(contentsOf: root.appendingPathComponent(file.path))) == file.sha256, "\(file.path)")
        }
        #expect(locator().testingDirectory(for: testingPin) == root)
    }

    @Test func anSDKInstalledBeforeTestingExistedTopsUpOnlyItsTesting() async throws {
        try await installer(FixtureTransport(data: xip), testing: false).start()
        #expect(locator().testingDirectory(for: testingPin) == nil)
        let topUp = FixtureTransport(data: xip)
        try await installer(topUp).start()
        let testingOnly = FetchPlan.make(index: try SDKIndex.decode(SDKFixture.testingIndexBytes()), journal: InstallJournal())
        #expect(await topUp.ranges == testingOnly.map(\.byteRange), "the SDK isn't fetched again")
        #expect(locator().testingDirectory(for: testingPin) != nil)
        if case .installed = locator().status(sdkName: "iphoneos", version: "99.0") {} else { Issue.record("the SDK stays installed") }
    }

    @Test func deletingTheSDKRemovesItsTesting() async throws {
        let installer = try installer(FixtureTransport(data: xip))
        try await installer.start()
        try await installer.delete()
        #expect(locator().testingDirectory(for: testingPin) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: sdkRoot.path).isEmpty)
    }

    @Test func aTestingInstallFromAnotherIndexIsNotUsed() async throws {
        try await installer(FixtureTransport(data: xip)).start()
        let other = SDKCatalog.Pin(sdkName: "iphoneos", sdkVersion: "99.0", indexSHA256: String(repeating: "c", count: 64), resourceName: "x")
        #expect(locator().testingDirectory(for: other) == nil)
    }

    /// On a phone, a tests build links the installed component: its frameworks folder, and the interop dylib that
    /// sits under `usr/lib` in Apple's layout.
    @Test func aPhoneLinksTheInstalledComponent() async throws {
        try await installer(FixtureTransport(data: xip)).start()
        let root = sdkRoot.appendingPathComponent("iphoneos-99.0-testing")
        #expect(layout().testing(for: .device, projectSDK: "99.0") == .installed(root.appendingPathComponent("Library/Frameworks")))
        let env = try layout().environment(platform: .device, minOS: "26.1", sdkVersion: "99.0", projectSDK: "99.0",
                                           moduleCache: dir.url.appendingPathComponent("MC"), compilerID: "c")
        #expect(env.testingFrameworksPath == root.appendingPathComponent("Library/Frameworks").path)
        #expect(env.testingSupportPaths.contains(root.appendingPathComponent("usr/lib/lib_TestingInterop.dylib").path))
    }

    @Test func aPhoneWithoutTheComponentSaysToDownloadIt() throws {
        let reason = try #require(layout().testing(for: .device, projectSDK: "99.0").unavailableReason)
        #expect(reason.contains("iOS SDK 99.0") && reason.contains("Settings"))
    }
}

/// What Settings shows for an SDK whose Testing component is missing, and the top-up it offers (D2).
@MainActor @Suite struct TestingTopUpModelTests {
    private struct Bytes: SDKIndexSource { let data: Data; func bytes() async throws -> Data { data } }

    private let dir: TempDir
    private let xip: Data
    private let sdkPin: SDKCatalog.Pin
    private let testingPin: SDKCatalog.Pin
    private let session = InMemoryAppleSession()
    private var sdkRoot: URL { dir.url.appendingPathComponent("SDK") }

    init() throws {
        dir = try TempDir("testing-top-up")
        xip = try SDKFixture.xip()
        sdkPin = SDKCatalog.Pin(sdkName: "iphoneos", sdkVersion: "99.0", indexSHA256: try SDKFixture.indexSHA256(), resourceName: "sample-index")
        testingPin = SDKCatalog.Pin(sdkName: "iphoneos", sdkVersion: "99.0", indexSHA256: try SDKFixture.testingIndexSHA256(),
                                    resourceName: "sample-testing-index")
    }

    private func installer(_ transport: any RangeTransport, testing: Bool) throws -> SDKInstaller {
        SDKInstaller(loader: SDKIndexLoader(bundled: Bytes(data: try SDKFixture.indexBytes()), remote: nil, pin: sdkPin),
                     testingLoader: testing
                        ? SDKIndexLoader(bundled: Bytes(data: try SDKFixture.testingIndexBytes()), remote: nil, pin: testingPin) : nil,
                     session: session, transport: transport, sdkRoot: sdkRoot,
                     config: SDKDownloadConfig(concurrency: 2, retry: RetryPolicy(delays: [])))
    }

    private func model(_ transport: FixtureTransport, testingPin: SDKCatalog.Pin?) throws -> SDKSetupModel {
        let locator = SDKLocator(sdkRoot: sdkRoot, bundleResources: dir.url.appendingPathComponent("App.app"),
                                 catalog: SDKCatalog.Catalog(pins: [sdkPin]))
        let make = try installer(transport, testing: true)
        return SDKSetupModel(pin: sdkPin, testingPin: testingPin, locator: locator, session: session,
                             makeInstaller: { _ in make }, loadSizes: { nil })
    }

    private func installSDKOnly() async throws {
        session.set(AppleDownloadCookie(name: "ADCDownloadAuth", value: "test-cookie")!)
        try await installer(FixtureTransport(data: xip), testing: false).start()
    }

    @Test func anSDKWithoutItsTestingOffersTheTopUpAndStaysUsable() async throws {
        try await installSDKOnly()
        let model = try model(FixtureTransport(data: xip), testingPin: testingPin)
        #expect(model.needsTesting)
        #expect(model.isInstalled)

        model.startDownload()
        #expect(model.isInstalled, "the SDK stays buildable while Testing downloads")
        await model.settle()

        #expect(!model.needsTesting)
        if case .installed = model.phase {} else { Issue.record("back to installed, got \(model.phase)") }
    }

    @Test func anSDKWithNoTestingComponentNeverAsksForIt() async throws {
        try await installSDKOnly()
        #expect(try !model(FixtureTransport(data: xip), testingPin: nil).needsTesting)
    }

    @Test func aMissingSDKDoesNotAskForTestingOnItsOwn() throws {
        #expect(try !model(FixtureTransport(data: xip), testingPin: testingPin).needsTesting)
    }

    @Test func reDownloadingRefetchesTheWholeSDK() async throws {
        try await installSDKOnly()
        let transport = FixtureTransport(data: xip)
        let model = try model(transport, testingPin: testingPin)
        model.redownload()
        await model.settle()
        let fetched = await transport.ranges.reduce(0) { $0 + $1.count }
        #expect(fetched >= (try SDKIndex.decode(SDKFixture.indexBytes())).totals.downloadBytes)
        #expect(!model.needsTesting)
    }
}
