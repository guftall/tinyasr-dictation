import Foundation
import AppKit
import CryptoKit
import Security
import Network

private let issuer = "https://auth.openai.com"
private let resource = "https://api.openai.com/v1"
private let tokenURL = URL(string: issuer + "/api/accounts/oauth/token")!
struct ChatError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
func b64url(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}
private func decode64(_ s: String) -> Data? {
    let v = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    return Data(base64Encoded: v + String(repeating: "=", count: (4-v.count%4)%4))
}
private func randomString() throws -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw ChatError("Secure random generation failed.") }
    return b64url(Data(bytes))
}
private struct Credential: Codable {
    var client: String
    var subject: String
    var email: String?
    var access: String
    var refresh: String
    var id: String
    var scope: String
    var expires: Date
}
private enum Vault {
    static let service = "local.guftall.tinyasr-dictation.chat"
    static func get(_ key: String) throws -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching([kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: key, kSecReturnData: true] as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw ChatError("Keychain read failed.") }
        return data
    }
    static func put(_ key: String, _ data: Data) throws {
        let q = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: key] as CFDictionary
        let status = SecItemUpdate(q, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            let item = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: key, kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as CFDictionary
            guard SecItemAdd(item, nil) == errSecSuccess else { throw ChatError("Keychain write failed.") }
        } else if status != errSecSuccess { throw ChatError("Keychain update failed.") }
    }
    static func remove(_ key: String) throws {
        let status = SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: key] as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ChatError("Keychain deletion failed.") }
    }
}
private func form(_ fields: [String:String]) -> Data {
    var c = URLComponents()
    c.queryItems = fields.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
    return Data((c.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
}
private func postForm(_ url: URL, _ fields: [String:String]) async throws -> Data {
    var r = URLRequest(url: url)
    r.httpMethod = "POST"
    r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    r.httpBody = form(fields)
    let (data, response) = try await URLSession.shared.data(for: r)
    guard let h = response as? HTTPURLResponse, (200..<300).contains(h.statusCode) else { throw ChatError("Authorization request failed. Sign in again if needed.") }
    return data
}
private func der(_ tag: UInt8, _ body: Data) -> Data {
    var n = body.count
    var length: [UInt8] = []
    if n < 128 { length = [UInt8(n)] } else {
        while n > 0 { length.insert(UInt8(n & 255), at: 0); n >>= 8 }
        length.insert(0x80 | UInt8(length.count), at: 0)
    }
    return Data([tag] + length) + body
}
private func integer(_ data: Data) -> Data {
    der(2, (data.first.map { $0 & 0x80 != 0 } == true ? Data([0]) : Data()) + data)
}
// Claim checks run only after the signature is verified. Errors contain no token data.
func validateIdentityClaims(_ claims: [String:Any], client: String, nonce: String?, now: Date = Date()) throws {
    guard claims["iss"] as? String == issuer else { throw ChatError("Identity validation: issuer mismatch.") }
    let audiences: [String]
    if let aud = claims["aud"] as? String { audiences = [aud] }
    else if let aud = claims["aud"] as? [String] { audiences = aud }
    else { throw ChatError("Identity validation: invalid audience format.") }
    guard audiences.contains(client) else { throw ChatError("Identity validation: audience mismatch.") }
    if audiences.count > 1 || claims["azp"] != nil {
        guard claims["azp"] as? String == client else { throw ChatError("Identity validation: authorized party mismatch.") }
    }
    let time = now.timeIntervalSince1970
    guard let exp = claims["exp"] as? Double, exp > time - 5 else { throw ChatError("Identity validation: token expired or expiration missing.") }
    guard let iat = claims["iat"] as? Double, iat <= time + 5 else { throw ChatError("Identity validation: invalid issue time.") }
    if claims["nbf"] != nil {
        guard let nbf = claims["nbf"] as? Double, nbf <= time + 5 else { throw ChatError("Identity validation: token not yet valid.") }
    }
    guard let sub = claims["sub"] as? String, !sub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ChatError("Identity validation: subject missing.") }
    if let nonce {
        guard let actual = claims["nonce"] as? String,
              Data(actual.utf8).count == Data(nonce.utf8).count,
              constantTimeEqual(Data(actual.utf8), Data(nonce.utf8)) else { throw ChatError("Identity validation: nonce mismatch. Retry sign in.") }
    }
}
private func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
}
private func validateID(_ token: String, client: String, nonce: String?) async throws -> [String:Any] {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    guard parts.count == 3, let hd = decode64(parts[0]), let header = (try? JSONSerialization.jsonObject(with: hd)) as? [String:Any],
          header["alg"] as? String == "RS256", let kid = header["kid"] as? String, !kid.isEmpty,
          let payload = decode64(parts[1]), let claims = (try? JSONSerialization.jsonObject(with: payload)) as? [String:Any],
          let signature = decode64(parts[2]) else { throw ChatError("Identity validation: invalid token format or signing header.") }
    let data: Data
    let response: URLResponse
    do { (data, response) = try await URLSession.shared.data(from: URL(string: issuer + "/.well-known/jwks.json")!) }
    catch { throw ChatError("Identity validation: could not reach OpenAI signing keys. Check your connection.") }
    guard (response as? HTTPURLResponse)?.statusCode == 200,
          let jwks = (try? JSONSerialization.jsonObject(with: data)) as? [String:Any],
          let keys = jwks["keys"] as? [[String:Any]],
          let key = keys.first(where: { $0["kid"] as? String == kid && $0["kty"] as? String == "RSA" && ($0["alg"] as? String ?? "RS256") == "RS256" && ($0["use"] as? String ?? "sig") == "sig" }),
          let ns = key["n"] as? String, let es = key["e"] as? String,
          let n = decode64(ns), let e = decode64(es) else { throw ChatError("Identity validation: signing key unavailable. Retry sign in.") }
    let rsa = der(0x30, integer(n) + integer(e))
    let attrs = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
    guard let publicKey = SecKeyCreateWithData(rsa as CFData, attrs, nil) else { throw ChatError("Identity validation: signing key import failed.") }
    guard SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256, Data((parts[0]+"."+parts[1]).utf8) as CFData, signature as CFData, nil) else {
        throw ChatError("Identity validation: signature verification failed.")
    }
    try validateIdentityClaims(claims, client: client, nonce: nonce)
    return claims
}

