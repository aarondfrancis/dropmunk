import Foundation
import XCTest
@testable import OSDropCore

/// Serves one fake server per unique host, so tests can't see each other's responses.
private final class OAuthServerProtocol: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        var status = 200
        var body = Data()
        /// Leave the response open, as a server that never stops sending would.
        var stalls = false

        static func json(_ text: String, status: Int = 200) -> Reply { Reply(status: status, body: Data(text.utf8)) }
        static let endless = Reply(body: Data(repeating: 0x20, count: OAuthClient.maxResponseBytes + 1), stalls: true)
    }

    final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [String: Reply]
        private var received: [(path: String, body: String)] = []
        private var stopped: [String] = []

        init(_ replies: [String: Reply]) { self.replies = replies }
        func reply(to path: String, body: String) -> Reply {
            lock.withLock {
                received.append((path, body))
                return replies[path] ?? Reply(status: 404)
            }
        }
        func stop(_ path: String) { lock.withLock { stopped.append(path) } }
        func bodies(_ path: String) -> [String] { lock.withLock { received.filter { $0.path == path }.map(\.body) } }
        func wasStopped(_ path: String) -> Bool { lock.withLock { stopped.contains(path) } }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: Server] = [:]
    static func register(_ server: Server?, host: String) { lock.withLock { servers[host] = server } }
    private var server: Server? { Self.lock.withLock { Self.servers[request.url?.host ?? ""] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let server, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        let reply = server.reply(to: url.path, body: String(decoding: body, as: UTF8.self))
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        if !reply.stalls { client?.urlProtocolDidFinishLoading(self) }
    }
    override func stopLoading() { server?.stop(request.url?.path ?? "") }
}

final class OAuthResponseTests: XCTestCase {
    private typealias Reply = OAuthServerProtocol.Reply
    private typealias Server = OAuthServerProtocol.Server

    private let discovery = "/.well-known/oauth-authorization-server"
    private let fullToken = #"{"access_token":"minted","token_type":"Bearer","scope":"profile:read drops:write"}"#

