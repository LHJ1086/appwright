import Foundation

/// Whether a launch re-signs its bundle from scratch.
public enum SignPolicy {
    /// A bundle is force-signed the first time this process launches it. The tests slot always is: its embedded
    /// overlay frameworks have rewritten Info.plists (unique bundle IDs), which breaks Apple's seal, so an incremental
    /// sign could leave them invalid.
    public static func forcesSign(bundleId: String, alreadySigned: Bool) -> Bool {
        BuildMode.isTestsBundleID(bundleId) || !alreadySigned
    }
}
