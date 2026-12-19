import CryptoKit
import Foundation
import Network
import Security

public struct PKCEPair: Equatable, Sendable {
    public let verifier: String
    public let challenge: String
    public let state: String

    public static func generate() -> PKCEPair {
        let verifier = randomBase64URL(byteCount: 32)
        let challenge = sha256Base64URL(verifier)
        let state = randomBase64URL(byteCount: 24)
        return PKCEPair(verifier: verifier, challenge: challenge, state: state)
    }

    public static func sha256Base64URL(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return base64URLEncode(Data(digest))
    }

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64URLEncode(Data(bytes))
    }
}

public struct OAuthDiscoveryMetadata: Codable, Equatable, Sendable {
    public let issuer: String
    public let authorizationEndpoint: String
    public let tokenEndpoint: String
    public let registrationEndpoint: String
    public let revocationEndpoint: String?
    public let userinfoEndpoint: String?
    public let dropsEndpoint: String?

    enum CodingKeys: String, CodingKey {
        case issuer
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case registrationEndpoint = "registration_endpoint"
        case revocationEndpoint = "revocation_endpoint"
        case userinfoEndpoint = "userinfo_endpoint"
        case dropsEndpoint = "drops_endpoint"
    }
}

public struct DropDestination: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let description: String?
    public let isDefault: Bool?

    enum CodingKeys: String, CodingKey {
        case id, label, description
        case isDefault = "default"
    }

    public init(id: String, label: String, description: String? = nil, isDefault: Bool? = nil) {
        self.id = id
        self.label = label
        self.description = description
        self.isDefault = isDefault
    }
}

public struct OSAccountSnapshot: Equatable, Sendable {
    public let userName: String
    public let userEmail: String
    public let workspaceName: String
    public let dropsEndpoint: String
    public let destinations: [DropDestination]
}

public struct OAuthSignInResult: Equatable, Sendable {
    public let baseURL: String
    public let accessToken: String
    public let revocationEndpoint: String
    public let account: OSAccountSnapshot
}

public enum OAuthClientError: LocalizedError {
    case invalidURL
    case discoveryFailed(String)
    case registrationFailed(String)
    case loopbackFailed(String)
    case authorizationDenied(String)
    case stateMismatch
    case tokenExchangeFailed(String)
    case cancelled
    case unauthorized

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Enter a valid Laravel OS URL (https://… or http://localhost:…)."
        case .discoveryFailed(let msg):
            return "Could not discover Laravel OS OAuth: \(msg)"
        case .registrationFailed(let msg):
            return "Client registration failed: \(msg)"
        case .loopbackFailed(let msg):
            return "Local callback server error: \(msg)"
        case .authorizationDenied(let msg):
            return msg == "access_denied" ? "Sign-in was cancelled in the browser." : "Authorization failed: \(msg)"
        case .stateMismatch:
            return "OAuth state mismatch — please try signing in again."
        case .tokenExchangeFailed(let msg):
            return "Token exchange failed: \(msg)"
        case .cancelled:
            return "Sign-in cancelled."
        case .unauthorized:
            return "Session revoked or expired — sign in again."
        }
    }
}

public final class OAuthClient {
    private let session: URLSession