// A listener bound only to the loopback interface. Reject malformed or unrelated requests.
private final class CallbackListener: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "tinyasr.oauth.callback")
    private var continuation: CheckedContinuation<URL, Error>?
    private var ready: CheckedContinuation<UInt16, Error>?
    private var result: URL?
    init() throws {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: p)
    }
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { c in
            ready = c
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if let port = self.listener.port { self.ready?.resume(returning: port.rawValue); self.ready = nil }
                case .failed(let error):
                    self.ready?.resume(throwing: error); self.ready = nil
                    self.continuation?.resume(throwing: error); self.continuation = nil
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                guard let self else { conn.cancel(); return }
                conn.start(queue: self.queue)
                self.receive(conn, accumulated: Data())
            }
            listener.start(queue: queue)
        }
    }
    private func receive(_ conn: NWConnection, accumulated: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, error in
            guard let self else { conn.cancel(); return }
            let bytes = accumulated + (data ?? Data())
            if bytes.count > 16384 || error != nil { conn.cancel(); return }
            if let request = String(data: bytes, encoding: .utf8), request.contains("\r\n\r\n") {
                let first = request.components(separatedBy: "\r\n")[0].components(separatedBy: " ")
                var url: URL?
                if first.count >= 2, first[0] == "GET", first[1].hasPrefix("/auth/callback?") {
                    url = URL(string: "http://127.0.0.1:\(self.listener.port?.rawValue ?? 0)" + first[1])
                }
                let body = url == nil ? "Invalid request." : "Return to TinyASR Dictation."
                let reply = "HTTP/1.1 \(url == nil ? "400 Bad Request" : "200 OK")\r\nContent-Type: text/plain\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
                conn.send(content: Data(reply.utf8), completion: .contentProcessed { _ in conn.cancel() })
                if let url { self.result = url; self.continuation?.resume(returning: url); self.continuation = nil; self.listener.cancel() }
            } else if done { conn.cancel() } else { self.receive(conn, accumulated: bytes) }
        }
    }
    func wait() async throws -> URL {
        try await withCheckedThrowingContinuation { c in
            queue.async {
                if let result = self.result { c.resume(returning: result); return }
                self.continuation = c
                self.queue.asyncAfter(deadline: .now() + 300) {
                    self.continuation?.resume(throwing: ChatError("Sign in timed out."))
                    self.continuation = nil
                    self.listener.cancel()
                }
            }
        }
    }
}

