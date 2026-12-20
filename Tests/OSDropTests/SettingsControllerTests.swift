import Foundation
import OSDropCore
import XCTest
@testable import OSDrop

private final class SettingsFixtureProtocol: URLProtocol, @unchecked Sendable {
    private static let counter = Counter()
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }
    static var checks: Int { counter.value }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let body: Data
        if url.lastPathComponent == "latest.json" {
            Self.counter.increment()
            let manifest = UpdateManifest(
                version: "1.2.0", url: "https://example.com/OSDrop.app.tar.gz", sha256: String(repeating: "a", count: 64)
            )
            body = try! JSONEncoder().encode(manifest)
        } else {
            body = Data("{}".utf8)
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class SettingsControllerTests: XCTestCase {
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
            preferences: prefs, backdrop: BackdropCaptureService(device: nil, checkPermission: { false }),
            uploader: DropUploader(configuration: config), oauthClient: OAuthClient(configuration: config), updater: updater
        )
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
        controller.installingUpdate = true
        controller.checkForUpdates(automatic: true)
        controller.checkForUpdates()
        XCTAssertFalse(controller.checkingForUpdates)
        XCTAssertEqual(controller.updateInfo?.newVersion, "1.2.0")
    }

    @MainActor
    func testModeChangesCancelOldAccountAndHandshakeResults() async throws {
        let controller = try fixture()
        defer { controller.stopBackgroundTasks() }
        controller.startOAuthSignIn()
        XCTAssertTrue(controller.signingIn)
        controller.switchAuthMode(to: .customWebhook)
        XCTAssertFalse(controller.signingIn)
        controller.signingKeyDraft = "fixture"
        controller.runHandshake()
        XCTAssertTrue(controller.testingHandshake)
        controller.switchAuthMode(to: .laravelOS)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(controller.testingHandshake)
        XCTAssertFalse(controller.signingIn)
        XCTAssertNil(controller.handshakeStatus)
        XCTAssertNil(controller.signInError)
        XCTAssertEqual(controller.preferences.authMode, .laravelOS)
        XCTAssertEqual(controller.preferences.signingKey, "fixture")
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
