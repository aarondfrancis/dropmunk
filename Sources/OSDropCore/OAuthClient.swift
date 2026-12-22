import CryptoKit
import Foundation
import Network
import Security

public struct PKCEPair: Equatable, Sendable {
    public let verifier: String
    public let challenge: String
    public let state: String

    public static func generate(
        randomGenerator: (Int) throws -> Data = PKCEPair.secureRandomBytes
    ) throws -> PKCEPair {
        let verifier = base64URLEncode(try randomGenerator(32))
        let challenge = sha256Base64URL(verifier)
        let state = base64URLEncode(try randomGenerator(24))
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

    public static func secureRandomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else {
            throw OAuthClientError.randomGenerationFailed(status)
        }
        return Data(bytes)
    }
}

public enum OAuthDropScope: String, Codable, Sendable {
    case inbox = "inbox:drop"
    case destinations = "drops:write"
}

public struct OAuthDiscoveryMetadata: Codable, Equatable, Sendable {
    public let issuer: String
    public let scopesSupported: [String]?
    var dropScope: OAuthDropScope {
        scopesSupported?.contains(OAuthDropScope.destinations.rawValue) == true ? .destinations : .inbox
    }
    public let authorizationEndpoint: String
    public let tokenEndpoint: String
    public let registrationEndpoint: String
    public let revocationEndpoint: String?
    public let authorizationResponseIssParameterSupported: Bool?

    enum CodingKeys: String, CodingKey {
        case issuer
        case scopesSupported = "scopes_supported"
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case registrationEndpoint = "registration_endpoint"
        case revocationEndpoint = "revocation_endpoint"
        case authorizationResponseIssParameterSupported = "authorization_response_iss_parameter_supported"
    }

    public init(
        issuer: String,
        authorizationEndpoint: String,
        tokenEndpoint: String,
        registrationEndpoint: String,
        revocationEndpoint: String? = nil,
        authorizationResponseIssParameterSupported: Bool? = nil,
        scopesSupported: [String]? = nil
    ) {
        self.issuer = issuer
        self.scopesSupported = scopesSupported
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
        self.registrationEndpoint = registrationEndpoint
        self.revocationEndpoint = revocationEndpoint
        self.authorizationResponseIssParameterSupported = authorizationResponseIssParameterSupported
    }
}

public struct OAuthSignInResult: Equatable, Sendable {
    public let baseURL: String
    public let accessToken: String
    public let clientID: String
    public let revocationEndpoint: String
    public let account: OSAccountSnapshot
    public let dropScope: OAuthDropScope

    public init(
        baseURL: String,
        accessToken: String,
        clientID: String = "",
        revocationEndpoint: String,
        account: OSAccountSnapshot,
        dropScope: OAuthDropScope = .destinations
    ) {
        self.baseURL = baseURL
        self.accessToken = accessToken
        self.clientID = clientID
        self.revocationEndpoint = revocationEndpoint
        self.account = account
        self.dropScope = dropScope
    }
}

public enum OAuthClientError: LocalizedError, Sendable {
    case invalidURL
    case randomGenerationFailed(OSStatus)
    case browserLaunchFailed
    case discoveryFailed(String)
    case registrationFailed(String)
    case loopbackFailed(String)
    case authorizationDenied(String)
    case stateMismatch
    case tokenExchangeFailed(String)
    case accountFetchFailed(String)
    case invalidDestinations
    case missingProfilePermission
    case missingDropPermission
    case cancelled
    case unauthorized

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Enter a valid server URL (https://… or http://localhost:…)."
        case .randomGenerationFailed(let status):
            return "Could not generate cryptographic PKCE verifier (OSStatus \(status))."
        case .browserLaunchFailed:
            return "Could not open your default browser to approve sign-in."
        case .discoveryFailed(let msg):
            return "Could not discover the OAuth server: \(msg)"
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
        case .accountFetchFailed(let msg):
            return "Could not load your account: \(msg)"
        case .invalidDestinations:
            return "The server returned an invalid list of drop destinations. Check the server and refresh."
        case .missingProfilePermission:
            return "The server didn’t grant permission to read your profile."
        case .missingDropPermission:
            return "This account hasn’t granted access to any drop destinations."
        case .cancelled:
            return "Sign-in cancelled."
        case .unauthorized:
            return "Session revoked or expired — sign in again."
        }
    }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Never follow redirects when sending OAuth/Bearer credentials or discovering endpoints.
        completionHandler(nil)
    }
}

