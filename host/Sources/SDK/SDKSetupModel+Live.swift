import EditRunKit
import Foundation
import UIKit

extension SDKSetupModel {
    /// The app's model: the bundled index, Application Support for the SDK, URLSession downloads.
    static func live(bundleResources: URL, buildPlatform: BuildPlatform) -> SDKSetupModel {
        let locator = SDKLocator(sdkRoot: SDKLocator.defaultRoot(), bundleResources: bundleResources)
        let pin = SDKCatalog.iphoneos[0] // TODO(multi-sdk B)
        let index = bundleResources.appendingPathComponent("SDKIndex/\(pin.resourceName).json")
        let loader = SDKIndexLoader(bundled: FileIndexSource(url: index), remote: nil, pin: pin)
        return SDKSetupModel(
            locator: locator, buildPlatform: buildPlatform,
            makeInstaller: { SDKInstaller.live(loader: loader, session: $0, sdkRoot: locator.sdkRoot, toolchain: ToolchainLock.gate) },
            loadSizes: {
                (try? await loader.load()).map { Sizes(download: $0.totals.downloadBytes, installed: $0.totals.installedBytes, xipURL: $0.xip.url) }
            },
            setIdleTimerDisabled: { UIApplication.shared.isIdleTimerDisabled = $0 })
    }
}
