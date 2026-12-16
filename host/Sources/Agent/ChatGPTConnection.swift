import EditRunKit
import Foundation
import Observation
import UIKit

/// Store plan credentials in the host app's bundle-specific Keychain access group.
@MainActor @Observable
final class ChatGPTConnection {
    static let shared = ChatGPTConnection()
    static let usageURL = URL(string: "https://chatgpt.com/settings/usage")!

    struct Account: Codable, Identifiable {
        var id: String
        var subject: String
        var email: String?
        var session: Session?
        var label: String { email ?? "ChatGPT" }
    }

    struct Session: Codable {
        var access: String
        var refresh: String
        var expires: Date
    }

    private struct Record: Codable {
        var hostID = "urn:uuid:" + UUID().uuidString.lowercased()
        var accounts: [Account] = []
        var activeID: String?
        var efforts: [String: String] = [:]
    }

    struct CatalogEntry: Decodable, Identifiable {
        struct Effort: Decodable { let effort: String }
        let slug: String
        let displayName: String
        let visibility: String
        let supportedReasoningLevels: [Effort]?
        let inputModalities: [String]?
        let contextWindow: Int?
        var id: String { slug }
        var efforts: [String] { supportedReasoningLevels?.map(\.effort) ?? [] }
        enum CodingKeys: String, CodingKey {
            case slug, visibility
            case displayName = "display_name", supportedReasoningLevels = "supported_reasoning_levels"
            case inputModalities = "input_modalities", contextWindow = "context_window"
        }
        var model: AgentModel {
            let known = ModelMetadataTable.resolve(provider: .openai, id: slug)
            return AgentModel(provider: .chatgpt, id: slug, displayName: displayName, contextWindow: contextWindow ?? known.contextWindow,
                              prices: nil, supportsImages: inputModalities?.contains("image") ?? known.supportsImages,
                              isReasoning: known.isReasoning || !efforts.isEmpty)
        }
    }

    @ObservationIgnored private var keychain: KeychainKeyStore?
    private var record = Record()
    @ObservationIgnored private var refreshTask: Task<String, Error>?
    @ObservationIgnored private var network: URLSession?
    @ObservationIgnored private var backgroundObserver: (any NSObjectProtocol)?
    private(set) var catalog: [CatalogEntry] = []
    private(set) var busy = false
    private(set) var signingOut = false
    private(set) var message: String?

    var accounts: [Account] { record.accounts }
    var active: Account? { accounts.first { $0.id == record.activeID } }
    var connected: Bool { active?.session != nil && !signingOut }
    var models: [AgentModel] { catalog.map(\.model) }