    public init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.timeoutIntervalForRequest = 20
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    /// Normalizes a user-typed Laravel OS URL (auto-adding https:// or http:// for loopback/local hosts).
    public static func normalizeBaseURL(_ raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("://") {
            let lower = trimmed.lowercased()
            let isLocal = lower.hasPrefix("localhost")
                || lower.hasPrefix("127.0.0.1")
                || lower.hasPrefix("[::1]")
                || lower.contains(".test")
                || lower.contains(".local")
                || lower.contains(".internal")
            trimmed = (isLocal ? "http://" : "https://") + trimmed
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return WebhookSigner.validateEndpoint(trimmed)
    }

    public func discover(baseURL: URL) async throws -> OAuthDiscoveryMetadata {
        let metaURL = baseURL.appendingPathComponent(".well-known/os-oauth-authorization-server")
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(from: metaURL)
        } catch {
            throw OAuthClientError.discoveryFailed(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw OAuthClientError.discoveryFailed("HTTP \(code) at \(metaURL.path)")
        }
        do {
            return try JSONDecoder().decode(OAuthDiscoveryMetadata.self, from: data)
        } catch {
            throw OAuthClientError.discoveryFailed("Unexpected metadata format")
        }
    }

    /// Executes the full OAuth 2.1 + PKCE (S256) + Dynamic Client Registration + loopback browser handshake.
    public func signIn(
        rawBaseURL: String,
        clientName: String,
        openBrowser: @escaping @Sendable (URL) -> Void
    ) async throws -> OAuthSignInResult {
        guard let baseURL = Self.normalizeBaseURL(rawBaseURL) else {
            throw OAuthClientError.invalidURL
        }

        let metadata = try await discover(baseURL: baseURL)
        let pkce = PKCEPair.generate()

        // 1. Start ephemeral loopback callback listener on 127.0.0.1:<random-port>
        let loopback = LoopbackCallbackServer()
        let port = try await loopback.start()
        defer { loopback.stop() }
        let redirectURI = "http://127.0.0.1:\(port)/callback"

        // 2. Dynamic Client Registration (RFC 7591)
        let clientID = try await registerClient(
            endpoint: metadata.registrationEndpoint,
            clientName: clientName,
            redirectURI: redirectURI
        )

        // 3. Build authorization URL and open default browser
        guard var authComponents = URLComponents(string: metadata.authorizationEndpoint) else {
            throw OAuthClientError.discoveryFailed("Invalid authorization_endpoint")
        }
        authComponents.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "scope", value: "inbox:drop profile:read"),
            URLQueryItem(name: "state", value: pkce.state)
        ]
        guard let authURL = authComponents.url else {
            throw OAuthClientError.discoveryFailed("Could not construct authorization URL")
        }

        openBrowser(authURL)

        // 4. Wait for browser redirect back to loopback callback
        let callback = try await loopback.waitForCallback(timeoutSeconds: 180)
        if let err = callback.error {
            throw OAuthClientError.authorizationDenied(err)
        }
        guard callback.state == pkce.state else {
            throw OAuthClientError.stateMismatch
        }
        guard let code = callback.code, !code.isEmpty else {
            throw OAuthClientError.tokenExchangeFailed("Missing authorization code")
        }

        // 5. Exchange authorization code + PKCE verifier for revocable Bearer token
        let tokenResponse = try await exchangeToken(
            endpoint: metadata.tokenEndpoint,
            code: code,
            clientID: clientID,
            redirectURI: redirectURI,
            verifier: pkce.verifier
        )

        // 6. Hydrate user profile & dynamically discovered drop destinations from /api/me
        let meEndpoint = metadata.userinfoEndpoint ?? baseURL.appendingPathComponent("api/me").absoluteString
        let fallbackDrops = metadata.dropsEndpoint ?? baseURL.appendingPathComponent("api/drops").absoluteString
        let account: OSAccountSnapshot
        if let fetched = try? await fetchAccount(meEndpoint: meEndpoint, token: tokenResponse.accessToken, fallbackDropsEndpoint: fallbackDrops) {
            account = fetched
        } else {
            account = OSAccountSnapshot(
                userName: tokenResponse.user?.name ?? "",
                userEmail: tokenResponse.user?.email ?? "",
                workspaceName: baseURL.host ?? "Laravel OS",
                dropsEndpoint: fallbackDrops,
                destinations: [DropDestination(id: "inbox", label: "Inbox", isDefault: true)]
            )
        }

