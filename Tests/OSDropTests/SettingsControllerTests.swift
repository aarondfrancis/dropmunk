import Foundation
import OSDropCore
import SwiftUI
import XCTest
@testable import OSDrop

private final class SettingsFixtureProtocol: URLProtocol, @unchecked Sendable {
    private static let counter = Counter()
    private static let replacedTokenRevocations = Counter()
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }
    static var checks: Int { counter.value }
    static var revocations: Int { replacedTokenRevocations.value }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let body: Data
        var status = 200
        var headers: [String: String] = [:]
        let auth = request.value(forHTTPHeaderField: "Authorization")
        switch url.path {
        case "/latest.json":
            Self.counter.increment()
            let manifest = UpdateManifest(
                version: "1.2.0", url: "https://example.com/OSDrop.app.tar.gz", sha256: String(repeating: "a", count: 64)
            )
            body = try! JSONEncoder().encode(manifest)
        case "/.well-known/oauth-authorization-server" where url.host == "home.example.com":
            body = Data(#"""
            {
                "issuer": "https://home.example.com",
                "authorization_endpoint": "https://home.example.com/oauth/authorize",
                "token_endpoint": "https://home.example.com/oauth/token",
                "registration_endpoint": "https://home.example.com/oauth/register",
                "scopes_supported": ["drops:write", "profile:read", "inbox:drop"]
            }
            """#.utf8)
        case "/.well-known/oauth-authorization-server":
            body = Data(#"""
            {
                "issuer": "https://example.com",
                "authorization_endpoint": "https://example.com/oauth/authorize",
                "token_endpoint": "https://example.com/oauth/token",
                "registration_endpoint": "https://example.com/oauth/register"
            }
            """#.utf8)
        case "/oauth/register":
            body = Data(#"{"client_id":"fixture"}"#.utf8)
        case "/oauth/token" where url.host == "home.example.com":
            body = Data(#"{"access_token":"multi","token_type":"Bearer","scope":"drops:write profile:read"}"#.utf8)
        case "/oauth/token":
            body = Data(#"{"access_token":"fresh","token_type":"Bearer","scope":"inbox:drop profile:read"}"#.utf8)
        case "/revoke-after-upload":
            Self.replacedTokenRevocations.increment()
            body = Data()
        case "/api/me" where auth == "Bearer empty":
            body = Data(#"{"drops":{"destinations":[]}}"#.utf8)
        case "/api/me" where auth == "Bearer invalid":
            body = Data(#"{"drops":{"endpoint":"https://example.com/drops","destinations":null}}"#.utf8)
        case "/api/me" where auth == "Bearer html":
            body = Data("<html>Temporarily unavailable</html>".utf8)
        case "/api/me" where auth == "Bearer truncated":
            body = Data(#"{"drops":{"destinations":["#.utf8)
        case "/api/me" where auth == "Bearer multi" && url.host == "home.example.com":
            body = Data(#"""
            {
                "user": {"id": 42, "email": "alex@example.com"}, "workspace": {"name": "HomeOS"},
                "drops": {
                    "default_destination_id": "inbox",
                    "destinations": [
                        {"id":"receipts","name":"Receipts","endpoint":"https://home.example.com/api/drops/receipts"},
                        {"id":"inbox","name":"Inbox","endpoint":"https://home.example.com/api/drops"}
                    ]
                }
            }
            """#.utf8)
        case "/api/drops/receipts":
            if auth != "Bearer multi" || request.value(forHTTPHeaderField: "X-Drop-Ping") != "1" ||
                request.value(forHTTPHeaderField: "X-Drop-Route") != nil { status = 400 }
            body = Data("{}".utf8)
        case "/api/me":
            if auth == "Bearer profile-denied" { status = 403 }
            if auth == "Bearer profile-expired" { status = 401 }
            body = Data(#"{"user":{"email":"me@example.com"},"workspace":{"name":"Home"},"drops":{"endpoint":"https://example.com/drops"}}"#.utf8)
        case "/drops" where auth == "Bearer policy":
            status = 403
            body = Data(#"{"error":"policy_denied","message":"Workspace policy doesn't allow direct drops to this destination.","destination":"finance.receipts"}"#.utf8)
        case "/drops" where auth == "Bearer missing-scope":
            status = 403
            body = Data(#"{"error":"insufficient_scope"}"#.utf8)
        case "/drops":
            switch auth {
            case "Bearer expired", nil: status = 401
            case "Bearer inbox-denied":
                status = 403
                headers["WWW-Authenticate"] = #"Bearer error="insufficient_scope""#
            case "Bearer unavailable": status = 503
            default: break
            }
            body = Data((status == 200 ? "{}" : #"{"error":"unauthorized"}"#).utf8)
        default:
            body = Data("{}".utf8)
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class SettingsControllerTests: XCTestCase {
    @MainActor
    func testDropDetailsFollowTheSelectedRecordThroughRetryAndDelivery() throws {
        let controller = try fixture()
        let prefs = controller.preferences
        controller.selectedTab = .recent
        var record = DropRecord(filename: "Report.pdf", byteSize: -1, fileExtension: "pdf",
                                routeLabel: "Archive", status: .failed, statusDetail: "Offline",
                                sourcePath: "/tmp/Report.pdf", authMode: .customWebhook)
        prefs.addOrUpdateDrop(record)
        controller.selectedDropID = record.id
        XCTAssertEqual(controller.selectedDrop?.statusDetail, "Offline")

        var retried: UUID?
        controller.onRetryDrop = { item, _ in retried = item.id }
        controller.requestRetry(record)
        XCTAssertEqual(retried, record.id)
        record.status = .uploading
        record.statusDetail = nil
        prefs.addOrUpdateDrop(record)
        prefs.notePreparedPayload(id: record.id, filename: record.filename, byteCount: 1024)
        XCTAssertEqual(controller.selectedDrop?.status, .uploading)
        XCTAssertEqual(controller.selectedDrop?.byteSize, 1024)

        record.status = .delivered
        record.byteSize = 1024
        prefs.addOrUpdateDrop(record)
        let newer = DropRecord(filename: "New.png", byteSize: 8, fileExtension: "png",
                               routeLabel: "Inbox", status: .delivered, authMode: .laravelOS)
        prefs.addOrUpdateDrop(newer)
        XCTAssertEqual(controller.selectedDrop, record)
        controller.selectedDropID = newer.id
        XCTAssertEqual(controller.selectedDrop, newer)
        controller.selectedTab = .destination
        XCTAssertNil(controller.selectedDropID)
        controller.selectedTab = .recent
        controller.selectedDropID = record.id
        prefs.clearHistory()
        XCTAssertNil(controller.selectedDrop)
    }

    @MainActor
    func testUpdateBarFillsImmediatelyWhenDownloadJumpsToCompletion() throws {
        let model = UpdateProgressModel()
        XCTAssertNil(model.displayPercent)
        model.value = UpdateDownloadProgress(downloaded: 256, total: nil, percent: 0)
        XCTAssertNil(model.displayPercent)

        for (width, scale) in [(200, 1), (300, 2)] {
            let view = UpdateProgressView(model: model, version: "1.2.0")
                .frame(width: CGFloat(width))
                .background(Color.black)
            for percent in [0, 30, 100] {
                model.value = UpdateDownloadProgress(
                    downloaded: Int64(percent * 32_768), total: 3_276_800, percent: Double(percent)
                )
                XCTAssertEqual(model.displayPercent, percent)
                // Sample the actual fill on the first render, without waiting for animation.
                let renderer = ImageRenderer(content: view)
                renderer.scale = CGFloat(scale)
                let image = try XCTUnwrap(renderer.cgImage)
                let bitmap = NSBitmapImageRep(cgImage: image)
                let centerY = image.height - 2 * scale
                let filled = try (0..<image.width).filter { x in
                    let color = try XCTUnwrap(bitmap.colorAt(x: x, y: centerY)?.usingColorSpace(.sRGB))
                    return color.redComponent - color.blueComponent > 0.5
                }
                XCTAssertEqual(filled.count, width * scale * percent / 100, accuracy: 1)
            }
        }
        model.value = UpdateDownloadProgress(downloaded: 999, total: 1000, percent: 99.9)
        XCTAssertEqual(model.displayPercent, 99)
    }

    @MainActor
    private func fixture() throws -> SettingsController {
        let suite = "OSDrop.settings.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let prefs = DropPreferences(defaults: defaults, keychain: InMemorySecretStore())
        prefs.osBaseURL = "https://example.com"
        prefs.endpointURL = "https://example.com/drops"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SettingsFixtureProtocol.self]
        let updater = AppUpdater(
            currentVersionProvider: { "1.1.0" },
            manifestURLProvider: { ("https://example.com/latest.json", false) },
            configuration: config
        )
        return SettingsController(
            preferences: prefs,
            uploader: DropUploader(configuration: config), oauthClient: OAuthClient(configuration: config), updater: updater
        )
    }

    @MainActor
    private func connectedFixture(token: String) throws -> SettingsController {
        let controller = try fixture()
        let prefs = controller.preferences
        XCTAssertTrue(prefs.applyOAuthSignIn(OAuthSignInResult(
            baseURL: prefs.osBaseURL, accessToken: token, clientID: "prior",
            revocationEndpoint: "https://example.com/oauth/revoke",
            account: OSAccountSnapshot(
                userName: "Test", userEmail: "me@example.com", workspaceName: "Home",
                dropsEndpoint: "https://example.com/drops"
            )
        )))
        return controller
    }

    private static func openCallback(_ url: URL) async -> Bool {
        guard url.host == "127.0.0.1", url.path == "/callback" else { return false }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        let browser = URLSession(configuration: config)
        defer { browser.invalidateAndCancel() }
        let response = try? await browser.data(from: url).1
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    @MainActor
    private func waitForAccountOperation(_ controller: SettingsController) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while (controller.testingHandshake || controller.signingIn), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(controller.testingHandshake || controller.signingIn)
    }

    @MainActor
    func testPickerDistinguishesWebhookAndAccountWithTheSameNameAndHost() throws {
        let controller = try fixture()
        defer { controller.stopBackgroundTasks() }
        let prefs = controller.preferences
        let base = "https://files.example.com"
        let account = try prefs.saveOAuthConnection(OAuthSignInResult(
            baseURL: base, accessToken: "secret-token", revocationEndpoint: "",
            account: OSAccountSnapshot(
                userName: "Alex", userEmail: "alex@example.com", workspaceName: "files.example.com",
                dropsEndpoint: base + "/inbox"
            )
        ))
        let hook = try prefs.saveWebhook(name: "Inbox", endpoint: base + "/secret-path", signingKey: "secret-key")
        let items = controller.destinationChoices
        XCTAssertEqual(items.first { $0.id.connectionID == account }?.title, "Inbox · files.example.com · Server")
        XCTAssertEqual(items.first { $0.id.connectionID == hook }?.title, "Inbox · files.example.com · Webhook")
        XCTAssertFalse(items.contains { $0.title.contains("secret") })
    }

    @MainActor
    func testNewScopeThroughBrowserCallbackAndIsolatedDestinationRecovery() async throws {
        let controller = try connectedFixture(token: "prior")
        defer { controller.stopBackgroundTasks() }
        let prefs = controller.preferences
        let previous = try XCTUnwrap(prefs.defaultDestinationID)
        controller.startOAuthSignIn(server: "https://home.example.com") { url in
            guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  items.first(where: { $0.name == "scope" })?.value == "drops:write profile:read",
                  items.first(where: { $0.name == "code_challenge_method" })?.value == "S256",
                  let state = items.first(where: { $0.name == "state" })?.value,
                  let redirect = items.first(where: { $0.name == "redirect_uri" })?.value,
                  var callback = URLComponents(string: redirect), callback.host == "127.0.0.1" else { return false }
            callback.queryItems = [URLQueryItem(name: "state", value: state), URLQueryItem(name: "code", value: "test")]
            guard let url = callback.url else { return false }
            return await SettingsControllerTests.openCallback(url)
        }
        try await waitForAccountOperation(controller)
        XCTAssertNil(controller.signInError)
        XCTAssertEqual(prefs.defaultDestinationID, previous)
        let home = try XCTUnwrap(prefs.oauthConnections.first { $0.name == "HomeOS" })
        XCTAssertEqual(home.dropScope, .destinations)
        let receipts = DropDestinationID(connectionID: home.id, destinationID: "receipts")
        let inbox = DropDestinationID(connectionID: home.id, destinationID: "inbox")
        let job = try XCTUnwrap(prefs.makeQueuedDropJob(for: URL(fileURLWithPath: "/fixture"), to: receipts))
        XCTAssertEqual(job.auth, .bearer("multi"))
        controller.reportRejectedUpload(.insufficientScope, job: job)
        XCTAssertEqual(controller.issue(for: receipts), .denied)
        XCTAssertNil(controller.issue(for: inbox))
        XCTAssertNil(controller.sessionIssue)
        XCTAssertFalse(controller.destinationChoices.contains { $0.id == receipts })
        controller.runHandshake(for: receipts)
        try await waitForAccountOperation(controller)
        XCTAssertEqual(controller.handshakeStatus?.ok, true)
        XCTAssertNil(controller.issue(for: receipts))
        controller.reportRejectedUpload(.unauthorized(isOAuth: true), job: job)
        XCTAssertEqual(controller.issue(for: inbox), .expired)
        XCTAssertEqual(controller.issue(for: receipts), .expired)
        XCTAssertNil(controller.issue(for: previous))
        controller.refreshDestinations(for: home.id)
        try await waitForAccountOperation(controller)
        XCTAssertNil(controller.issue(for: inbox))
        XCTAssertTrue(controller.destinationChoices.contains { $0.id == receipts })
        controller.signOut(home.id)
        XCTAssertEqual(prefs.defaultDestinationID, previous)
        XCTAssertEqual(prefs.oauthToken(for: previous.connectionID), "prior")
        XCTAssertNil(prefs.oauthToken(for: home.id))
    }

    @MainActor
    func testNonJSONRefreshKeepsDefaultAndAuthorizedDestinations() async throws {
        for token in ["html", "truncated"] {
            let controller = try connectedFixture(token: token)
            defer { controller.stopBackgroundTasks() }
            let prefs = controller.preferences
            let target = try XCTUnwrap(prefs.defaultDestination)
            controller.refreshDestinations(for: target.id.connectionID)
            try await waitForAccountOperation(controller)
            XCTAssertNotNil(controller.signInError)
            XCTAssertEqual(prefs.defaultDestination, target)
            XCTAssertTrue(controller.destinationChoices.contains { $0.id == target.id })
        }
    }

    @MainActor
    func testEmptyAndMalformedResponsesDisableOnlyAffectedAccount() async throws {
        for token in ["empty", "invalid"] {
            let controller = try connectedFixture(token: token)
            defer { controller.stopBackgroundTasks() }
            let prefs = controller.preferences
            let id = try XCTUnwrap(prefs.defaultDestinationID)
            controller.refreshDestinations(for: id.connectionID)
            try await waitForAccountOperation(controller)
            XCTAssertNotNil(controller.signInError)
            XCTAssertNil(prefs.defaultDestinationID)
            XCTAssertNil(prefs.destination(id))
            XCTAssertEqual(prefs.oauthConnections.count, 1)
            XCTAssertEqual(prefs.destinations.map(\.authMode), [.customWebhook])
            XCTAssertFalse(controller.destinationChoices.isEmpty)
        }
    }

    @MainActor
    func testRevokedSessionCanSignInAgainWithoutSigningOut() async throws {
        let controller = try connectedFixture(token: "expired")
        defer { controller.stopBackgroundTasks() }
        controller.runHandshake()
        try await waitForAccountOperation(controller)
        XCTAssertEqual(controller.sessionIssue, .expired)
        XCTAssertNil(controller.handshakeStatus)
        XCTAssertNil(controller.signInError)
        controller.startOAuthSignIn { _ in false }
        controller.cancelOAuthSignIn()
        XCTAssertEqual(controller.sessionIssue, .expired)
        XCTAssertEqual(controller.preferences.oauthAccessToken, "expired")
        controller.startOAuthSignIn { _ in false }
        try await waitForAccountOperation(controller)
        XCTAssertNotNil(controller.signInError)
        XCTAssertEqual(controller.sessionIssue, .expired)
        XCTAssertEqual(controller.preferences.oauthAccessToken, "expired")

        let initial = SettingsFixtureProtocol.revocations
        controller.preferences.oauthRevocationEndpoint = "https://example.com/revoke-after-upload"
        let (gate, finish) = AsyncStream<Void>.makeStream()
        let upload = Task { for await _ in gate {} }
        defer { finish.finish() }
        controller.currentUpload = { upload }
        controller.startOAuthSignIn { url in
            guard url.host == "example.com", url.path == "/oauth/authorize",
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  let state = items.first(where: { $0.name == "state" })?.value,
                  let redirect = items.first(where: { $0.name == "redirect_uri" })?.value,
                  var callback = URLComponents(string: redirect), callback.host == "127.0.0.1" else { return false }
            callback.queryItems = [URLQueryItem(name: "state", value: state), URLQueryItem(name: "code", value: "test")]
            guard let url = callback.url else { return false }
            return await SettingsControllerTests.openCallback(url)
        }
        XCTAssertTrue(controller.signingIn)
        XCTAssertFalse(controller.beginDestinationEdit(), "A late editor request cannot cancel reconnect")
        try await waitForAccountOperation(controller)
        XCTAssertNil(controller.sessionIssue)
        XCTAssertNil(controller.signInError)
        XCTAssertEqual(controller.preferences.oauthAccessToken, "fresh")
        XCTAssertEqual(controller.handshakeStatus?.ok, true)
        XCTAssertEqual(SettingsFixtureProtocol.revocations, initial)
        finish.finish()
        let deadline = ContinuousClock.now + .seconds(3)
        while SettingsFixtureProtocol.revocations == initial, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(SettingsFixtureProtocol.revocations, initial + 1)
    }

    @MainActor
    func testRetryAfterReconnectAsksBeforeSendingAnOlderInboxDrop() async throws {
        let controller = try connectedFixture(token: "expired")
        defer { controller.stopBackgroundTasks() }
        let prefs = controller.preferences
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let record = DropRecord(
            filename: file.lastPathComponent, byteSize: 1, fileExtension: "png", routeLabel: "Inbox",
            status: .failed, sourcePath: file.path, endpointURL: prefs.activeEndpointURL, authMode: .laravelOS
        )
        prefs.addOrUpdateDrop(record)
        var attempts: [QueuedDropJob] = []
        controller.onRetryDrop = { drop, confirmation in
            do { attempts.append(try prefs.acceptRetry(drop, confirming: confirmation)) }
            catch { XCTFail("Unexpected retry error: \(error)") }
        }
        controller.runHandshake()
        try await waitForAccountOperation(controller)
        controller.selectedTab = .recent
        controller.requestRetry(record)
        XCTAssertEqual(controller.selectedTab, .destination)
        XCTAssertNil(controller.retryConfirmation)

        prefs.applyOAuthSignIn(OAuthSignInResult(
            baseURL: prefs.osBaseURL, accessToken: "fresh", revocationEndpoint: prefs.oauthRevocationEndpoint,
            account: OSAccountSnapshot(
                userName: "Test", userEmail: "me@example.com", workspaceName: "Home", dropsEndpoint: prefs.activeEndpointURL
            )
        ))
        controller.runHandshake()
        try await waitForAccountOperation(controller)
        controller.selectedTab = .recent
        controller.requestRetry(record)
        XCTAssertEqual(controller.retryConfirmation?.record, record)
        controller.retryConfirmation = nil
        XCTAssertEqual(prefs.recentDrops, [record])
        XCTAssertTrue(attempts.isEmpty)

        controller.requestRetry(record)
        let confirmation = try XCTUnwrap(controller.retryConfirmation)
        controller.retryConfirmation = nil
        controller.requestRetry(record, confirming: confirmation)
        XCTAssertTrue(prefs.canStart(try XCTUnwrap(attempts.first)))
        prefs.markInFlightDropsInterrupted()
        controller.requestRetry(try XCTUnwrap(prefs.recentDrops.first))
        XCTAssertNil(controller.retryConfirmation)
        XCTAssertEqual(attempts.count, 2)
    }

    @MainActor
    func testOnlyLaravelAuthorizationFailuresOfferSignInAgain() async throws {
        let cases: [(String, SettingsController.SessionIssue?)] = [
            ("profile-expired", .expired), ("profile-denied", .profile),
            ("inbox-denied", .denied), ("missing-scope", .denied), ("unavailable", nil)
        ]
        for (token, issue) in cases {
            let controller = try connectedFixture(token: token)
            defer { controller.stopBackgroundTasks() }
            controller.runHandshake()
            try await waitForAccountOperation(controller)
            XCTAssertEqual(controller.sessionIssue, issue)
            let target = try XCTUnwrap(controller.preferences.defaultDestination)
            XCTAssertEqual(controller.isReady(target), issue == nil || issue == .profile)
            if issue != nil { XCTAssertNil(controller.handshakeStatus) }
            else { XCTAssertEqual(controller.handshakeStatus?.statusCode, 503) }
        }
        let webhook = try fixture()
        try webhook.preferences.setDefaultDestination(XCTUnwrap(webhook.preferences.webhookConnections.first?.destinationID))
        webhook.runHandshake()
        try await waitForAccountOperation(webhook)
        XCTAssertNil(webhook.sessionIssue)
        XCTAssertEqual(webhook.handshakeStatus?.statusCode, 401)
    }

    @MainActor
    func testProfileWarningCannotOverrideDeniedUploadOrExpiredToken() async throws {
        let controller = try connectedFixture(token: "profile-denied")
        defer { controller.stopBackgroundTasks() }
        let target = try XCTUnwrap(controller.preferences.defaultDestination)
        let job = try XCTUnwrap(controller.preferences.makeQueuedDropJob(for: URL(fileURLWithPath: "/fixture")))
        controller.refreshDestinations(for: target.id.connectionID)
        try await waitForAccountOperation(controller)
        XCTAssertTrue(controller.destinationChoices.contains { $0.id == target.id })
        controller.reportRejectedUpload(.insufficientScope, job: job)
        XCTAssertEqual(controller.sessionIssue, .denied)
        XCTAssertFalse(controller.isReady(target))
        controller.reportRejectedUpload(.unauthorized(isOAuth: true), job: job)
        controller.refreshDestinations(for: target.id.connectionID)
        try await waitForAccountOperation(controller)
        XCTAssertEqual(controller.sessionIssue, .expired)
        XCTAssertFalse(controller.isReady(target))
    }

    @MainActor
    func testPolicyRejectionShowsMessageWithoutDisablingDestination() async throws {
        let controller = try connectedFixture(token: "policy")
        defer { controller.stopBackgroundTasks() }
        controller.runHandshake()
        try await waitForAccountOperation(controller)
        XCTAssertNil(controller.sessionIssue)
        XCTAssertTrue(controller.isReady(try XCTUnwrap(controller.preferences.defaultDestination)))
        XCTAssertEqual(controller.handshakeStatus?.message, "HTTP 403: Workspace policy doesn't allow direct drops to this destination.")
    }

    @MainActor
    func testRejectedUploadCanRecoverByRecheckingTheCurrentSession() async throws {
        let controller = try connectedFixture(token: "fresh")
        defer { controller.stopBackgroundTasks() }
        let prefs = controller.preferences
        let job = try XCTUnwrap(prefs.makeQueuedDropJob(for: URL(fileURLWithPath: "/fixture")))
        controller.reportRejectedUpload(.httpFailure(403, "File type blocked"), job: job)
        XCTAssertNil(controller.sessionIssue)
        controller.reportRejectedUpload(.unauthorized(isOAuth: true), job: job)
        XCTAssertEqual(controller.sessionIssue, .expired)
        controller.runHandshake()
        try await waitForAccountOperation(controller)
        XCTAssertNil(controller.sessionIssue)
        XCTAssertEqual(controller.handshakeStatus?.ok, true)
        controller.reportRejectedUpload(.insufficientScope, job: job)
        XCTAssertEqual(controller.sessionIssue, .denied)
        controller.signOut()
        controller.reportRejectedUpload(.unauthorized(isOAuth: true), job: job)
        XCTAssertNil(controller.sessionIssue)
    }

    @MainActor
    func testManualAndAutomaticChecksCoalesceAndCannotReplaceAnInstall() async throws {
        let controller = try fixture()
        defer { controller.stopBackgroundTasks() }
        let initial = SettingsFixtureProtocol.checks
        controller.checkForUpdates(automatic: true)
        controller.checkForUpdates()
        XCTAssertTrue(controller.checkingForUpdates)
        let deadline = ContinuousClock.now + .seconds(3)
        while controller.checkingForUpdates, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(SettingsFixtureProtocol.checks, initial + 1)
        XCTAssertEqual(controller.updateInfo?.newVersion, "1.2.0")
        controller.hasActiveUploads = { true }
        controller.installAvailableUpdate()
        XCTAssertFalse(controller.installingUpdate)
        XCTAssertTrue(controller.updateInstallError?.contains("active drops") == true)
        controller.installingVersion = controller.updateInfo?.newVersion
        controller.checkForUpdates(automatic: true)
        controller.checkForUpdates()
        XCTAssertFalse(controller.checkingForUpdates)
        XCTAssertEqual(controller.updateInfo?.newVersion, "1.2.0")
    }

    @MainActor
    func testLeavingEditorCancelsOldAccountAndHandshakeResults() async throws {
        let controller = try fixture()
        defer { controller.stopBackgroundTasks() }
        controller.startOAuthSignIn { _ in false }
        XCTAssertTrue(controller.signingIn)
        controller.invalidateAccountOperations()
        XCTAssertFalse(controller.signingIn)
        let id = try controller.preferences.saveWebhook(
            name: "Files", endpoint: "https://example.com/drops", signingKey: "fixture", makeDefault: true
        )
        controller.runHandshake()
        XCTAssertTrue(controller.testingHandshake)
        XCTAssertTrue(controller.beginDestinationEdit())
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(controller.testingHandshake)
        XCTAssertFalse(controller.signingIn)
        XCTAssertNil(controller.handshakeStatus)
        XCTAssertNil(controller.signInError)
        XCTAssertEqual(controller.preferences.defaultDestinationID?.connectionID, id)
        XCTAssertEqual(controller.preferences.webhookSettings(for: id)?.signingKey, "fixture")
    }

    @MainActor
    func testQuitDuringUpdateCancelsDownloadAndRepliesOnce() async throws {
        let controller = try fixture()
        defer { controller.stopBackgroundTasks() }
        var replies: [Bool] = []
        XCTAssertFalse(controller.deferQuitDuringInstall { replies.append($0) })
        controller.updateInfo = UpdateInfo(available: true, currentVersion: "1.0.0", newVersion: "1.2.0")
        controller.installAvailableUpdate()
        XCTAssertTrue(controller.deferQuitDuringInstall { replies.append($0) })
        let deadline = ContinuousClock.now + .seconds(2)
        while replies.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(replies, [true])
        XCTAssertFalse(controller.installingUpdate)
        XCTAssertNil(controller.updateInstallError)
    }

    @MainActor
    func testStoppingChecksDropsLateResultsAndReleasesController() async throws {
        var controller: SettingsController? = try fixture()
        weak var weakController = controller
        controller?.checkForUpdates()
        controller?.stopBackgroundTasks()
        XCTAssertEqual(controller?.checkingForUpdates, false)
        controller = nil
        await Task.yield()
        XCTAssertNil(weakController)
    }
}