public final class OAuthClient: Sendable {
    static let maxResponseBytes = 1 << 20
    private let session: URLSession

    public init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.timeoutIntervalForRequest = 20
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    /// OAuth responses are small. Stop reading a server that sends more than the limit.
    private func load(
        _ request: URLRequest, failure: (String) -> OAuthClientError
    ) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw failure("Invalid server response") }
        var data = Data()
        for try await byte in bytes {
            guard data.count < Self.maxResponseBytes else {
                // A failure is described by its status, so a cut-off body is enough.
                guard (200...299).contains(http.statusCode) else { break }
                throw failure("The server’s response was too large.")
            }
            data.append(byte)
        }
        return (data, http)
    }

    /// Server text can contain anything. Only show error codes defined by OAuth.
    private static func recognizedErrorCode(_ code: String?) -> String? {
        let known: Set<String> = [
            "access_denied", "invalid_client", "invalid_grant", "invalid_request", "invalid_scope", "server_error",
            "temporarily_unavailable", "unauthorized_client", "unsupported_grant_type", "unsupported_response_type"
        ]
        return code.flatMap { known.contains($0) ? $0 : nil }
    }

    private static func isLoopbackHost(_ rawHost: String) -> Bool {
        let bare = rawHost.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return bare == "localhost" || bare == "127.0.0.1" || bare == "::1"
    }

    public static func isSameOrigin(_ candidate: URL, as base: URL) -> Bool {
        guard let cScheme = candidate.scheme?.lowercased(),
              let bScheme = base.scheme?.lowercased(),
              cScheme == bScheme,
              let cHost = candidate.host?.lowercased(),
              let bHost = base.host?.lowercased(),
              cHost == bHost else {
            return false
        }
        let defaultPort = cScheme == "https" ? 443 : 80
        return (candidate.port ?? defaultPort) == (base.port ?? defaultPort)
    }

    public static func validateSameOriginEndpoint(_ raw: String, baseURL: URL) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host?.lowercased(),
              !host.isEmpty,
              comps.user == nil,
              comps.password == nil, comps.fragment == nil,
              (scheme == "https" || (scheme == "http" && isLoopbackHost(host))),
              let url = comps.url,
              isSameOrigin(url, as: baseURL) else {
            return nil
        }
        return url
    }

    public static func formEncodedBody(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }

    /// Normalizes a user-typed server origin (HTTPS everywhere; HTTP strictly on loopback).
    /// Lowercases scheme/host, strips default ports (:443/:80), and rejects path/query/fragment.
    public static func normalizeBaseURL(_ raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("://") {
            let lower = trimmed.lowercased()
            let isLoopback = lower == "localhost"
                || lower.hasPrefix("localhost:")
                || lower.hasPrefix("localhost/")
                || lower == "127.0.0.1"
                || lower.hasPrefix("127.0.0.1:")
                || lower.hasPrefix("127.0.0.1/")
                || lower == "[::1]"
                || lower.hasPrefix("[::1]:")
                || lower.hasPrefix("[::1]/")
            trimmed = (isLoopback ? "http://" : "https://") + trimmed
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard var components = URLComponents(string: trimmed),
              let rawScheme = components.scheme?.lowercased(),
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty || components.path == "/" else {
            return nil
        }
        guard rawScheme == "https" || (rawScheme == "http" && isLoopbackHost(rawHost)) else {
            return nil
        }
        components.scheme = rawScheme
        components.host = rawHost
        components.path = ""
        if (rawScheme == "https" && components.port == 443) || (rawScheme == "http" && components.port == 80) {
            components.port = nil
        }
        return components.url
    }

    public func discover(baseURL: URL) async throws -> OAuthDiscoveryMetadata {
        let metaURL = baseURL.appendingPathComponent(".well-known/oauth-authorization-server")
        let (data, http): (Data, HTTPURLResponse)
        do {
            (data, http) = try await load(URLRequest(url: metaURL), failure: OAuthClientError.discoveryFailed)
        } catch let error as OAuthClientError {
            throw error
        } catch {
            throw OAuthClientError.discoveryFailed(error.localizedDescription)
        }
        guard (200...299).contains(http.statusCode) else {
            throw OAuthClientError.discoveryFailed("HTTP \(http.statusCode) at \(metaURL.path)")
        }
        let metadata: OAuthDiscoveryMetadata
        do {
            metadata = try JSONDecoder().decode(OAuthDiscoveryMetadata.self, from: data)
        } catch {
            throw OAuthClientError.discoveryFailed("Unexpected metadata format")
        }
        try Self.validateDiscovery(metadata, baseURL: baseURL)
        return metadata
    }

    public static func validateDiscovery(_ metadata: OAuthDiscoveryMetadata, baseURL: URL) throws {
        guard let expected = normalizeBaseURL(baseURL.absoluteString),
              let actual = normalizeBaseURL(metadata.issuer),
              actual.absoluteString == expected.absoluteString else {
            throw OAuthClientError.discoveryFailed("Issuer mismatch")
        }
        for (name, raw) in [
            ("authorization_endpoint", metadata.authorizationEndpoint),
            ("token_endpoint", metadata.tokenEndpoint),
            ("registration_endpoint", metadata.registrationEndpoint),
        ] {
            guard validateSameOriginEndpoint(raw, baseURL: expected) != nil else {
                throw OAuthClientError.discoveryFailed("Untrusted \(name)")
            }
        }
        if let raw = metadata.revocationEndpoint {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, validateSameOriginEndpoint(trimmed, baseURL: expected) != nil else {
                throw OAuthClientError.discoveryFailed("Untrusted revocation_endpoint")
            }
        }
    }

    private final class AtomicFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        func get() -> Bool { lock.withLock { value } }
    }

    /// Executes the full OAuth 2.1 + PKCE (S256) + Dynamic Client Registration + loopback browser handshake.
    public func signIn(
        rawBaseURL: String,
        clientName: String,
        openBrowser: @escaping @Sendable (URL) async -> Bool
    ) async throws -> OAuthSignInResult {
        guard let baseURL = Self.normalizeBaseURL(rawBaseURL) else {
            throw OAuthClientError.invalidURL
        }

        let metadata = try await discover(baseURL: baseURL)
        let pkce = try PKCEPair.generate()

        // 1. Start ephemeral loopback callback listener on 127.0.0.1:<random-port>.
        // Wrong-state requests receive 400 and do not abort the pending sign-in.
        let loopback = LoopbackCallbackServer(expectedState: pkce.state)
        defer { loopback.stop() }
        let port = try await loopback.start(timeoutSeconds: 10)
        let redirectURI = "http://127.0.0.1:\(port)/callback"

        // 2. Dynamic Client Registration (RFC 7591)
        let clientID = try await registerClient(
            endpoint: metadata.registrationEndpoint,
            baseURL: baseURL,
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
            URLQueryItem(name: "scope", value: "\(metadata.dropScope.rawValue) profile:read"),
            URLQueryItem(name: "state", value: pkce.state)
        ]
        guard let authURL = authComponents.url else {
            throw OAuthClientError.discoveryFailed("Could not construct authorization URL")
        }

        try Task.checkCancellation()
        guard await openBrowser(authURL) else {
            throw OAuthClientError.browserLaunchFailed
        }

        // 4. Wait for browser redirect back to loopback callback; verify state & RFC 9207 iss even on denial.
        let callback = try await loopback.waitForCallback(timeoutSeconds: 180)
        guard callback.state == pkce.state else {
            throw OAuthClientError.stateMismatch
        }
        if let callbackIss = callback.issuer, !callbackIss.isEmpty {
            guard let normalizedIss = Self.normalizeBaseURL(callbackIss),
                  normalizedIss.absoluteString == baseURL.absoluteString else {
                throw OAuthClientError.discoveryFailed("Issuer mismatch in authorization callback")
            }
        } else if metadata.authorizationResponseIssParameterSupported == true {
            throw OAuthClientError.discoveryFailed("Missing issuer in authorization callback")
        }
        if let err = callback.error {
            throw OAuthClientError.authorizationDenied(
                Self.recognizedErrorCode(err) ?? "The server returned an unrecognized error."
            )
        }
        guard let code = callback.code, !code.isEmpty else {
            throw OAuthClientError.tokenExchangeFailed("Missing authorization code")
        }

        // 5-6. Run exchange + scope validation + /api/me + guaranteed single best-effort revoke in one
        // detached unit so parent cancellation or any post-exchange failure always revokes the minted token once.
        let revocationEndpoint = metadata.revocationEndpoint ?? baseURL.appendingPathComponent("oauth/revoke").absoluteString
        let meEndpoint = baseURL.appendingPathComponent("api/me").absoluteString
        let parentCancelled = AtomicFlag()
        if Task.isCancelled {
            parentCancelled.set()
            throw CancellationError()
        }

        let exchangeTask = Task.detached(priority: .userInitiated) { [self] () throws -> OAuthSignInResult in
            let tokenResponse = try await self.exchangeToken(
                endpoint: metadata.tokenEndpoint,
                baseURL: baseURL,
                code: code,
                clientID: clientID,
                redirectURI: redirectURI,
                verifier: pkce.verifier
            )
            do {
                if parentCancelled.get() {
                    throw CancellationError()
                }
                guard !tokenResponse.accessToken.isEmpty,
                      tokenResponse.tokenType?.caseInsensitiveCompare("Bearer") == .orderedSame else {
                    throw OAuthClientError.tokenExchangeFailed("Unsupported token_type")
                }
                // The server contract requires scope. Never assume that an omitted value grants access.
                guard let scope = tokenResponse.scope else {
                    throw OAuthClientError.tokenExchangeFailed("The server didn’t report which permissions it granted.")
                }
                let granted = Set(scope.split(whereSeparator: { $0.isWhitespace }).map(String.init))
                if !granted.contains("profile:read") {
                    throw OAuthClientError.missingProfilePermission
                }
                if !granted.contains(metadata.dropScope.rawValue) {
                    throw OAuthClientError.missingDropPermission
                }
                let account = try await self.fetchAccount(
                    meEndpoint: meEndpoint,
                    token: tokenResponse.accessToken,
                    baseURL: baseURL
                )
                if parentCancelled.get() {
                    throw CancellationError()
                }
                return OAuthSignInResult(
                    baseURL: baseURL.absoluteString,
                    accessToken: tokenResponse.accessToken,
                    clientID: clientID,
                    revocationEndpoint: revocationEndpoint,
                    account: try account.authorized(for: metadata.dropScope),
                    dropScope: metadata.dropScope
                )
            } catch {
                _ = await self.revoke(
                    revocationEndpoint: revocationEndpoint,
                    token: tokenResponse.accessToken,
                    baseURL: baseURL,
                    clientID: clientID
                )
                throw error
            }
        }

        return try await withTaskCancellationHandler {
            try await exchangeTask.value
        } onCancel: {
            parentCancelled.set()
        }
    }

    public func fetchAccount(meEndpoint: String, token: String, baseURL: URL) async throws -> OSAccountSnapshot {
        guard let url = Self.validateSameOriginEndpoint(meEndpoint, baseURL: baseURL) else {
            throw OAuthClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, http) = try await load(req, failure: OAuthClientError.accountFetchFailed)
        if http.statusCode == 401 {
            throw OAuthClientError.unauthorized
        }
        if http.statusCode == 403 {
            throw OAuthClientError.missingProfilePermission
        }
        guard (200...299).contains(http.statusCode) else {
            throw OAuthClientError.accountFetchFailed("HTTP \(http.statusCode)")
        }

        return try Self.decodeAccount(data, baseURL: baseURL)
    }

    /// Runs best-effort revocation in an isolated uncancelled task so a cancelled
    /// sign-in task cannot abort its own cleanup HTTP request.
    @discardableResult
    public func revokeDetached(revocationEndpoint: String, token: String, baseURL: URL?, clientID: String? = nil) async -> Bool {
        await Task.detached(priority: .utility) { [self] in
            await self.revoke(
                revocationEndpoint: revocationEndpoint,
                token: token,
                baseURL: baseURL,
                clientID: clientID
            )
        }.value
    }

    /// Best-effort RFC 7009 remote token revocation (form-encoded body, no Authorization header).
    /// Requires a valid same-origin revocation endpoint; returns false if unconfirmed.
    @discardableResult
    public func revoke(revocationEndpoint: String, token: String, baseURL: URL?, clientID: String? = nil) async -> Bool {
        guard !token.isEmpty else {
            return true
        }
        guard let baseURL,
              let url = Self.validateSameOriginEndpoint(revocationEndpoint, baseURL: baseURL) else {
            return false
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var pairs = [("token", token)]
        if let clientID, !clientID.isEmpty {
            pairs.append(("client_id", clientID))
        }
        req.httpBody = Self.formEncodedBody(pairs)
        // Only the status matters, so don't read the body.
        guard let (bytes, response) = try? await session.bytes(for: req) else { return false }
        bytes.task.cancel()
        guard let http = response as? HTTPURLResponse else { return false }
        return (200...299).contains(http.statusCode)
    }

    // MARK: - Private OAuth Steps

    private func registerClient(endpoint: String, baseURL: URL, clientName: String, redirectURI: String) async throws -> String {
        guard let url = Self.validateSameOriginEndpoint(endpoint, baseURL: baseURL) else {
            throw OAuthClientError.registrationFailed("Invalid registration endpoint")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "client_name": clientName,
            "redirect_uris": [redirectURI],
            // Servers can show this beside the connection.
            "logo_uri": "https://raw.githubusercontent.com/aarondfrancis/dropmunk/main/assets/icon.png"
        ])

        let (data, http) = try await load(req, failure: OAuthClientError.registrationFailed)
        guard (200...299).contains(http.statusCode) else {
            throw OAuthClientError.registrationFailed("HTTP \(http.statusCode)")
        }
        struct RegResp: Decodable { let client_id: String }
        guard let decoded = try? JSONDecoder().decode(RegResp.self, from: data) else {
            throw OAuthClientError.registrationFailed("Unexpected response format")
        }
        return decoded.client_id
    }

    private struct TokenExchangeResp: Decodable {
        let accessToken: String
        let tokenType: String?
        let scope: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case tokenType = "token_type"
            case scope
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            accessToken = try fields.decode(String.self, forKey: .accessToken)
            // Keep the token when these are malformed so sign-in can revoke it before failing.
            tokenType = try? fields.decode(String.self, forKey: .tokenType)
            scope = try? fields.decode(String.self, forKey: .scope)
        }
    }

    private func exchangeToken(
        endpoint: String,
        baseURL: URL,
        code: String,
        clientID: String,
        redirectURI: String,
        verifier: String
    ) async throws -> TokenExchangeResp {
        guard let url = Self.validateSameOriginEndpoint(endpoint, baseURL: baseURL) else {
            throw OAuthClientError.tokenExchangeFailed("Invalid token endpoint")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Self.formEncodedBody([
            ("grant_type", "authorization_code"),
            ("code", code),
            ("client_id", clientID),
            ("redirect_uri", redirectURI),
            ("code_verifier", verifier),
        ])

        let (data, http) = try await load(req, failure: OAuthClientError.tokenExchangeFailed)
        guard (200...299).contains(http.statusCode) else {
            struct Failure: Decodable { let error: String }
            let code = Self.recognizedErrorCode((try? JSONDecoder().decode(Failure.self, from: data))?.error)
            throw OAuthClientError.tokenExchangeFailed("HTTP \(http.statusCode)" + (code.map { " (\($0))" } ?? ""))
        }
        guard let decoded = try? JSONDecoder().decode(TokenExchangeResp.self, from: data) else {
            throw OAuthClientError.tokenExchangeFailed("Unexpected response format")
        }
        return decoded
    }
}