@MainActor final class ChatProvider: ObservableObject {
    static let shared = ChatProvider()
    private(set) static var cachedModels: [ChatModel] = []
    @Published private(set) var signedIn = false
    @Published private(set) var busy = false
    @Published private(set) var models: [ChatModel] = []
    @Published var error: String?
    private var credential: Credential?
    private var client: String?
    private var subject: String?
    private var host = ""
    init() {
        do {
            if let d = try Vault.get("credentials") {
                let saved = try JSONDecoder().decode(Credential.self, from: d)
                credential = saved; client = saved.client; subject = saved.subject; signedIn = true
            }
        } catch { self.error = error.localizedDescription }
    }
    private func prepareRegistration() throws {
        if host.isEmpty {
            if let d = try Vault.get("host"), let s = String(data: d, encoding: .utf8) { host = s }
            else { host = "urn:uuid:" + UUID().uuidString.lowercased(); try Vault.put("host", Data(host.utf8)) }
        }
        if client == nil, let d = try Vault.get("registration"),
           let r = try JSONSerialization.jsonObject(with: d) as? [String:String] {
            client = r["client"]; subject = r["subject"]
        }
    }
    private func save(_ c: Credential) throws {
        try Vault.put("credentials", JSONEncoder().encode(c))
        credential = c; signedIn = true
    }
    func signIn() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do {
            try prepareRegistration()
            let listener = try CallbackListener()
            let port = try await listener.start()
            let redirect = "http://127.0.0.1:\(port)/auth/callback"
            let state = try randomString(), nonce = try randomString(), verifier = try randomString()
            var params = ["client_id": client ?? "dynamic_agent_client", "ext_agent_host_id": host, "response_type": "code", "redirect_uri": redirect, "scope": "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct", "resource": resource, "state": state, "nonce": nonce, "code_challenge_method": "S256", "code_challenge": b64url(Data(SHA256.hash(data: Data(verifier.utf8))))]
            if client == nil { params["agent_name_hint"] = "TinyASR Dictation" }
            if let credential { params["id_token_hint"] = credential.id }
            var url = URLComponents(string: issuer + "/api/accounts/authorize")!
            url.percentEncodedQuery = String(data: form(params), encoding: .utf8)
            guard let auth = url.url, NSWorkspace.shared.open(auth) else { throw ChatError("Could not open browser.") }
            let callback = try await listener.wait()
            let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func value(_ name: String) -> String? {
                let matches = items.filter { $0.name == name }
                return matches.count == 1 ? matches[0].value : nil
            }
            guard value("state") == state else { throw ChatError("Invalid sign-in state.") }
            guard value("error") == nil, let code = value("code") else { throw ChatError("Sign in was declined or failed.") }
            guard let issued = client ?? value("client_id"), issued != "dynamic_agent_client", value("client_id") == nil || value("client_id") == issued else { throw ChatError("Invalid client registration.") }
            let data = try await postForm(tokenURL, ["grant_type":"authorization_code", "client_id":issued, "code":code, "code_verifier":verifier, "redirect_uri":redirect, "resource":resource])
            let c = try await parse(data, client: issued, nonce: nonce, expected: subject)
            try Vault.put("registration", JSONSerialization.data(withJSONObject: ["client":issued,"subject":c.subject]))
            client = issued; subject = c.subject
            try save(c)
            try await loadModels()
        } catch { self.error = error.localizedDescription }
    }
    private func parse(_ data: Data, client: String, nonce: String?, expected: String?, previous: Credential? = nil) async throws -> Credential {
        guard let j = try JSONSerialization.jsonObject(with: data) as? [String:Any],
              let access = j["access_token"] as? String, !access.isEmpty,
              let refresh = (j["refresh_token"] as? String) ?? previous?.refresh,
              let id = (j["id_token"] as? String) ?? previous?.id,
              let scope = (j["scope"] as? String) ?? previous?.scope,
              Set(scope.split(separator: " ")).isSuperset(of: ["chatgpt.tokens.use.direct", "resource.invoke"]),
              let expires = j["expires_in"] as? Double, expires > 0 else { throw ChatError("ChatGPT plan permission or token response missing.") }
        if j["id_token"] == nil, let previous {
            return Credential(client: client, subject: previous.subject, email: previous.email, access: access, refresh: refresh, id: id, scope: scope, expires: Date().addingTimeInterval(expires))
        }
        let claims = try await validateID(id, client: client, nonce: nonce)
        guard let sub = claims["sub"] as? String, expected == nil || sub == expected else { throw ChatError("Account identity changed.") }
        return Credential(client: client, subject: sub, email: claims["email"] as? String ?? previous?.email, access: access, refresh: refresh, id: id, scope: scope, expires: Date().addingTimeInterval(expires))
    }
    private var refreshTask: Task<String, Error>?
    func accessToken() async throws -> String {
        if let refreshTask { return try await refreshTask.value }
        guard let c = credential else { throw ChatError("Sign in with ChatGPT first.") }
        if c.expires.timeIntervalSinceNow > 60 { return c.access }
        let task = Task { @MainActor in
            let data = try await postForm(tokenURL, ["grant_type":"refresh_token","client_id":c.client,"refresh_token":c.refresh,"resource":resource])
            let next = try await self.parse(data, client: c.client, nonce: nil, expected: c.subject, previous: c)
            try self.save(next)
            return next.access
        }
        refreshTask = task
        defer { refreshTask = nil }
        return try await task.value
    }
    struct Catalog: Decodable { let models: [ChatModel] }
    func loadModels() async throws {
        let token = try await accessToken()
        var r = URLRequest(url: URL(string: resource + "/models")!)
        r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: r)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ChatError("Could not load available models.") }
        models = try JSONDecoder().decode(Catalog.self, from: data).models.filter { $0.visibility == "list" }
        Self.cachedModels = models
        guard !models.isEmpty else { throw ChatError("No models available for this account.") }
    }
    func signOut() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        if let refreshTask { _ = try? await refreshTask.value }
        var revoked = true
        if let c = credential {
            do {
                _ = try await postForm(URL(string: issuer + "/api/accounts/oauth/revoke")!, ["token":c.refresh,"token_type_hint":"refresh_token","client_id":c.client])
            } catch { revoked = false }
        }
        do {
            try Vault.remove("credentials")
            credential = nil; signedIn = false; models = []; Self.cachedModels = []
            if !revoked { error = "Signed out locally. Remote revocation was not confirmed. Disconnect the app in ChatGPT Settings." }
        } catch { self.error = error.localizedDescription }
    }
    func stream(model: String, messages: [ChatMessage], delta: @escaping (String) throws -> Void) async throws {
        let token = try await accessToken()
        var r = URLRequest(url: URL(string: resource + "/responses")!)
        r.httpMethod = "POST"
        r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["model":model, "input":messages.map { ["role":$0.role,"content":$0.text] }, "store":false, "stream":true])
        let (bytes, response) = try await URLSession.shared.bytes(for: r)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ChatError("Chat request failed. Check your plan or sign in again.") }
        var completed = false
        for try await line in bytes.lines {
            try Task.checkCancellation()
            switch try decodeChatEvent(line) {
            case .delta(let s): try delta(s)
            case .completed: completed = true
            case .ignored: break
            }
        }
        guard completed else { throw ChatError("Response stream ended before completion.") }
    }
}
struct ChatModel: Decodable, Identifiable {
    let slug: String
    let display_name: String
    let visibility: String
    var id: String { slug }
}
struct ChatMessage: Identifiable {
    let id = UUID()
    let role: String
    var text: String
}

enum ChatEvent: Equatable {
    case delta(String), completed, ignored
}
func decodeChatEvent(_ line: String) throws -> ChatEvent {
    guard line.hasPrefix("data: ") else { return .ignored }
    let data = Data(line.dropFirst(6).utf8)
    guard let event = try? JSONSerialization.jsonObject(with: data) as? [String:Any],
          let type = event["type"] as? String else { return .ignored }
    switch type {
    case "response.output_text.delta":
        guard let delta = event["delta"] as? String else { throw ChatError("Invalid response delta.") }
        return .delta(delta)
    case "response.completed": return .completed
    case "response.failed", "response.incomplete", "error": throw ChatError("Response failed or usage is unavailable.")
    default: return .ignored
    }
}
