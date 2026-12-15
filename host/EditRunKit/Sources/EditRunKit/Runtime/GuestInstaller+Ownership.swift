import Foundation

/// Which data container each install slot owns, kept by the host outside every app bundle. `LCAppInfo.plist` sits in the
/// bundle, where the guest (agent-written tests included) can rewrite it, so its `LCDataUUID` is never what decides
/// whose data a slot gets: a planted UUID would otherwise hand the tests slot the user's container on the next install.
extension GuestInstaller {
    public static func ownershipURL(root: URL) -> URL { root.appendingPathComponent(".appwright-containers.plist") }

    /// The container recorded for `bundleId`, or a new one recorded now. A record is never replaced, except a tests
    /// slot's that collides with another slot's record. An app installed before records existed adopts its plist's
    /// UUID once, unless another slot owns it; the tests slot never adopts one.
    func claimContainer(bundleId: String, destination: URL) throws -> String {
        var owners = loadOwners()
        let isTests = BuildMode.isTestsBundleID(bundleId)
        if let owned = owners[bundleId] {
            let recordedElsewhere = owners.contains { $0.key != bundleId && $0.value == owned }
            if !isTests || !recordedElsewhere { return owned }
        }
        let taken = containersOwned(excluding: bundleId, owners: owners)
        let legacy = isTests ? nil : existingDataUUID(at: destination).flatMap(Self.normalised)
        let uuid = legacy.flatMap { taken.contains($0) ? nil : $0 } ?? UUID().uuidString
        owners[bundleId] = uuid
        try saveOwners(owners)
        return uuid
    }

    /// The container `bundleId` owns, for reading an install back. The tests slot answers only from the record.
    func ownedDataUUID(bundleId: String, appURL: URL) -> String? {
        if let owned = loadOwners()[bundleId] { return owned }
        return BuildMode.isTestsBundleID(bundleId) ? nil : existingDataUUID(at: appURL)
    }

    func releaseContainer(bundleId: String) throws {
        var owners = loadOwners()
        guard owners.removeValue(forKey: bundleId) != nil else { return }
        try saveOwners(owners)
    }

    /// UUIDs held by other slots: their record when they have one, otherwise (app slots only) what their own plist
    /// names. A tests slot's plist is guest-writable and never reserves anything.
    private func containersOwned(excluding bundleId: String, owners: [String: String]) -> Set<String> {
        var taken = Set(owners.filter { $0.key != bundleId }.values)
        for other in installedBundleIDs()
        where other != bundleId && owners[other] == nil && !BuildMode.isTestsBundleID(other) {
            let info = Self.plist(at: applicationsURL.appendingPathComponent("\(other).app/LCAppInfo.plist"))
            taken.formUnion(Self.containerNames(in: info).compactMap(Self.normalised))
        }
        return taken
    }

    private static func normalised(_ uuid: String) -> String? { UUID(uuidString: uuid)?.uuidString }

    private func loadOwners() -> [String: String] {
        guard let data = try? Data(contentsOf: Self.ownershipURL(root: root)),
              let raw = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String]
        else { return [:] }
        return raw.compactMapValues(Self.normalised)
    }

    private func saveOwners(_ owners: [String: String]) throws {
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: owners, format: .binary, options: 0)
            .write(to: Self.ownershipURL(root: root), options: .atomic)
    }
}