// MARK: - Ephemeral 127.0.0.1 Loopback Callback Server (RFC 8252)

public struct LoopbackCallback: Equatable, Sendable {
    public let code: String?
    public let state: String?
    public let error: String?
    public let issuer: String?

    public init(code: String?, state: String?, error: String?, issuer: String? = nil) {
        self.code = code
        self.state = state
        self.error = error
        self.issuer = issuer
    }
}

public final class LoopbackCallbackServer: @unchecked Sendable {
    private static let maxRequestBytes = 8192
    private let queue = DispatchQueue(label: "com.aarondfrancis.osdrop.oauth-loopback")
    private let expectedState: String?

    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var connectionDeadlines: [ObjectIdentifier: DispatchWorkItem] = [:]

    private var startContinuation: CheckedContinuation<UInt16, Error>?
    private var startResult: Result<UInt16, Error>?
    private var startTimeoutWork: DispatchWorkItem?

    private var callbackContinuation: CheckedContinuation<LoopbackCallback, Error>?
    private var callbackResult: Result<LoopbackCallback, Error>?
    private var callbackTimeoutWork: DispatchWorkItem?

    public init(expectedState: String? = nil) {
        self.expectedState = expectedState
    }

    public func start(timeoutSeconds: UInt64 = 10) async throws -> UInt16 {
        try Task.checkCancellation()
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

        let listener = try NWListener(using: params)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                queue.async {
                    guard self.startContinuation == nil, self.startResult == nil else {
                        cont.resume(throwing: OAuthClientError.loopbackFailed("This callback server has already started"))
                        return
                    }
                    self.listener = listener
                    self.startContinuation = cont

                    let timeout = DispatchWorkItem { [weak self] in
                        self?.resolveStartLocked(with: .failure(OAuthClientError.loopbackFailed("Timed out starting local callback server")))
                        self?.stopLocked()
                    }
                    self.startTimeoutWork = timeout
                    self.queue.asyncAfter(deadline: .now() + .seconds(Int(timeoutSeconds)), execute: timeout)

                    listener.stateUpdateHandler = { [weak self, weak listener] state in
                        guard let self, let listener, self.listener === listener else { return }
                        switch state {
                        case .ready:
                            if let port = listener.port?.rawValue, port > 0 {
                                self.resolveStartLocked(with: .success(port))
                            } else {
                                self.resolveStartLocked(with: .failure(OAuthClientError.loopbackFailed("No ephemeral port assigned")))
                                self.stopLocked()
                            }
                        case .failed(let err):
                            self.resolveStartLocked(with: .failure(OAuthClientError.loopbackFailed(err.localizedDescription)))
                            self.resolveCallbackLocked(with: .failure(OAuthClientError.loopbackFailed(err.localizedDescription)))
                            self.stopLocked()
                        case .cancelled:
                            self.stopLocked()
                        default:
                            break
                        }
                    }

                    listener.newConnectionHandler = { [weak self] conn in
                        self?.handleConnectionLocked(conn)
                    }
                    listener.start(queue: self.queue)
                }
            }
        } onCancel: {
            self.stop()
        }
    }

    public func waitForCallback(timeoutSeconds: UInt64) async throws -> LoopbackCallback {
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                queue.async {
                    // If the callback or cancellation already completed before registration, deliver immediately.
                    if let existing = self.callbackResult {
                        cont.resume(with: existing)
                        return
                    }
                    guard self.callbackContinuation == nil else {
                        cont.resume(throwing: OAuthClientError.loopbackFailed("Already waiting for a callback"))
                        return
                    }
                    self.callbackContinuation = cont

                    let timeout = DispatchWorkItem { [weak self] in
                        self?.resolveCallbackLocked(with: .failure(OAuthClientError.loopbackFailed("Timed out waiting for browser approval")))
                        self?.stopLocked()
                    }
                    self.callbackTimeoutWork = timeout
                    self.queue.asyncAfter(deadline: .now() + .seconds(Int(timeoutSeconds)), execute: timeout)
                }
            }
        } onCancel: {
            self.stop()
        }
    }

    public func stop() {
        queue.async {
            self.stopLocked()
        }
    }

    private func stopLocked() {
        startTimeoutWork?.cancel()
        startTimeoutWork = nil
        callbackTimeoutWork?.cancel()
        callbackTimeoutWork = nil

        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil

        for deadline in connectionDeadlines.values {
            deadline.cancel()
        }
        connectionDeadlines.removeAll()
        for conn in activeConnections.values {
            conn.cancel()
        }
        activeConnections.removeAll()

        resolveStartLocked(with: .failure(OAuthClientError.cancelled))
        resolveCallbackLocked(with: .failure(OAuthClientError.cancelled))
    }

    private func resolveStartLocked(with result: Result<UInt16, Error>) {
        guard startResult == nil else { return }
        startResult = result
        startTimeoutWork?.cancel()
        startTimeoutWork = nil
        if let cont = startContinuation {
            startContinuation = nil
            cont.resume(with: result)
        }
    }

    private func resolveCallbackLocked(with result: Result<LoopbackCallback, Error>) {
        guard callbackResult == nil else { return }
        callbackResult = result
        callbackTimeoutWork?.cancel()
        callbackTimeoutWork = nil
        if let cont = callbackContinuation {
            callbackContinuation = nil
            cont.resume(with: result)
        }
    }

    private func handleConnectionLocked(_ conn: NWConnection) {
        let key = ObjectIdentifier(conn)
        guard listener != nil, callbackResult == nil else { conn.cancel(); return }
        activeConnections[key] = conn

        let readDeadline = DispatchWorkItem { [weak self, weak conn] in
            guard let self, let conn else { return }
            self.closeConnectionLocked(conn)
        }
        connectionDeadlines[key] = readDeadline
        queue.asyncAfter(deadline: .now() + .seconds(5), execute: readDeadline)

        conn.start(queue: queue)
        accumulateRequestLineLocked(conn: conn, buffer: Data())
    }

    private func accumulateRequestLineLocked(conn: NWConnection, buffer: Data) {
        let remaining = Self.maxRequestBytes - buffer.count
        guard remaining > 0 else {
            sendResponseLocked(conn, status: "414 URI Too Long", title: "Request Too Large", body: "OAuth callback request exceeded size limit.")
            return
        }

        conn.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self] data, _, isComplete, error in
            guard let self, self.activeConnections[ObjectIdentifier(conn)] != nil else {
                conn.cancel()
                return
            }

            var accumulated = buffer
            if let data, !data.isEmpty {
                accumulated.append(data)
            }

            if let crlfRange = accumulated.range(of: Data("\r\n".utf8)) {
                let lineData = accumulated[..<crlfRange.lowerBound]
                self.processRequestLineLocked(lineData, on: conn)
                return
            }

            if isComplete || error != nil {
                // EOF without a request-line terminator is an incomplete request.
                self.closeConnectionLocked(conn)
                return
            }

            self.accumulateRequestLineLocked(conn: conn, buffer: accumulated)
        }
    }

    private func processRequestLineLocked(_ lineData: Data, on conn: NWConnection) {
        guard let firstLine = String(data: lineData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !firstLine.isEmpty else {
            sendResponseLocked(conn, status: "400 Bad Request", title: "Invalid Request", body: "Could not read OAuth callback.")
            return
        }

        let parts = firstLine.split(separator: " ")
        guard parts.count == 3, parts[0] == "GET", parts[2].hasPrefix("HTTP/") else {
            sendResponseLocked(conn, status: "405 Method Not Allowed", title: "Unsupported Method", body: "Expected GET callback.")
            return
        }

        let target = String(parts[1])
        let comps = URLComponents(string: "http://127.0.0.1" + target)
        guard target.hasPrefix("/"), comps?.path == "/callback" else {
            sendResponseLocked(conn, status: "404 Not Found", title: "Not Found", body: "Waiting for OAuth callback.")
            return
        }

        let items = comps?.queryItems ?? []
        let code = items.first(where: { $0.name == "code" })?.value
        let state = items.first(where: { $0.name == "state" })?.value
        let err = items.first(where: { $0.name == "error" })?.value
        let iss = items.first(where: { $0.name == "iss" })?.value

        // Ignore forged or stray local requests whose state does not match; keep listening.
        if let expectedState, state != expectedState {
            sendResponseLocked(
                conn,
                status: "400 Bad Request",
                title: "Invalid OAuth state",
                body: "This callback did not match an active sign-in request."
            )
            return
        }

        guard (err?.isEmpty == false) != (code?.isEmpty == false) else {
            sendResponseLocked(conn, status: "400 Bad Request", title: "Invalid Request", body: "Expected an authorization result.")
            return
        }

        if let err, !err.isEmpty {
            sendResponseLocked(
                conn,
                status: "200 OK",
                title: "Sign-in cancelled",
                body: "You can close this tab and return to Dropmunk.",
                callback: LoopbackCallback(code: nil, state: state, error: err, issuer: iss)
            )
        } else {
            sendResponseLocked(
                conn,
                status: "200 OK",
                title: "Authorization received",
                body: "Return to Dropmunk to finish connecting your Mac. You can close this tab.",
                callback: LoopbackCallback(code: code, state: state, error: nil, issuer: iss)
            )
        }
    }

    private func sendResponseLocked(_ conn: NWConnection, status: String, title: String, body: String, callback: LoopbackCallback? = nil) {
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
        conn.send(content: Data(payload.utf8), completion: .contentProcessed { [weak self, weak conn] _ in
            guard let self, let conn else { return }
            self.closeConnectionLocked(conn)
            // Give the browser its response before the sign-in task can stop the listener.
            if let callback { self.resolveCallbackLocked(with: .success(callback)) }
        })
    }

    private func closeConnectionLocked(_ conn: NWConnection) {
        let key = ObjectIdentifier(conn)
        connectionDeadlines.removeValue(forKey: key)?.cancel()
        activeConnections.removeValue(forKey: key)
        conn.cancel()
    }
}
