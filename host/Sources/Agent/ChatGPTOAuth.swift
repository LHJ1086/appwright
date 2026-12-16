import CryptoKit
import EditRunKit
import Foundation
import Security

enum ChatGPTConnectionError: LocalizedError {
    case cancelled, callback, identity, permission, signedOut, foregroundOnly, network, revocation, expired
    case storage(Int32?)
    var errorDescription: String? {
        switch self {
        case .cancelled: "ChatGPT sign-in was cancelled or timed out."
        case .callback: "ChatGPT sign-in could not be completed. Try signing in again."
        case .identity: "Appwright could not verify the ChatGPT account."
        case .permission: "Allow Appwright to use your ChatGPT plan when you sign in."
        case .signedOut, .expired: "Sign in with ChatGPT in Settings to use this model."
        case .foregroundOnly: "Return to Appwright to continue using your ChatGPT plan."
        case .network: "Appwright could not connect to OpenAI. Check your connection and try again."
        case .revocation: "Signed out on this device. To confirm remote removal, disconnect Appwright in ChatGPT settings."
        case .storage(let status):
            "Appwright could not access its private Keychain for ChatGPT sign-in."
                + (status.map { " Keychain error \($0)." } ?? " Check the app’s signing configuration.")
        }
    }
}

struct ChatGPTAuthorization {
    static let issuer = "https://auth.openai.com"
    static let resource = "https://api.openai.com/v1"
    static let callbackPath = "/auth/callback"
    static let scope = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    static let requiredScopes: Set<String> = ["resource.invoke", "chatgpt.tokens.use.direct"]
    let state = Self.randomValue()
    let nonce = Self.randomValue()
    let verifier = Self.randomValue()
    let hostID: String
    let existingClient: String?

    func redirect(_ port: UInt16) -> String { "http://127.0.0.1:\(port)\(Self.callbackPath)" }

    func url(port: UInt16) -> URL {
        var components = URLComponents(string: Self.issuer + "/api/accounts/authorize")!
        var fields = [
            "client_id": existingClient ?? "dynamic_agent_client", "ext_agent_host_id": hostID,
            "response_type": "code", "redirect_uri": redirect(port), "scope": Self.scope,
            "resource": Self.resource, "state": state, "nonce": nonce, "code_challenge_method": "S256",
            "code_challenge": Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        ]
        if existingClient == nil { fields["agent_name_hint"] = "Appwright" }
        components.queryItems = fields.sorted(by: { $0.key < $1.key }).map { URLQueryItem(name: $0.key, value: $0.value) }
        return components.url!
    }

    struct Callback {
        let code: String
        let clientID: String
    }

    /// Ignore unrelated requests without consuming the pending authorization.
    func callback(_ target: String, port: UInt16) -> Result<Callback, ChatGPTConnectionError>? {
        guard target.hasPrefix(Self.callbackPath + "?"),
              let url = URLComponents(string: "http://127.0.0.1:\(port)" + target),
              url.fragment == nil, url.path == Self.callbackPath else { return nil }
        let fields = Dictionary(grouping: url.queryItems ?? [], by: \.name)
        guard fields["state"]?.count == 1, fields["state"]?.first?.value == state else { return nil }
        guard fields["error"] == nil else { return .failure(.cancelled) }
        guard fields["code"]?.count == 1, let code = fields["code"]?.first?.value, !code.isEmpty,
              (fields["client_id"]?.count ?? 0) <= 1 else { return .failure(.callback) }
        let returned = fields["client_id"]?.first?.value
        if let existingClient, let returned, returned != existingClient { return .failure(.identity) }
        guard let id = existingClient ?? returned, id.hasPrefix("oaiapp_") else { return .failure(.callback) }
        return .success(Callback(code: code, clientID: id))
    }

    private static func randomValue() -> String {
        var rng = SystemRandomNumberGenerator()
        return base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &rng) }))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: Substring) -> Data? {
        let value = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: value + String(repeating: "=", count: (4 - value.count % 4) % 4))
    }
}

enum ChatGPTOAuth {
    private static let issuer = ChatGPTAuthorization.issuer
    private static let tokenURL = URL(string: issuer + "/api/accounts/oauth/token")!
    private static let keysURL = URL(string: issuer + "/.well-known/jwks.json")!
    // OpenAI publishes this endpoint in its OpenID configuration. Keep credential destinations fixed.
    private static let revokeURL = URL(string: issuer + "/api/accounts/oauth/revoke")!
    private static let http = URLSessionTransport.makeNonRedirectingSession()

