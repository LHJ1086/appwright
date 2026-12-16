import EditRunKit
import Foundation
import Security

/// One API key (Anthropic's, or the optional Brave Search key) as a generic-password Keychain item readable only
/// while the device is unlocked and never migrated off it. This is the only place the app persists a key. It never
/// logs or prints one.
struct KeychainKeyStore: AgentKeyStoring {
    /// The Anthropic key. Its identity predates the Brave key, so keys saved by earlier builds keep working.
    static let anthropic = KeychainKeyStore(service: "studio.blackpaw.appwright.anthropic", account: "api-key")
    /// The user's own Brave Search key, behind `web_search`.
    static let braveSearch = KeychainKeyStore(service: "studio.blackpaw.appwright.brave-search", account: "api-key")
    static let openAI = KeychainKeyStore(service: "studio.blackpaw.appwright.openai", account: "api-key")
    static let deepSeek = KeychainKeyStore(service: "studio.blackpaw.appwright.deepseek", account: "api-key")
    static let openRouter = KeychainKeyStore(service: "studio.blackpaw.appwright.openrouter", account: "api-key")
    /// The optional GitHub personal access token, used only to import private repos.
    static let gitHub = KeychainKeyStore(service: "studio.blackpaw.appwright.github", account: "token")
    /// The custom endpoint's key, when its server needs one.
    static let custom = KeychainKeyStore(service: "studio.blackpaw.appwright.custom", account: "api-key")

    /// Each model provider's key.
    static func provider(_ provider: ModelProvider) -> any AgentKeyStoring {
        switch provider {
        case .anthropic: KeychainKeyStore.anthropic
        case .openai: KeychainKeyStore.openAI
        case .chatgpt: NoAPIKeyStore()
        case .deepseek: KeychainKeyStore.deepSeek
        case .openrouter: KeychainKeyStore.openRouter
        case .custom: KeychainKeyStore.custom
        }
    }

    let service: String
    let account: String
    let accessGroup: String?

    init(service: String, account: String, accessGroup: String? = nil) {
        self.service = service
        self.account = account
        self.accessGroup = accessGroup
    }

    /// Find the app's own group even when re-signing puts a shared group first.
    static func hostOnly(service: String, account: String) throws -> KeychainKeyStore {
        guard let bundleID = Bundle.main.bundleIdentifier else { throw ChatGPTConnectionError.storage(nil) }
        let probe = KeychainKeyStore(service: service, account: UUID().uuidString)
        try probe.saveKey("Appwright Keychain access check")
        defer { try? probe.deleteKey() }

        var search = probe.identity
        search[kSecReturnAttributes as String] = true
        var attributes: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &attributes)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        guard let defaultGroup = (attributes as? [String: Any])?[kSecAttrAccessGroup as String] as? String,
              let group = hostGroup(bundleID: bundleID, defaultGroup: defaultGroup) else {
            throw ChatGPTConnectionError.storage(nil)
        }
        if group != defaultGroup {
            let privateProbe = KeychainKeyStore(service: service, account: UUID().uuidString, accessGroup: group)
            try privateProbe.saveKey("Appwright Keychain access check")
            try privateProbe.deleteKey()
        }
        return KeychainKeyStore(service: service, account: account, accessGroup: group)
    }

    private static func hostGroup(bundleID: String, defaultGroup: String) -> String? {
        guard let separator = defaultGroup.firstIndex(of: ".") else { return nil }
        let prefix = defaultGroup[..<separator]
        guard prefix.utf8.count == 10,
              prefix.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }) else { return nil }
        return "\(prefix).\(bundleID)"
    }

    struct KeychainError: LocalizedError {
        let status: OSStatus
        var errorDescription: String? {
            let text = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
            return "Keychain error: \(text)"
        }
    }

    private var identity: [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    func readKey() throws -> String? {
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &item) {
        case errSecSuccess: return (item as? Data).flatMap { String(data: $0, encoding: .utf8) }
        case errSecItemNotFound: return nil
        case let status: throw KeychainError(status: status)
        }
    }

    /// Updates in place when the item exists, so a failure never loses the previous key.
    func saveKey(_ key: String) throws {
        let data = Data(key.utf8)
        let attributes: [String: Any] = [kSecValueData as String: data,
                                         kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(identity as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(identity.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    func deleteKey() throws {
        let status = SecItemDelete(identity as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

private struct NoAPIKeyStore: AgentKeyStoring {
    func readKey() throws -> String? { nil }
    func saveKey(_ key: String) throws { throw ChatGPTConnectionError.permission }
    func deleteKey() throws {}
}