    private func serve(_ overrides: [String: Reply] = [:]) -> (Server, OAuthClient, URL) {
        let host = "\(UUID().uuidString.lowercased()).example.com"
        let base = "https://\(host)"
        var replies: [String: Reply] = [
            discovery: .json("""
            {"issuer":"\(base)","authorization_endpoint":"\(base)/oauth/authorize","token_endpoint":"\(base)/oauth/token",
             "registration_endpoint":"\(base)/oauth/register","revocation_endpoint":"\(base)/oauth/revoke",
             "scopes_supported":["drops:write","profile:read"]}
            """),
            "/oauth/register": .json(#"{"client_id":"fixture"}"#),
            "/oauth/token": .json(fullToken),
            "/oauth/revoke": .json("{}"),
            "/api/me": .json("""
            {"user":{"email":"alex@example.com"},"workspace":{"name":"Home"},"drops":{"endpoint":"\(base)/api/drops"}}
            """)
        ]
        replies.merge(overrides) { $1 }
        let server = Server(replies)
        OAuthServerProtocol.register(server, host: host)
        addTeardownBlock { OAuthServerProtocol.register(nil, host: host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OAuthServerProtocol.self]
        return (server, OAuthClient(configuration: config), URL(string: base)!)
    }

    private func signIn(
        _ client: OAuthClient, _ base: URL, callback: [URLQueryItem] = [URLQueryItem(name: "code", value: "example")]
    ) async throws -> OAuthSignInResult {
        try await client.signIn(rawBaseURL: base.absoluteString, clientName: "Test") { url in
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            guard let state = items?.first(where: { $0.name == "state" }),
                  let redirect = items?.first(where: { $0.name == "redirect_uri" })?.value,
                  var target = URLComponents(string: redirect) else { return false }
            target.queryItems = callback + [state]
            guard let target = target.url else { return false }
            return (try? await loadLoopbackCallback(target)) != nil
        }
    }

    private func signInError(
        _ client: OAuthClient, _ base: URL, callback: [URLQueryItem] = [URLQueryItem(name: "code", value: "example")]
    ) async -> OAuthClientError? {
        do {
            _ = try await signIn(client, base, callback: callback)
            XCTFail("Sign-in should fail")
        } catch let error as OAuthClientError {
            return error
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        return nil
    }

    private func waitUntilStopped(_ path: String, on server: Server) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !server.wasStopped(path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(server.wasStopped(path), "The connection should be closed")
    }

    func testCompleteScopeSignsInWithoutRevoking() async throws {
        let (server, client, base) = serve()
        let result = try await signIn(client, base)
        XCTAssertEqual(result.accessToken, "minted")
        XCTAssertEqual(result.dropScope, .destinations)
        XCTAssertEqual(server.bodies("/oauth/revoke"), [])
    }

    func testIncompleteTokenResponsesFailAndRevokeExactlyOnce() async throws {
        let undeclared = "Token exchange failed: The server didn’t report which permissions it granted."
        let badType = "Token exchange failed: Unsupported token_type"
        let noProfile = "The server didn’t grant permission to read your profile."
        let noDrops = "This account hasn’t granted access to any drop destinations."
        let cases: [(fields: String, message: String)] = [
            (#""token_type":"Bearer""#, undeclared),
            (#""token_type":"Bearer","scope":null"#, undeclared),
            (#""token_type":"Bearer","scope":["profile:read","drops:write"]"#, undeclared),
            (#""token_type":"Bearer","scope":"""#, noProfile),
            (#""token_type":"Bearer","scope":"drops:write""#, noProfile),
            (#""token_type":"Bearer","scope":"profile:read""#, noDrops),
            // The older, narrower grant can't stand in for the one requested.
            (#""token_type":"Bearer","scope":"profile:read inbox:drop""#, noDrops),
            (#""scope":"profile:read drops:write""#, badType),
            (#""token_type":"mac","scope":"profile:read drops:write""#, badType),
            (#""token_type":7,"scope":"profile:read drops:write""#, badType)
        ]
        for (fields, message) in cases {
            let (server, client, base) = serve(["/oauth/token": .json(#"{"access_token":"minted",\#(fields)}"#)])
            let error = await signInError(client, base)
            XCTAssertEqual(error?.errorDescription, message, fields)
            XCTAssertEqual(server.bodies("/oauth/revoke"), ["token=minted&client_id=fixture"], fields)
            XCTAssertEqual(server.bodies("/api/me"), [], "An unusable token must not be sent: \(fields)")
        }
    }

    func testTokenErrorsShowOnlyRecognizedCodes() async throws {
        let cases: [(Reply, String)] = [
            (.json("<html>private-marker</html>", status: 502), "Token exchange failed: HTTP 502"),
            (.json(#"{"error":"private-marker"}"#, status: 400), "Token exchange failed: HTTP 400"),
            (.json(#"{"error":"invalid_grant","error_description":"private-marker"}"#, status: 400),
             "Token exchange failed: HTTP 400 (invalid_grant)"),
            (.json("<html>private-marker</html>"), "Token exchange failed: Unexpected response format")
        ]
        for (reply, message) in cases {
            let (server, client, base) = serve(["/oauth/token": reply])
            let error = await signInError(client, base)
            XCTAssertEqual(error?.errorDescription, message)
            XCTAssertEqual(server.bodies("/oauth/revoke"), [], "No token was issued")
        }
    }

    func testCallbackErrorsShowOnlyRecognizedCodes() async throws {
        for (code, message) in [
            ("access_denied", "Sign-in was cancelled in the browser."),
            ("server_error", "Authorization failed: server_error"),
            ("private-marker", "Authorization failed: The server returned an unrecognized error.")
        ] {
            let (server, client, base) = serve()
            let error = await signInError(client, base, callback: [URLQueryItem(name: "error", value: code)])
            XCTAssertEqual(error?.errorDescription, message)
            XCTAssertEqual(server.bodies("/oauth/token"), [])
        }
    }

    func testIssuerMismatchDoesNotRepeatServerText() async throws {
        let (_, client, base) = serve([discovery: .json("""
        {"issuer":"https://private-marker.example.com","authorization_endpoint":"","token_endpoint":"","registration_endpoint":""}
        """)])
        let error = await signInError(client, base)
        XCTAssertEqual(error?.errorDescription, "Could not discover the OAuth server: Issuer mismatch")
    }

    func testOversizedResponsesStopEachStep() async throws {
        for (path, prefix) in [
            (discovery, "Could not discover the OAuth server: "),
            ("/oauth/register", "Client registration failed: "),
            ("/oauth/token", "Token exchange failed: "),
            ("/api/me", "Could not load your account: ")
        ] {
            let (server, client, base) = serve([path: .endless])
            let error = await signInError(client, base)
            XCTAssertEqual(error?.errorDescription, prefix + "The server’s response was too large.", path)
            try await waitUntilStopped(path, on: server)
            // Only the profile step has a readable token to revoke.
            XCTAssertEqual(server.bodies("/oauth/revoke").count, path == "/api/me" ? 1 : 0, path)
        }
    }

    func testOversizedFailureKeepsItsStatus() async throws {
        var reply = Reply.endless
        reply.status = 401
        let (server, client, base) = serve(["/api/me": reply])
        do {
            _ = try await client.fetchAccount(meEndpoint: base.absoluteString + "/api/me", token: "old", baseURL: base)
            XCTFail("An expired session should fail")
        } catch OAuthClientError.unauthorized {}
        try await waitUntilStopped("/api/me", on: server)
    }

    func testRevocationNeedsOnlyTheStatus() async throws {
        for (status, confirmed) in [(200, true), (503, false)] {
            var reply = Reply.endless
            reply.status = status
            let (server, client, base) = serve(["/oauth/revoke": reply])
            let revoked = await client.revoke(
                revocationEndpoint: base.absoluteString + "/oauth/revoke", token: "old", baseURL: base
            )
            XCTAssertEqual(revoked, confirmed)
            try await waitUntilStopped("/oauth/revoke", on: server)
        }
    }

    func testProfileAtTheLimitLoadsAndOneMoreByteFails() async throws {
        for extra in [0, 1] {
            let (server, client, base) = serve()
            var body = server.reply(to: "/api/me", body: "").body
            body.append(Data(repeating: 0x20, count: OAuthClient.maxResponseBytes - body.count + extra))
            let host = try XCTUnwrap(base.host)
            OAuthServerProtocol.register(Server(["/api/me": Reply(body: body)]), host: host)
            do {
                let account = try await client.fetchAccount(
                    meEndpoint: base.absoluteString + "/api/me", token: "minted", baseURL: base
                )
                XCTAssertEqual(extra, 0)
                XCTAssertEqual(account.userEmail, "alex@example.com")
            } catch OAuthClientError.accountFetchFailed(let message) {
                XCTAssertEqual(extra, 1, message)
            }
        }
    }

    func testLoopbackTimeoutEndsThatServerWithoutBlockingTheNext() async throws {
        let expired = LoopbackCallbackServer(expectedState: "first")
        _ = try await expired.start()
        do {
            _ = try await expired.waitForCallback(timeoutSeconds: 0)
            XCTFail("Returned a callback without a request")
        } catch OAuthClientError.loopbackFailed(let message) {
            XCTAssertEqual(message, "Timed out waiting for browser approval")
        }
        do {
            _ = try await expired.start()
            XCTFail("A finished server must not listen again")
        } catch OAuthClientError.loopbackFailed {}

        let next = LoopbackCallbackServer(expectedState: "second")
        defer { next.stop() }
        let port = try await next.start()
        let base = "http://127.0.0.1:\(port)/callback?code=example&state="
        // A late callback for the expired sign-in can reach a reused port.
        let (_, stale) = try await loadLoopbackCallback(XCTUnwrap(URL(string: base + "first")))
        XCTAssertEqual((stale as? HTTPURLResponse)?.statusCode, 400)
        _ = try await loadLoopbackCallback(XCTUnwrap(URL(string: base + "second")))
        let result = try await next.waitForCallback(timeoutSeconds: 2)
        XCTAssertEqual(result.state, "second")
    }
}