    private init() {
        do {
            if let text = try credentialStore().readKey() {
                record = try JSONDecoder().decode(Record.self, from: Data(text.utf8))
            }
        } catch {
            message = Self.storageError(error).localizedDescription
        }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.stopNetwork() }
        }
    }

    private func credentialStore() throws -> KeychainKeyStore {
        if let keychain { return keychain }
        let store = try KeychainKeyStore.hostOnly(service: "studio.blackpaw.appwright.chatgpt-plan", account: "connections")
        keychain = store
        return store
    }

    private func save(_ updated: Record) throws {
        do {
            let data = try JSONEncoder().encode(updated)
            try credentialStore().saveKey(String(decoding: data, as: UTF8.self))
            record = updated
        } catch { throw Self.storageError(error) }
    }

    private static func storageError(_ error: Error) -> ChatGPTConnectionError {
        .storage((error as? KeychainKeyStore.KeychainError)?.status)
    }

    func signIn(existing: Account? = nil) async -> Bool {
        guard !busy else { return false }
        busy = true
        message = nil
        defer { busy = false }
        do {
            // Persist the host before starting an OAuth attempt, even if the user cancels it.
            try save(record)
            if let refreshTask { _ = try? await refreshTask.value }
            let attempt = ChatGPTAuthorization(hostID: record.hostID, existingClient: existing?.id)
            let (callback, port) = try await ChatGPTLoopback(attempt: attempt).run()
            let (tokens, identity) = try await ChatGPTOAuth.exchange(callback, attempt: attempt, port: port)
            guard existing == nil || existing?.subject == identity.sub, let refresh = tokens.refreshToken else {
                throw ChatGPTConnectionError.identity
            }
            let session = Session(access: tokens.accessToken, refresh: refresh,
                                  expires: .now.addingTimeInterval(tokens.expiresIn))
            let account = Account(id: callback.clientID, subject: identity.sub, email: identity.email, session: session)
            var updated = record
            if let index = updated.accounts.firstIndex(where: { $0.id == account.id }) {
                guard updated.accounts[index].subject == account.subject else { throw ChatGPTConnectionError.identity }
                updated.accounts[index] = account
            } else {
                updated.accounts.append(account)
            }
            updated.activeID = account.id
            try save(updated)
            stopNetwork()
            catalog = []
            await refreshCatalog()
            return true
        } catch {
            message = (error as? ChatGPTConnectionError ?? .network).localizedDescription
            return false
        }
    }

    func signOut() async {
        guard !busy, let account = active else { return }
        busy = true
        signingOut = true
        stopNetwork()
        defer { busy = false; signingOut = false }
        if let refreshTask { _ = try? await refreshTask.value }
        let refresh = active?.session?.refresh
        let revoked = if let refresh { await ChatGPTOAuth.revoke(client: account.id, refreshToken: refresh) } else { true }
        var updated = record
        if let index = updated.accounts.firstIndex(where: { $0.id == account.id }) {
            updated.accounts[index].session = nil
        }
        updated.activeID = nil
        catalog = []
        var storageError: ChatGPTConnectionError?
        do { try save(updated) } catch {
            record = updated
            storageError = Self.storageError(error)
        }
        message = if let storageError { storageError.localizedDescription }
                  else if !revoked { ChatGPTConnectionError.revocation.localizedDescription } else { nil }
    }

    func refreshCatalog() async {
        guard connected, let accountID = active?.id else { return }
        do {
            let token = try await accessToken(accountID: accountID)
            var request = URLRequest(url: URL(string: ChatGPTAuthorization.resource + "/models")!, timeoutInterval: 25)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await foregroundSession().data(for: request)
            guard active?.id == accountID, !signingOut else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ChatGPTConnectionError.network }
            struct List: Decodable { let models: [CatalogEntry] }
            catalog = try JSONDecoder().decode(List.self, from: data).models.filter { $0.visibility == "list" }
            message = catalog.isEmpty ? "This ChatGPT account has no available models." : nil
        } catch {
            if active?.id == accountID && !signingOut {
                message = (error as? ChatGPTConnectionError ?? .network).localizedDescription
            }
        }
    }

    func effort(for modelID: String) -> String? {
        guard let account = active,
              let value = record.efforts[account.id + "/" + modelID] else { return nil }
        if let model = catalog.first(where: { $0.id == modelID }), !model.efforts.contains(value) { return nil }
        return value
    }

    func setEffort(_ value: String?, modelID: String) {
        guard let account = active else { return }
        var updated = record
        updated.efforts[account.id + "/" + modelID] = value
        do { try save(updated) } catch { message = Self.storageError(error).localizedDescription }
    }

    func makeBackend(model: AgentModel) -> any AgentBackend {
        guard connected, let accountID = active?.id else { return FailingBackend(error: .missingKey) }
        return RetryingBackend(inner: ChatGPTPlanBackend(model: model, effort: effort(for: model.id), authorize: {
            try await self.accessToken(accountID: accountID)
        }, transport: ChatGPTForegroundTransport(connection: self, accountID: accountID)))
    }

    func accessToken(accountID: String) async throws -> String {
        guard UIApplication.shared.applicationState != .background else { throw ChatGPTConnectionError.foregroundOnly }
        guard connected, let account = active, account.id == accountID, let session = account.session else {
            throw AgentError.unauthorized
        }
        if session.expires.timeIntervalSinceNow > 60 { return session.access }
        if let refreshTask { return try await refreshTask.value }
        guard !busy else { throw AgentError.unauthorized }

        let task = Task<String, Error> {
            defer { refreshTask = nil }
            do {
                let tokens = try await ChatGPTOAuth.refresh(client: account.id, refreshToken: session.refresh)
                guard let newRefresh = tokens.refreshToken, !newRefresh.isEmpty,
                      tokens.scopes.map({ ChatGPTAuthorization.requiredScopes.isSubset(of: $0) }) ?? true,
                      let index = record.accounts.firstIndex(where: { $0.id == account.id })
                else { throw ChatGPTConnectionError.permission }
                var updated = record
                updated.accounts[index].session = Session(access: tokens.accessToken, refresh: newRefresh,
                                                          expires: .now.addingTimeInterval(tokens.expiresIn))
                try save(updated)
                return tokens.accessToken
            } catch ChatGPTConnectionError.expired {
                var updated = record
                if let index = updated.accounts.firstIndex(where: { $0.id == account.id }) { updated.accounts[index].session = nil }
                do { try save(updated) } catch { record = updated }
                catalog = []
                throw AgentError.unauthorized
            }
        }
        refreshTask = task
        return try await task.value
    }

    func foregroundSession() throws -> URLSession {
        guard UIApplication.shared.applicationState != .background else { throw ChatGPTConnectionError.foregroundOnly }
        if let network { return network }
        let session = URLSessionTransport.makeNonRedirectingSession()
        network = session
        return session
    }

    private func stopNetwork() {
        network?.invalidateAndCancel()
        network = nil
    }
}

private struct ChatGPTForegroundTransport: HTTPTransport {
    let connection: ChatGPTConnection
    let accountID: String

    func send(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        let session = try await MainActor.run {
            guard connection.connected, connection.active?.id == accountID else { throw AgentError.unauthorized }
            return try connection.foregroundSession()
        }
        return try await URLSessionTransport(session: session).send(request)
    }
}