        return OAuthSignInResult(
            baseURL: baseURL.absoluteString,
            accessToken: tokenResponse.accessToken,
            revocationEndpoint: metadata.revocationEndpoint ?? baseURL.appendingPathComponent("oauth/revoke").absoluteString,
            account: account
        )
    }

    public func fetchAccount(meEndpoint: String, token: String, fallbackDropsEndpoint: String) async throws -> OSAccountSnapshot {
        guard let url = WebhookSigner.validateEndpoint(meEndpoint) else {
            throw OAuthClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw OAuthClientError.discoveryFailed("Invalid /api/me response")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw OAuthClientError.unauthorized
        }
        guard (200...299).contains(http.statusCode) else {
            throw OAuthClientError.discoveryFailed("HTTP \(http.statusCode)")
        }

        struct MePayload: Decodable {
            struct User: Decodable { let name: String?; let email: String? }
            struct Workspace: Decodable { let name: String? }
            struct Drops: Decodable {
                let endpoint: String?
                let destinations: [DropDestination]?
            }
            let user: User?
            let workspace: Workspace?
            let drops: Drops?
        }

        let decoded = try JSONDecoder().decode(MePayload.self, from: data)
        let dests = decoded.drops?.destinations?.isEmpty == false
            ? decoded.drops!.destinations!
            : [DropDestination(id: "inbox", label: "Inbox", isDefault: true)]
        return OSAccountSnapshot(
            userName: decoded.user?.name ?? "",
            userEmail: decoded.user?.email ?? "",
            workspaceName: decoded.workspace?.name ?? (url.host ?? "Laravel OS"),
            dropsEndpoint: decoded.drops?.endpoint ?? fallbackDropsEndpoint,
            destinations: dests
        )
    }

    public func revoke(revocationEndpoint: String, token: String) async {
        guard !token.isEmpty, let url = WebhookSigner.validateEndpoint(revocationEndpoint) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["token": token])
        _ = try? await session.data(for: req)
    }

    // MARK: - Private OAuth Steps

    private func registerClient(endpoint: String, clientName: String, redirectURI: String) async throws -> String {
        guard let url = WebhookSigner.validateEndpoint(endpoint) else {
            throw OAuthClientError.registrationFailed("Invalid registration endpoint")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "client_name": clientName,
            "redirect_uris": [redirectURI]
        ])

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw OAuthClientError.registrationFailed("HTTP \(code)")
        }
        struct RegResp: Decodable { let client_id: String }
        let decoded = try JSONDecoder().decode(RegResp.self, from: data)
        return decoded.client_id
    }

    private struct TokenExchangeResp: Decodable {
        struct User: Decodable { let name: String?; let email: String? }
        let accessToken: String
        let tokenType: String?
        let user: User?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case tokenType = "token_type"
            case user
        }
    }

    private func exchangeToken(
        endpoint: String,
        code: String,
        clientID: String,
        redirectURI: String,
        verifier: String
    ) async throws -> TokenExchangeResp {
        guard let url = WebhookSigner.validateEndpoint(endpoint) else {
            throw OAuthClientError.tokenExchangeFailed("Invalid token endpoint")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "grant_type": "authorization_code",
            "code": code,
            "client_id": clientID,
            "redirect_uri": redirectURI,
            "code_verifier": verifier
        ])

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let codeNum = (response as? HTTPURLResponse)?.statusCode ?? 0
            let msg = String(data: data.prefix(180), encoding: .utf8) ?? "HTTP \(codeNum)"
            throw OAuthClientError.tokenExchangeFailed(msg)
        }
        return try JSONDecoder().decode(TokenExchangeResp.self, from: data)
    }
}

// MARK: - Ephemeral 127.0.0.1 Loopback Callback Server (RFC 8252)

public struct LoopbackCallback: Sendable {
    public let code: String?
    public let state: String?
    public let error: String?
}