    struct Tokens: Codable {
        let accessToken: String
        let refreshToken: String?
        let idToken: String?
        let scope: String?
        let tokenType: String
        let expiresIn: Double
        var scopes: Set<String>? { scope.map { Set($0.split(separator: " ").map(String.init)) } }

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token", refreshToken = "refresh_token", idToken = "id_token"
            case tokenType = "token_type", expiresIn = "expires_in", scope
        }
    }

    struct Identity: Decodable {
        let sub: String
        let email: String?
        let iss: String
        let aud: [String]
        let exp: Double
        let nonce: String
        init(from decoder: Decoder) throws {
            let claims = try decoder.container(keyedBy: CodingKeys.self)
            sub = try claims.decode(String.self, forKey: .sub)
            email = try claims.decodeIfPresent(String.self, forKey: .email)
            iss = try claims.decode(String.self, forKey: .iss)
            exp = try claims.decode(Double.self, forKey: .exp)
            nonce = try claims.decode(String.self, forKey: .nonce)
            if let audience = try? claims.decode(String.self, forKey: .aud) { aud = [audience] }
            else { aud = try claims.decode([String].self, forKey: .aud) }
        }
        private enum CodingKeys: String, CodingKey { case sub, email, iss, aud, exp, nonce }
    }

    static func exchange(_ callback: ChatGPTAuthorization.Callback, attempt: ChatGPTAuthorization, port: UInt16) async throws
        -> (Tokens, Identity) {
        let tokens = try await token([
            "grant_type": "authorization_code", "client_id": callback.clientID, "code": callback.code,
            "code_verifier": attempt.verifier, "redirect_uri": attempt.redirect(port), "resource": ChatGPTAuthorization.resource
        ])
        guard tokens.scopes.map({ ChatGPTAuthorization.requiredScopes.isSubset(of: $0) }) == true,
              tokens.refreshToken?.isEmpty == false else { throw ChatGPTConnectionError.permission }
        guard let id = tokens.idToken else { throw ChatGPTConnectionError.identity }
        let identity = try await validate(id, client: callback.clientID, nonce: attempt.nonce)
        return (tokens, identity)
    }

    static func refresh(client: String, refreshToken: String) async throws -> Tokens {
        try await token(["grant_type": "refresh_token", "client_id": client, "refresh_token": refreshToken,
                         "resource": ChatGPTAuthorization.resource])
    }

    static func revoke(client: String, refreshToken: String) async -> Bool {
        for attempt in 0..<2 {
            do {
                let (_, response) = try await http.data(for: form(revokeURL, [
                    "client_id": client, "token_type_hint": "refresh_token", "token": refreshToken
                ]))
                guard let status = (response as? HTTPURLResponse)?.statusCode else { return false }
                if status == 200 { return true }
                if status < 500 { return false }
            } catch { /* Retry a network failure while the token is still in memory. */ }
            if attempt == 0 { try? await Task.sleep(for: .seconds(1)) }
        }
        return false
    }

    private static func form(_ url: URL, _ fields: [String: String]) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 25)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        request.httpBody = Data(fields.sorted(by: { $0.key < $1.key }).map {
            "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: safe)!)"
        }.joined(separator: "&").utf8)
        return request
    }

    private static func token(_ fields: [String: String]) async throws -> Tokens {
        let (data, response) = try await http.data(for: form(tokenURL, fields))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            if (try? JSONValue.parse(String(decoding: data, as: UTF8.self)))?["error"]?.stringValue == "invalid_grant" {
                throw ChatGPTConnectionError.expired
            }
            throw ChatGPTConnectionError.callback
        }
        guard let tokens = try? JSONDecoder().decode(Tokens.self, from: data),
              tokens.tokenType.lowercased() == "bearer", tokens.expiresIn.isFinite, tokens.expiresIn > 0,
              ClaudeRequest.isWellFormed(tokens.accessToken)
        else { throw ChatGPTConnectionError.callback }
        return tokens
    }

    private struct Header: Decodable { let alg: String; let kid: String }
    private struct JWK: Decodable { let kty: String; let kid: String; let n: String; let e: String }
    private struct JWKS: Decodable { let keys: [JWK] }

    private static func validate(_ token: String, client: String, nonce: String) async throws -> Identity {
        let pieces = token.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 3, let headerData = ChatGPTAuthorization.decode(pieces[0]),
              let claims = ChatGPTAuthorization.decode(pieces[1]), let signature = ChatGPTAuthorization.decode(pieces[2]),
              let header = try? JSONDecoder().decode(Header.self, from: headerData), header.alg == "RS256"
        else { throw ChatGPTConnectionError.identity }

        let (data, response) = try await http.data(from: keysURL)
        let jwks = try? JSONDecoder().decode(JWKS.self, from: data)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let jwk = jwks?.keys.first(where: { $0.kid == header.kid && $0.kty == "RSA" }),
              let n = ChatGPTAuthorization.decode(jwk.n[...]), let e = ChatGPTAuthorization.decode(jwk.e[...]),
              !n.isEmpty, !e.isEmpty else { throw ChatGPTConnectionError.identity }
        let keyData = der(tag: 0x30, bytes: integer(n) + integer(e))
        let attributes = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
        guard let key = SecKeyCreateWithData(keyData as CFData, attributes as CFDictionary, nil),
              SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                                    Data("\(pieces[0]).\(pieces[1])".utf8) as CFData, signature as CFData, nil),
              let identity = try? JSONDecoder().decode(Identity.self, from: claims),
              identity.iss == issuer, identity.aud == [client], identity.nonce == nonce,
              identity.exp > Date().timeIntervalSince1970, !identity.sub.isEmpty
        else { throw ChatGPTConnectionError.identity }
        return identity
    }

    private static func integer(_ bytes: Data) -> Data {
        let unsigned = Data(bytes.drop(while: { $0 == 0 }))
        guard let first = unsigned.first else { return der(tag: 0x02, bytes: Data([0])) }
        return der(tag: 0x02, bytes: first & 0x80 == 0 ? unsigned : Data([0]) + unsigned)
    }

    private static func der(tag: UInt8, bytes: Data) -> Data {
        if bytes.count < 128 { return Data([tag, UInt8(bytes.count)]) + bytes }
        var remaining = bytes.count
        var length = [UInt8]()
        while remaining > 0 {
            length.insert(UInt8(remaining & 0xff), at: 0)
            remaining >>= 8
        }
        return Data([tag, 0x80 | UInt8(length.count)] + length) + bytes
    }
}