public final class LoopbackCallbackServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.aarondfrancis.osdrop.oauth-loopback")
    private var listener: NWListener?
    private var startContinuation: CheckedContinuation<UInt16, Error>?
    private var callbackContinuation: CheckedContinuation<LoopbackCallback, Error>?
    private var completed = false

    public init() {}

    public func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

        let listener = try NWListener(using: params)
        self.listener = listener

        return try await withCheckedThrowingContinuation { cont in
            queue.async {
                self.startContinuation = cont
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if let port = listener.port?.rawValue, port > 0 {
                        self.resumeStart(with: .success(port))
                    } else {
                        self.resumeStart(with: .failure(OAuthClientError.loopbackFailed("No ephemeral port assigned")))
                    }
                case .failed(let err):
                    self.resumeStart(with: .failure(OAuthClientError.loopbackFailed(err.localizedDescription)))
                case .cancelled:
                    self.resumeStart(with: .failure(OAuthClientError.cancelled))
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            listener.start(queue: queue)
        }
    }

    private func resumeStart(with result: Result<UInt16, Error>) {
        guard let cont = startContinuation else { return }
        startContinuation = nil
        switch result {
        case .success(let port): cont.resume(returning: port)
        case .failure(let err): cont.resume(throwing: err)
        }
    }

    public func waitForCallback(timeoutSeconds: UInt64) async throws -> LoopbackCallback {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                queue.async {
                    self.callbackContinuation = cont
                }
                queue.asyncAfter(deadline: .now() + .seconds(Int(timeoutSeconds))) { [weak self] in
                    self?.finish(with: .failure(OAuthClientError.loopbackFailed("Timed out waiting for browser approval")))
                }
            }
        } onCancel: {
            self.stop()
        }
    }

    public func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            self.finishLocked(with: .failure(OAuthClientError.cancelled))
        }
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self else {
                conn.cancel()
                return
            }
            guard let data, let text = String(data: data, encoding: .utf8),
                  let firstLine = text.components(separatedBy: "\r\n").first else {
                self.sendResponse(conn, status: "400 Bad Request", title: "Invalid Request", body: "Could not read OAuth callback.")
                return
            }

            let parts = firstLine.split(separator: " ")
            guard parts.count >= 2, parts[0] == "GET" else {
                self.sendResponse(conn, status: "405 Method Not Allowed", title: "Unsupported Method", body: "Expected GET callback.")
                return
            }

            let target = String(parts[1])
            let comps = URLComponents(string: "http://127.0.0.1" + target)
            guard comps?.path == "/callback" else {
                self.sendResponse(conn, status: "404 Not Found", title: "Not Found", body: "Waiting for OAuth callback.")
                return
            }

            let items = comps?.queryItems ?? []
            let code = items.first(where: { $0.name == "code" })?.value
            let state = items.first(where: { $0.name == "state" })?.value
            let err = items.first(where: { $0.name == "error" })?.value

            if let err {
                self.sendResponse(
                    conn,
                    status: "200 OK",
                    title: "Sign-in cancelled",
                    body: "You can close this tab and return to OS Drop."
                )
                self.finishLocked(with: .success(LoopbackCallback(code: nil, state: state, error: err)))
            } else {
                self.sendResponse(
                    conn,
                    status: "200 OK",
                    title: "Connected to OS Drop",
                    body: "Your Mac is now linked to Laravel OS. You can close this tab."
                )
                self.finishLocked(with: .success(LoopbackCallback(code: code, state: state, error: nil)))
            }
        }
    }

    private func sendResponse(_ conn: NWConnection, status: String, title: String, body: String) {
        let html = """
        <!doctype html><html lang="en"><head><meta charset="utf-8"><title>\(title)</title>
        <style>
        body{margin:0;min-height:100vh;display:grid;place-items:center;background:#111216;color:#f4f5f7;font:15px/1.5 -apple-system,BlinkMacSystemFont,system-ui,sans-serif}
        main{max-width:24rem;padding:1.75rem 2rem;border-radius:16px;background:#1a1c22;border:1px solid #2b2e37;text-align:center;box-shadow:0 18px 50px rgba(0,0,0,.45)}
        h1{margin:0 0 .45rem;font-size:1.2rem;letter-spacing:-.02em}
        p{margin:0;color:#9ea5b3;font-size:.92rem}
        </style></head><body><main><h1>\(title)</h1><p>\(body)</p></main></body></html>
        """
        let payload = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n\(html)"
        conn.send(content: Data(payload.utf8), completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private func finish(with result: Result<LoopbackCallback, Error>) {
        queue.async {
            self.finishLocked(with: result)
        }
    }

    private func finishLocked(with result: Result<LoopbackCallback, Error>) {
        guard !completed else { return }
        completed = true
        let cont = callbackContinuation
        callbackContinuation = nil
        switch result {
        case .success(let cb): cont?.resume(returning: cb)
        case .failure(let err): cont?.resume(throwing: err)
        }
    }
}
