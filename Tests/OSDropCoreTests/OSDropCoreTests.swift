import XCTest
import CoreGraphics
import Network
@testable import OSDropCore

final class OSDropCoreTests: XCTestCase {
    func testEndpointValidation() {
        XCTAssertNotNil(WebhookSigner.validateEndpoint("https://os.home.example.com/api/drops"))
        XCTAssertNotNil(WebhookSigner.validateEndpoint("http://127.0.0.1:8787/drops"))
        XCTAssertNotNil(WebhookSigner.validateEndpoint("http://localhost:8080/api/drops"))
        XCTAssertNotNil(WebhookSigner.validateEndpoint("http://[::1]:8787/drops"))
        XCTAssertNil(WebhookSigner.validateEndpoint("https://user@example.com/drops"))
        XCTAssertNil(WebhookSigner.validateEndpoint("https://example.com/drops#fragment"))
        XCTAssertNotNil(WebhookSigner.validateEndpoint("http://os.home.internal/api/drops"))
        XCTAssertNotNil(WebhookSigner.validateEndpoint("http://mac-mini.local:9000/drops"))

        XCTAssertNil(WebhookSigner.validateEndpoint(""))
        XCTAssertNil(WebhookSigner.validateEndpoint("http://example.com/drops"))
        XCTAssertNil(WebhookSigner.validateEndpoint("ftp://localhost/drops"))
        XCTAssertNil(WebhookSigner.validateEndpoint("not a url"))
    }

    func testWebhookSignatureMatchesLaravelOSHexFormat() {
        let body = Data("hello laravel os".utf8)
        let secret = "whsec_test_secret_123"
        let id = "00000000-0000-4000-8000-000000000001"
        let ts: Int64 = 1766170000

        let meta = WebhookSigner.sign(data: body, secret: secret, webhookID: id, timestamp: ts)
        XCTAssertEqual(meta.webhookID, id)
        XCTAssertEqual(meta.timestamp, "1766170000")
        XCTAssertEqual(meta.byteCount, Int64(body.count))
        XCTAssertEqual(meta.signature, "v1,e160b533abf1cf3e48dca5e576f88c7f4628428f5f975b1618d1b44e82e3d9a6")

        XCTAssertTrue(WebhookSigner.verify(
            data: body,
            secret: secret,
            webhookID: id,
            timestamp: meta.timestamp,
            signatureHeader: meta.signature!
        ))
        XCTAssertFalse(WebhookSigner.verify(
            data: Data("tampered".utf8),
            secret: secret,
            webhookID: id,
            timestamp: meta.timestamp,
            signatureHeader: meta.signature!
        ))
        XCTAssertFalse(WebhookSigner.verify(
            data: body,
            secret: "wrong_secret",
            webhookID: id,
            timestamp: meta.timestamp,
            signatureHeader: meta.signature!
        ))
    }

    func testStreamingFileSignatureMatchesInMemorySignature() throws {
        // Multi-chunk (> 256 KB) payload to exercise chunked streaming loop
        var bytes = [UInt8](repeating: 0, count: 600_000)
        for i in 0..<bytes.count {
            bytes[i] = UInt8((i * 31 + 17) & 0xFF)
        }
        let data = Data(bytes)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("osdrop-test-\(UUID().uuidString).bin")
        try data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let id = "11111111-2222-4333-8444-555555555555"
        let ts: Int64 = 1766171234
        let secret = "my-signing-key-with-spaces "

        let inMem = WebhookSigner.sign(data: data, secret: secret, webhookID: id, timestamp: ts)
        let streamed = try WebhookSigner.signFile(at: tmp, secret: secret, webhookID: id, timestamp: ts)

        XCTAssertEqual(streamed, inMem)
    }

    func testEmptySecretOmitsSignatureHeader() {
        let meta = WebhookSigner.sign(data: Data("abc".utf8), secret: "")
        XCTAssertNil(meta.signature)
        XCTAssertEqual(meta.sha256Hex, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testBuildUploadRequestSetsExpectedHeaders() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("osdrop-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tmp = dir.appendingPathComponent("receipt 2026.pdf")
        try Data("%PDF-1.4\n".utf8).write(to: tmp)

        let endpoint = URL(string: "http://127.0.0.1:8787/drops")!
        let (req, meta) = try DropUploader.buildUploadRequest(
            endpoint: endpoint,
            fileURL: tmp,
            displayFilename: "receipt 2026.pdf",
            auth: .hmacSecret("topsecret"),
            routeHeader: DropRoute.receipts.headerValue
        )

        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "User-Agent"), "os-drop/\(AppUpdater.bundleShortVersion())")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/pdf")
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Drop-Filename"), "receipt%202026.pdf")
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Drop-Size"), "9")
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Drop-SHA256"), meta.sha256Hex)
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Drop-Route"), "receipts")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Webhook-Id"), meta.webhookID)
        XCTAssertEqual(req.value(forHTTPHeaderField: "Webhook-Timestamp"), meta.timestamp)
        XCTAssertEqual(req.value(forHTTPHeaderField: "Webhook-Signature"), meta.signature)
    }

    func testNormalizedDisplayRectMath() {
        // Screen 1512x982 with 37pt top menubar; 156x156 window at top-right with 24pt inset
        let screenFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let visibleFrame = CGRect(x: 0, y: 0, width: 1512, height: 945)
        let winFrame = DropCorner.topRight.windowFrame(size: 156, inset: 24, in: visibleFrame)

        XCTAssertEqual(winFrame.origin.x, 1332)
        XCTAssertEqual(winFrame.origin.y, 765)

        let norm = DropCorner.normalizedRect(windowFrame: winFrame, screenFrame: screenFrame)
        XCTAssertEqual(norm.x, Float(1332.0 / 1512.0), accuracy: 0.0001)
        // Top of window is 37 + 24 = 61pt from top of screen
        XCTAssertEqual(norm.y, Float(61.0 / 982.0), accuracy: 0.0001)
        XCTAssertEqual(norm.z, Float(156.0 / 1512.0), accuracy: 0.0001)
        XCTAssertEqual(norm.w, Float(156.0 / 982.0), accuracy: 0.0001)

        // Secondary display with negative X origin
        let secondScreen = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let blWin = DropCorner.bottomLeft.windowFrame(size: 140, inset: 20, in: secondScreen)
        let norm2 = DropCorner.normalizedRect(windowFrame: blWin, screenFrame: secondScreen)
        XCTAssertEqual(norm2.x, Float(20.0 / 1920.0), accuracy: 0.0001)
        XCTAssertEqual(norm2.y, Float((1080.0 - 160.0) / 1080.0), accuracy: 0.0001)

        // Cropped sourceRect mapping (e.g. 56pt overscan around 156x156 window -> 268x268 capture)
        let cropRect = CGRect(x: 1332 - 56, y: 61 - 56, width: 156 + 112, height: 156 + 112)
        let normCropped = DropCorner.normalizedRect(windowFrame: winFrame, screenFrame: screenFrame, inCaptureRect: cropRect)
        XCTAssertEqual(normCropped.x, Float(56.0 / 268.0), accuracy: 0.0001)
        XCTAssertEqual(normCropped.y, Float(56.0 / 268.0), accuracy: 0.0001)
        XCTAssertEqual(normCropped.z, Float(156.0 / 268.0), accuracy: 0.0001)
        XCTAssertEqual(normCropped.w, Float(156.0 / 268.0), accuracy: 0.0001)
    }

    func testNearestCornerDetection() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        XCTAssertEqual(DropCorner.nearest(to: CGPoint(x: 100, y: 700), in: bounds), .topLeft)
        XCTAssertEqual(DropCorner.nearest(to: CGPoint(x: 900, y: 700), in: bounds), .topRight)
        XCTAssertEqual(DropCorner.nearest(to: CGPoint(x: 100, y: 100), in: bounds), .bottomLeft)
        XCTAssertEqual(DropCorner.nearest(to: CGPoint(x: 900, y: 100), in: bounds), .bottomRight)
    }

    @MainActor
    func testAppearanceRestoresSmallSizesAndDistinguishesZeroDepthFromMissing() throws {
        let suite = "OSDrop.appearance.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = DropPreferences(defaults: defaults, keychain: InMemorySecretStore())
        XCTAssertEqual(prefs.widgetSize, 148)
        XCTAssertEqual(prefs.gravity, 1)
        XCTAssertEqual(DropPreferences.widgetSizeRange, 48...220)
        XCTAssertEqual(DropPreferences.depthRange, 0...1.8)

        for (size, depth) in [(48.0, 0.0), (64, 0.15), (88, 0.35), (96, 0.4), (220, 1.8)] {
            prefs.widgetSize = size
            prefs.gravity = depth
            let restored = DropPreferences(defaults: defaults, keychain: InMemorySecretStore())
            XCTAssertEqual(restored.widgetSize, size)
            XCTAssertEqual(restored.gravity, depth)
        }

        defaults.set(-1, forKey: "osdrop.widgetSize")
        defaults.set("invalid", forKey: "osdrop.gravity")
        let invalid = DropPreferences(defaults: defaults, keychain: InMemorySecretStore())
        XCTAssertEqual(invalid.widgetSize, 148)
        XCTAssertEqual(invalid.gravity, 1)
    }

    @MainActor
    func testFloatWhenDraggingMigratesAlwaysAndPreservesDesktop() throws {
        XCTAssertEqual(WindowLayerMode.allCases, [.autoFloat, .desktop])
        let suite = "OSDrop.float.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "osdrop.windowLayer"
        for saved in [nil, "floating", "auto_float", "desktop", "unknown"] {
            defaults.set(saved, forKey: key)
            let prefs = DropPreferences(defaults: defaults, keychain: InMemorySecretStore())
            XCTAssertEqual(prefs.windowLayer, saved == "desktop" ? .desktop : .autoFloat)
            if saved == "floating" {
                XCTAssertEqual(defaults.string(forKey: key), "auto_float")
            }
            prefs.windowLayer = prefs.windowLayer == .autoFloat ? .desktop : .autoFloat
            let restored = DropPreferences(defaults: defaults, keychain: InMemorySecretStore())
            XCTAssertEqual(restored.windowLayer, prefs.windowLayer)
        }
    }

    @MainActor
    func testBlendMigrationPreservesOtherSettingsAndOnlyFileOptsInToWallpaper() throws {
        XCTAssertEqual(BackdropMode.allCases, [.glass, .wallpaper])
        for saved in [nil, "snapshot_all", "snapshot_wallpaper", "direct_wallpaper", "unknown", "glass", "wallpaper"] {
            let suite = "OSDrop.blend.\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(saved, forKey: "osdrop.backdropMode")
            defaults.set("desktop", forKey: "osdrop.windowLayer")
            defaults.set(1.55, forKey: "osdrop.gravity")
            defaults.set(116, forKey: "osdrop.widgetSize")
            let prefs = DropPreferences(defaults: defaults, keychain: InMemorySecretStore())
            let mode: BackdropMode = saved == "direct_wallpaper" || saved == "wallpaper" ? .wallpaper : .glass
            XCTAssertEqual(prefs.backdropMode, mode)
            XCTAssertEqual(prefs.windowLayer, .desktop)
            XCTAssertEqual(prefs.widgetSize, 116)
            XCTAssertEqual(prefs.gravity, 1.55)
            let migrated = saved == "snapshot_all" || saved == "snapshot_wallpaper"
            XCTAssertEqual(prefs.showBlendMigrationNotice, migrated)
            if migrated || saved == "direct_wallpaper" {
                XCTAssertEqual(defaults.string(forKey: "osdrop.backdropMode"), mode.rawValue)
            }
            let reopened = DropPreferences(defaults: defaults, keychain: InMemorySecretStore())
            XCTAssertEqual(reopened.showBlendMigrationNotice, migrated)
            reopened.dismissBlendMigrationNotice()
            reopened.backdropMode = mode == .glass ? .wallpaper : .glass
            let final = DropPreferences(defaults: defaults, keychain: InMemorySecretStore())
            XCTAssertEqual(final.backdropMode, reopened.backdropMode)
            XCTAssertFalse(final.showBlendMigrationNotice)
        }
    }

    @MainActor
    func testPreferencesPersistsSecretToStore() throws {
        let suiteName = "com.aarondfrancis.osdrop.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = InMemorySecretStore()
        let prefs = DropPreferences(defaults: defaults, keychain: store)
        XCTAssertFalse(prefs.showMenuBarIcon)
        XCTAssertEqual(prefs.windowLayer, .autoFloat)
        prefs.endpointURL = "https://os.home.internal/api/drops"
        XCTAssertTrue(prefs.updateSigningKey("secret_abc_123"))
        prefs.corner = .bottomRight
        prefs.showMenuBarIcon = true

        XCTAssertEqual(try store.readSecret(account: "webhook-signing-key"), "secret_abc_123")

        let reloaded = DropPreferences(defaults: defaults, keychain: store)
        XCTAssertEqual(reloaded.endpointURL, "https://os.home.internal/api/drops")
        XCTAssertEqual(reloaded.signingKey, "secret_abc_123")
        XCTAssertEqual(reloaded.corner, .bottomRight)
        XCTAssertTrue(reloaded.showMenuBarIcon)
    }

    func testPKCEPairMatchesRFC7636S256() throws {
        let pair = try PKCEPair.generate()
        XCTAssertEqual(pair.verifier.count, 43)
        XCTAssertEqual(pair.challenge, PKCEPair.sha256Base64URL(pair.verifier))
        XCTAssertFalse(pair.challenge.contains("+"))
        XCTAssertFalse(pair.challenge.contains("/"))
        XCTAssertFalse(pair.challenge.contains("="))
        // Official RFC 7636 Appendix B test vector
        XCTAssertEqual(
            PKCEPair.sha256Base64URL("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        )

        XCTAssertThrowsError(try PKCEPair.generate(randomGenerator: { _ in
            throw OAuthClientError.randomGenerationFailed(-50)
        }))
    }

    func testNormalizeBaseURL() {
        XCTAssertEqual(OAuthClient.normalizeBaseURL("os.example.com/")?.absoluteString, "https://os.example.com")
        XCTAssertEqual(OAuthClient.normalizeBaseURL("localhost:8000")?.absoluteString, "http://localhost:8000")
        XCTAssertEqual(OAuthClient.normalizeBaseURL("127.0.0.1:8000/")?.absoluteString, "http://127.0.0.1:8000")
        XCTAssertNil(OAuthClient.normalizeBaseURL("http://public.example.com"))
    }

    func testBearerUploadRequestSetsAuthorizationWithoutHMACHeaders() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("osdrop-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tmp = dir.appendingPathComponent("note.txt")
        try Data("hello inbox".utf8).write(to: tmp)

        let endpoint = URL(string: "https://os.home.example.com/api/drops")!
        let (req, _) = try DropUploader.buildUploadRequest(
            endpoint: endpoint,
            fileURL: tmp,
            displayFilename: "note.txt",
            auth: .bearer("osapp_deadbeef"),
            routeHeader: nil
        )

        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer osapp_deadbeef")
        XCTAssertNil(req.value(forHTTPHeaderField: "X-Drop-Route"))
        XCTAssertNil(req.value(forHTTPHeaderField: "Webhook-Signature"))
    }

    @MainActor
    func testOAuthSessionPersistsTokenToKeychainStore() throws {
        let suiteName = "com.aarondfrancis.osdrop.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = InMemorySecretStore()
        let prefs = DropPreferences(defaults: defaults, keychain: store)
        XCTAssertTrue(prefs.applyOAuthSignIn(OAuthSignInResult(
            baseURL: "https://os.example.com",
            accessToken: "osapp_token_xyz",
            clientID: "cli_persisted",
            revocationEndpoint: "https://os.example.com/oauth/revoke",
            account: OSAccountSnapshot(
                userName: "Aaron",
                userEmail: "aaron@example.com",
                workspaceName: "Home OS",
                dropsEndpoint: "https://os.example.com/api/drops"
            )
        )))

        XCTAssertTrue(prefs.isConfigured)
        XCTAssertEqual(try store.readSecret(account: "oauth-access-token"), "osapp_token_xyz")

        let reloaded = DropPreferences(defaults: defaults, keychain: store)
        XCTAssertTrue(reloaded.isSignedInToOS)
        XCTAssertEqual(reloaded.accountEmail, "aaron@example.com")
        XCTAssertEqual(reloaded.oauthClientID, "cli_persisted")
        XCTAssertEqual(reloaded.activeEndpointURL, "https://os.example.com/api/drops")
        XCTAssertEqual(reloaded.activeDestinationLabel, "Inbox")

        let job = try XCTUnwrap(reloaded.makeQueuedDropJob(for: URL(fileURLWithPath: "/tmp/example.txt")))
        XCTAssertNil(job.routeHeader)
        XCTAssertEqual(job.auth, .bearer("osapp_token_xyz"))

        XCTAssertTrue(reloaded.clearOAuthSession())
        XCTAssertFalse(reloaded.isSignedInToOS)
        XCTAssertEqual(reloaded.oauthClientID, "")
        XCTAssertNil(try store.readSecret(account: "oauth-access-token"))
    }

    func testUpdateManifestValidationAcceptsValidAndRejectsInsecureOrBadSHA() throws {
        let valid = UpdateManifest(
            version: "0.2.0",
            pubDate: "2026-12-19T00:00:00Z",
            notes: "Bug fixes",
            url: "https://github.com/aarondfrancis/os-drop/releases/download/v0.2.0/OSDrop_0.2.0_universal.app.tar.gz",
            sha256: "0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef",
            dmgUrl: "https://github.com/aarondfrancis/os-drop/releases/download/v0.2.0/OSDrop_0.2.0_universal.dmg"
        )
        let parsed = try AppUpdater.validateManifest(valid, allowLocalhostHTTP: false)
        XCTAssertEqual(parsed.version, SemVer(major: 0, minor: 2, patch: 0))
        XCTAssertEqual(parsed.sha256, valid.sha256.lowercased())

        var httpManifest = valid
        httpManifest.url = "http://example.com/OSDrop.app.tar.gz"
        XCTAssertThrowsError(try AppUpdater.validateManifest(httpManifest, allowLocalhostHTTP: false))

        var localhostManifest = valid
        localhostManifest.url = "http://127.0.0.1:8080/OSDrop.app.tar.gz"
        localhostManifest.dmgUrl = "http://localhost:8080/OSDrop.dmg"
        XCTAssertThrowsError(try AppUpdater.validateManifest(localhostManifest, allowLocalhostHTTP: false))
        XCTAssertNoThrow(try AppUpdater.validateManifest(localhostManifest, allowLocalhostHTTP: true))

        var badSHA = valid
        badSHA.sha256 = "not-a-sha"
        XCTAssertThrowsError(try AppUpdater.validateManifest(badSHA, allowLocalhostHTTP: false))

        var badVer = valid
        badVer.version = "v0.2.0"
        XCTAssertThrowsError(try AppUpdater.validateManifest(badVer, allowLocalhostHTTP: false))
    }

    func testSemVerParsingAndPrecedenceComparison() throws {
        XCTAssertTrue(try AppUpdater.isNewer(current: "0.1.0", candidate: SemVer(major: 0, minor: 2, patch: 0)))
        XCTAssertFalse(try AppUpdater.isNewer(current: "0.2.0", candidate: SemVer(major: 0, minor: 2, patch: 0)))
        XCTAssertFalse(try AppUpdater.isNewer(current: "0.3.0", candidate: SemVer(major: 0, minor: 2, patch: 0)))

        let beta1 = try SemVer.parse("1.0.0-beta.1")
        let beta2 = try SemVer.parse("1.0.0-beta.2")
        let release = try SemVer.parse("1.0.0")
        XCTAssertTrue(beta1 < beta2)
        XCTAssertTrue(beta2 < release)
        XCTAssertEqual(try SemVer.parse("1.2.3+build.42"), try SemVer.parse("1.2.3+build.99"))
    }

    func testFindAppBundleAncestorFromExecutable() {
        let bundled = URL(fileURLWithPath: "/Applications/OS Drop.app/Contents/MacOS/OSDrop")
        XCTAssertEqual(AppUpdater.findAppBundleAncestor(of: bundled)?.path, "/Applications/OS Drop.app")

        let dev = URL(fileURLWithPath: "/Users/dev/os-drop/.build/debug/OSDrop")
        XCTAssertNil(AppUpdater.findAppBundleAncestor(of: dev))
    }

    func testParseTeamIdentifierFromCodesignOutput() {
        let signed = "Executable=/Applications/OS Drop.app/Contents/MacOS/OSDrop\nTeamIdentifier=ABC123XYZ0\n"
        XCTAssertEqual(AppUpdater.parseTeamIdentifier(from: signed), "ABC123XYZ0")

        let adhoc = "Signature=adhoc\nTeamIdentifier=not set\n"
        XCTAssertNil(AppUpdater.parseTeamIdentifier(from: adhoc))
    }

    func testManifestURLResolutionRespectsEnvOverride() {
        let defaultRes = AppUpdater.resolveManifestURL(env: [:])
        XCTAssertEqual(defaultRes.url, AppUpdater.defaultManifestURL)
        XCTAssertFalse(defaultRes.allowLocalhostHTTP)

        let overrideRes = AppUpdater.resolveManifestURL(env: [
            AppUpdater.updateURLEnvKey: "http://127.0.0.1:9000/latest.json"
        ])
        XCTAssertEqual(overrideRes.url, "http://127.0.0.1:9000/latest.json")
        XCTAssertTrue(overrideRes.allowLocalhostHTTP)
    }

    // MARK: - Audit Regression Tests

    @MainActor
    func testKeychainFailurePreventsCommitAndSurfacesError() {
        final class FailingSecretStore: SecretStore, @unchecked Sendable {
            func saveSecret(_ value: String, account: String) throws {
                throw KeychainError.unexpectedStatus(-25293)
            }
            func readSecret(account: String) throws -> String? {
                throw KeychainError.unexpectedStatus(-25308)
            }
            func deleteSecret(account: String) throws {
                throw KeychainError.unexpectedStatus(-25293)
            }
        }

        let suiteName = "com.aarondfrancis.osdrop.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = DropPreferences(defaults: defaults, keychain: FailingSecretStore())
        XCTAssertNotNil(prefs.lastKeychainError)

        let committed = prefs.applyOAuthSignIn(OAuthSignInResult(
            baseURL: "https://os.example.com",
            accessToken: "osapp_fail",
            revocationEndpoint: "https://os.example.com/oauth/revoke",
            account: OSAccountSnapshot(
                userName: "Aaron",
                userEmail: "aaron@example.com",
                workspaceName: "Home OS",
                dropsEndpoint: "https://os.example.com/api/drops"
            )
        ))
        XCTAssertFalse(committed)
        XCTAssertFalse(prefs.isSignedInToOS)
        XCTAssertEqual(prefs.accountEmail, "")
        XCTAssertNotNil(prefs.lastKeychainError)
    }

    @MainActor
    func testQueuedDropJobSnapshotsDestinationAndReconcilesInterruptedUploadsOnReload() throws {
        let suiteName = "com.aarondfrancis.osdrop.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("osdrop-job-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("invoice.pdf")
        try Data("pdf".utf8).write(to: file)

        let store = InMemorySecretStore()
        let prefs = DropPreferences(defaults: defaults, keychain: store)
        prefs.authMode = .customWebhook
        prefs.endpointURL = "http://127.0.0.1:8787/drops"
        XCTAssertTrue(prefs.updateSigningKey("key1"))
        prefs.route = .receipts

        let job = try XCTUnwrap(prefs.makeQueuedDropJob(for: file))
        // Mutating preferences after snapshot must NOT affect the already-accepted job.
        prefs.endpointURL = "https://other.example.com/drops"
        prefs.route = .knowledge
        XCTAssertEqual(job.endpointURL, "http://127.0.0.1:8787/drops")
        XCTAssertEqual(job.routeHeader, "receipts")
        XCTAssertEqual(job.auth, .hmacSecret("key1"))

        let inFlight = DropRecord(
            id: job.id,
            filename: "invoice.pdf",
            byteSize: 3,
            fileExtension: "pdf",
            routeLabel: "Receipts",
            status: .uploading,
            sourcePath: file.path,
            endpointURL: job.endpointURL,
            routeHeader: job.routeHeader,
            authMode: .customWebhook
        )
        prefs.addOrUpdateDrop(inFlight)

        // Simulate abrupt restart: .uploading record must persist and be reconciled to .failed.
        let reloaded = DropPreferences(defaults: defaults, keychain: store)
        XCTAssertEqual(reloaded.recentDrops.count, 1)
        XCTAssertEqual(reloaded.recentDrops[0].status, .failed)
        XCTAssertNotNil(reloaded.recentDrops[0].statusDetail)

        // Retrying against a changed endpoint must refuse silent misrouting.
        let retryChanged = reloaded.makeRetryJob(for: reloaded.recentDrops[0])
        XCTAssertNil(retryChanged.job)
        XCTAssertNotNil(retryChanged.error)
    }

    func testLoopbackServerDeliversCallbackArrivingBeforeWaiterRegisters() async throws {
        let server = LoopbackCallbackServer()
        let port = try await server.start(timeoutSeconds: 5)
        defer { server.stop() }

        // Trigger the HTTP callback BEFORE waitForCallback() is called (race condition test).
        let callbackURL = URL(string: "http://127.0.0.1:\(port)/callback?code=early_code_123&state=early_state_456")!
        let (_, response) = try await loadLoopbackCallback(callbackURL)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)

        let received = try await server.waitForCallback(timeoutSeconds: 5)
        XCTAssertEqual(received.code, "early_code_123")
        XCTAssertEqual(received.state, "early_state_456")
        XCTAssertNil(received.error)
    }

    func testUpdaterRunProcessDrainsVerboseOutputWithoutDeadlock() throws {
        // Emit >160 KiB across both stdout and stderr to exceed the macOS 64 KiB pipe buffer.
        let res = try AppUpdater.runProcess(
            "/bin/sh",
            arguments: ["-c", "python3 -c 'import sys; sys.stdout.write(\"A\" * 100000); sys.stderr.write(\"B\" * 100000)'"],
            timeoutSeconds: 10
        )
        XCTAssertEqual(res.status, 0)
        XCTAssertEqual(res.stdout.count, 100_000)
        XCTAssertEqual(res.stderr.count, 100_000)
    }

    func testUpdaterRunProcessEnforcesTimeout() {
        XCTAssertThrowsError(try AppUpdater.runProcess(
            "/bin/sleep",
            arguments: ["10"],
            timeoutSeconds: 0.3
        )) { error in
            guard case AppUpdaterError.processTimedOut = error else {
                return XCTFail("Expected processTimedOut, got \(error)")
            }
        }
    }

    func testUpdaterAtomicSwapReplacesBundleAndReclaimsStaleLock() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("osdrop-swap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let oldApp = dir.appendingPathComponent("OS Drop.app", isDirectory: true)
        let newApp = dir.appendingPathComponent("Extracted.app", isDirectory: true)
        try FileManager.default.createDirectory(at: oldApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("v1".utf8).write(to: oldApp.appendingPathComponent("Contents/version.txt"))
        try Data("v2".utf8).write(to: newApp.appendingPathComponent("Contents/version.txt"))

        // Plant a stale lock with an unreachable dead PID to verify stale lock recovery.
        let lockURL = dir.appendingPathComponent(".OS Drop.app.install.lock")
        try "999999\n".write(to: lockURL, atomically: true, encoding: .utf8)

        try await AppUpdater.atomicSwapApp(extractedApp: newApp, destination: oldApp, verifyStaged: { _ in }) { destination in
            XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("Contents/version.txt"), encoding: .utf8), "v2")
            XCTAssertTrue(FileManager.default.fileExists(atPath: lockURL.path))
        }

        let content = try String(contentsOf: oldApp.appendingPathComponent("Contents/version.txt"), encoding: .utf8)
        XCTAssertEqual(content, "v2")
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockURL.path))
    }

    func testOAuthDiscoveryValidationEnforcesIssuerAndSameOrigin() throws {
        let base = URL(string: "https://os.example.com")!
        let valid = OAuthDiscoveryMetadata(
            issuer: "https://OS.EXAMPLE.COM:443",
            authorizationEndpoint: "https://os.example.com/oauth/authorize",
            tokenEndpoint: "https://os.example.com/oauth/token",
            registrationEndpoint: "https://os.example.com/oauth/register",
            revocationEndpoint: "https://os.example.com/oauth/revoke"
        )
        XCTAssertNoThrow(try OAuthClient.validateDiscovery(valid, baseURL: base))

        let badIssuer = OAuthDiscoveryMetadata(
            issuer: "https://evil.example.com",
            authorizationEndpoint: valid.authorizationEndpoint,
            tokenEndpoint: valid.tokenEndpoint,
            registrationEndpoint: valid.registrationEndpoint,
            revocationEndpoint: valid.revocationEndpoint
        )
        XCTAssertThrowsError(try OAuthClient.validateDiscovery(badIssuer, baseURL: base))

        let crossOriginToken = OAuthDiscoveryMetadata(
            issuer: valid.issuer,
            authorizationEndpoint: valid.authorizationEndpoint,
            tokenEndpoint: "https://evil.example.com/oauth/token",
            registrationEndpoint: valid.registrationEndpoint,
            revocationEndpoint: valid.revocationEndpoint
        )
        XCTAssertThrowsError(try OAuthClient.validateDiscovery(crossOriginToken, baseURL: base))

        let emptyOptional = OAuthDiscoveryMetadata(
            issuer: valid.issuer,
            authorizationEndpoint: valid.authorizationEndpoint,
            tokenEndpoint: valid.tokenEndpoint,
            registrationEndpoint: valid.registrationEndpoint,
            revocationEndpoint: ""
        )
        XCTAssertThrowsError(try OAuthClient.validateDiscovery(emptyOptional, baseURL: base))

        // normalizeBaseURL uses http:// strictly for loopback, normalizes case/ports/[::1], and rejects non-loopback HTTP & paths.
        XCTAssertEqual(OAuthClient.normalizeBaseURL("localhost:8080")?.absoluteString, "http://localhost:8080")
        XCTAssertEqual(OAuthClient.normalizeBaseURL("127.0.0.1:8080")?.absoluteString, "http://127.0.0.1:8080")
        XCTAssertEqual(OAuthClient.normalizeBaseURL("[::1]:8080")?.absoluteString, "http://[::1]:8080")
        XCTAssertEqual(OAuthClient.normalizeBaseURL("http://[::1]:80/")?.absoluteString, "http://[::1]")
        XCTAssertEqual(OAuthClient.normalizeBaseURL("HTTPS://OS.Example.COM:443/")?.absoluteString, "https://os.example.com")
        XCTAssertEqual(OAuthClient.normalizeBaseURL("myos.test")?.scheme, "https")
        XCTAssertEqual(OAuthClient.normalizeBaseURL("myos.local")?.scheme, "https")
        XCTAssertNil(OAuthClient.normalizeBaseURL("http://myos.local"))
        XCTAssertNil(OAuthClient.normalizeBaseURL("http://myos.test"))
        XCTAssertNil(OAuthClient.normalizeBaseURL("https://os.example.com/subpath"))

        let encoded = String(data: OAuthClient.formEncodedBody([("token", "os_abc+1/2="), ("client_id", "cli_1")]), encoding: .utf8)
        XCTAssertEqual(encoded, "token=os_abc%2B1%2F2%3D&client_id=cli_1")
    }

    func testFetchAccountPermissionsRevokeValidationAndRedirectRefusal() async throws {
        final class StubURLProtocol: URLProtocol, @unchecked Sendable {
            nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let handler = Self.handler else { return }
                do {
                    let (resp, data) = try handler(request)
                    if (300...399).contains(resp.statusCode),
                       let loc = resp.value(forHTTPHeaderField: "Location"),
                       let nextURL = URL(string: loc) {
                        var redirected = URLRequest(url: nextURL)
                        redirected.httpMethod = request.httpMethod
                        client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: resp)
                    } else {
                        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                        client?.urlProtocol(self, didLoad: data)
                        client?.urlProtocolDidFinishLoading(self)
                    }
                } catch {
                    client?.urlProtocol(self, didFailWithError: error)
                }
            }
            override func stopLoading() {}
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        let client = OAuthClient(configuration: cfg)
        let base = URL(string: "https://os.example.com")!

        // 403 on /api/me distinguishes profile permission loss from Inbox permission loss.
        StubURLProtocol.handler = { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 403, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(#"{"error":"insufficient_scope"}"#.utf8))
        }
        do {
            _ = try await client.fetchAccount(meEndpoint: "https://os.example.com/api/me", token: "os_tok", baseURL: base)
            XCTFail("Expected missingProfilePermission")
        } catch OAuthClientError.missingProfilePermission {
            // expected
        }

        // Missing drops in /api/me 200 must throw missingDropPermission instead of inventing Inbox.
        StubURLProtocol.handler = { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            let body = Data(#"{"user":{"name":"Aaron","email":"a@example.com"},"workspace":{"name":"Home"}}"#.utf8)
            return (resp, body)
        }
        do {
            _ = try await client.fetchAccount(meEndpoint: "https://os.example.com/api/me", token: "os_tok", baseURL: base)
            XCTFail("Expected missingDropPermission")
        } catch OAuthClientError.missingDropPermission {
            // expected
        }

        // Real loopback HTTP 302 redirect must NOT be followed by NoRedirectDelegate.
        final class RedirectFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func mark() { lock.withLock { value = true } }
            func get() -> Bool { lock.withLock { value } }
        }
        let targetHit = RedirectFlag()
        let targetListener = try NWListener(using: .tcp, on: .any)
        let targetQueue = DispatchQueue(label: "osdrop.test.redirect.target")
        let targetPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let resumed = RedirectFlag()
            targetListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !resumed.get(), let p = targetListener.port?.rawValue {
                        resumed.mark()
                        cont.resume(returning: p)
                    }
                case .failed(let err):
                    if !resumed.get() {
                        resumed.mark()
                        cont.resume(throwing: err)
                    }
                default: break
                }
            }
            targetListener.newConnectionHandler = { conn in
                targetHit.mark()
                conn.start(queue: targetQueue)
                let reply = Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok".utf8)
                conn.send(content: reply, completion: .contentProcessed { _ in conn.cancel() })
            }
            targetListener.start(queue: targetQueue)
        }
        defer { targetListener.cancel() }

        let redirectListener = try NWListener(using: .tcp, on: .any)
        let redirectQueue = DispatchQueue(label: "osdrop.test.redirect.src")
        let redirectPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let resumed = RedirectFlag()
            redirectListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !resumed.get(), let p = redirectListener.port?.rawValue {
                        resumed.mark()
                        cont.resume(returning: p)
                    }
                case .failed(let err):
                    if !resumed.get() {
                        resumed.mark()
                        cont.resume(throwing: err)
                    }
                default: break
                }
            }
            redirectListener.newConnectionHandler = { conn in
                conn.start(queue: redirectQueue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                    let reply = Data("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(targetPort)/steal\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                    conn.send(content: reply, completion: .contentProcessed { _ in conn.cancel() })
                }
            }
            redirectListener.start(queue: redirectQueue)
        }
        defer { redirectListener.cancel() }

        let realClient = OAuthClient()
        let loopbackBase = URL(string: "http://127.0.0.1:\(redirectPort)")!
        do {
            _ = try await realClient.fetchAccount(
                meEndpoint: "http://127.0.0.1:\(redirectPort)/api/me",
                token: "os_secret",
                baseURL: loopbackBase
            )
            XCTFail("Expected accountFetchFailed on 302 redirect")
        } catch OAuthClientError.accountFetchFailed(let msg) {
            XCTAssertTrue(msg.contains("302"), "Expected HTTP 302 refusal, got \(msg)")
        }
        XCTAssertFalse(targetHit.get(), "NoRedirectDelegate must refuse following redirects")

        // Cross-origin or missing baseURL on revoke must return false (unconfirmed).
        let unconfirmedCross = await client.revoke(revocationEndpoint: "https://evil.example.com/oauth/revoke", token: "os_secret", baseURL: base)
        XCTAssertFalse(unconfirmedCross)
        let unconfirmedNoBase = await client.revoke(revocationEndpoint: "https://os.example.com/oauth/revoke", token: "os_secret", baseURL: nil)
        XCTAssertFalse(unconfirmedNoBase)

        // Revoke sends form-encoded body with no Authorization header.
        var sawAuthHeader: String? = "unset"
        var sawContentType: String?
        var sawBody: String?
        StubURLProtocol.handler = { req in
            sawAuthHeader = req.value(forHTTPHeaderField: "Authorization")
            sawContentType = req.value(forHTTPHeaderField: "Content-Type")
            if let stream = req.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buf = [UInt8](repeating: 0, count: 1024)
                let n = stream.read(&buf, maxLength: buf.count)
                sawBody = String(bytes: buf.prefix(max(0, n)), encoding: .utf8)
            } else if let data = req.httpBody {
                sawBody = String(data: data, encoding: .utf8)
            }
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(#"{"ok":true}"#.utf8))
        }
        let ok = await client.revoke(revocationEndpoint: "https://os.example.com/oauth/revoke", token: "os_secret", baseURL: base, clientID: "cli_1")
        XCTAssertTrue(ok)
        XCTAssertNil(sawAuthHeader)
        XCTAssertEqual(sawContentType, "application/x-www-form-urlencoded")
        XCTAssertEqual(sawBody, "token=os_secret&client_id=cli_1")
    }

    func testSignInBestEffortRevokesTokenWhenProfileFetchFails() async throws {
        final class FlowURLProtocol: URLProtocol, @unchecked Sendable {
            nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let handler = Self.handler else { return }
                do {
                    let (resp, data) = try handler(request)
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data)
                    client?.urlProtocolDidFinishLoading(self)
                } catch {
                    client?.urlProtocol(self, didFailWithError: error)
                }
            }
            override func stopLoading() {}
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [FlowURLProtocol.self]
        let client = OAuthClient(configuration: cfg)

        final class CapturedString: @unchecked Sendable {
            private let lock = NSLock()
            private var value: String?
            func set(_ v: String) { lock.withLock { value = v } }
            func get() -> String? { lock.withLock { value } }
        }
        let revokedBody = CapturedString()

        FlowURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            switch path {
            case "/.well-known/oauth-authorization-server":
                let body = Data(#"""
                {
                  "issuer": "https://os.example.com",
                  "authorization_endpoint": "https://os.example.com/oauth/authorize",
                  "token_endpoint": "https://os.example.com/oauth/token",
                  "registration_endpoint": "https://os.example.com/oauth/register",
                  "revocation_endpoint": "https://os.example.com/oauth/revoke"
                }
                """#.utf8)
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, body)
            case "/oauth/register":
                let body = Data(#"{"client_id":"cli_abort"}"#.utf8)
                return (HTTPURLResponse(url: req.url!, statusCode: 201, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, body)
            case "/oauth/token":
                let body = Data(#"{"access_token":"os_abandoned_tok","token_type":"Bearer","scope":"profile:read inbox:drop"}"#.utf8)
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, body)
            case "/api/me":
                return (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            case "/oauth/revoke":
                var bodyStr = ""
                if let stream = req.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var buf = [UInt8](repeating: 0, count: 1024)
                    let n = stream.read(&buf, maxLength: buf.count)
                    bodyStr = String(bytes: buf.prefix(max(0, n)), encoding: .utf8) ?? ""
                } else if let data = req.httpBody {
                    bodyStr = String(data: data, encoding: .utf8) ?? ""
                }
                revokedBody.set(bodyStr)
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"ok":true}"#.utf8))
            default:
                return (HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
        }

        do {
            _ = try await client.signIn(rawBaseURL: "https://os.example.com", clientName: "OS Drop Test") { authURL in
                guard let comps = URLComponents(url: authURL, resolvingAgainstBaseURL: false),
                      let redirectRaw = comps.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
                      let state = comps.queryItems?.first(where: { $0.name == "state" })?.value,
                      var strayComps = URLComponents(string: redirectRaw),
                      var cbComps = URLComponents(string: redirectRaw) else {
                    return false
                }
                // First send a forged/stray denial callback with wrong state -> listener returns 400 and keeps waiting!
                strayComps.queryItems = [
                    URLQueryItem(name: "error", value: "access_denied"),
                    URLQueryItem(name: "state", value: "wrong-state"),
                ]
                cbComps.queryItems = [
                    URLQueryItem(name: "code", value: "auth_code_123"),
                    URLQueryItem(name: "state", value: state),
                    URLQueryItem(name: "iss", value: "https://os.example.com"),
                ]
                guard let strayURL = strayComps.url, let cbURL = cbComps.url else { return false }
                Task.detached {
                    if let (_, resp) = try? await loadLoopbackCallback(strayURL),
                       let http = resp as? HTTPURLResponse {
                        XCTAssertEqual(http.statusCode, 400)
                    }
                    _ = try? await loadLoopbackCallback(cbURL)
                }
                return true
            }
            XCTFail("Expected signIn to fail when /api/me returns 500")
        } catch OAuthClientError.accountFetchFailed(let msg) {
            XCTAssertTrue(msg.contains("500"), "Expected HTTP 500 error, got \(msg)")
        }

        XCTAssertEqual(revokedBody.get(), "token=os_abandoned_tok&client_id=cli_abort")

        // Partial-scope issuance (missing inbox:drop) triggers automatic revocation and throws missingDropPermission.
        let partialRevokeBody = CapturedString()
        FlowURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            switch path {
            case "/.well-known/oauth-authorization-server":
                let body = Data(#"{"issuer":"https://os.example.com","authorization_endpoint":"https://os.example.com/oauth/authorize","token_endpoint":"https://os.example.com/oauth/token","registration_endpoint":"https://os.example.com/oauth/register","revocation_endpoint":"https://os.example.com/oauth/revoke"}"#.utf8)
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, body)
            case "/oauth/register":
                return (HTTPURLResponse(url: req.url!, statusCode: 201, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"client_id":"cli_partial"}"#.utf8))
            case "/oauth/token":
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"access_token":"os_partial_tok","token_type":"Bearer","scope":"profile:read"}"#.utf8))
            case "/oauth/revoke":
                var bodyStr = ""
                if let stream = req.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var buf = [UInt8](repeating: 0, count: 1024)
                    let n = stream.read(&buf, maxLength: buf.count)
                    bodyStr = String(bytes: buf.prefix(max(0, n)), encoding: .utf8) ?? ""
                } else if let data = req.httpBody {
                    bodyStr = String(data: data, encoding: .utf8) ?? ""
                }
                partialRevokeBody.set(bodyStr)
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"ok":true}"#.utf8))
            default:
                return (HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        do {
            _ = try await client.signIn(rawBaseURL: "https://os.example.com", clientName: "OS Drop Partial") { authURL in
                guard let comps = URLComponents(url: authURL, resolvingAgainstBaseURL: false),
                      let redirectRaw = comps.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
                      let state = comps.queryItems?.first(where: { $0.name == "state" })?.value,
                      var cbComps = URLComponents(string: redirectRaw) else { return false }
                cbComps.queryItems = [URLQueryItem(name: "code", value: "code_partial"), URLQueryItem(name: "state", value: state)]
                guard let cbURL = cbComps.url else { return false }
                Task.detached { _ = try? await loadLoopbackCallback(cbURL) }
                return true
            }
            XCTFail("Expected missingDropPermission")
        } catch OAuthClientError.missingDropPermission {
            // expected
        }
        XCTAssertEqual(partialRevokeBody.get(), "token=os_partial_tok&client_id=cli_partial")

        // Genuinely cancelling signIn mid-/api/me STILL revokes the minted token exactly once.
        final class AtomicCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            func get() -> Int { lock.withLock { value } }
        }
        let cancelledRevokeBody = CapturedString()
        let cancelledRevokeCount = AtomicCounter()
        let meReached = AsyncSignal()
        let releaseMe = AsyncSignal()
        FlowURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            switch path {
            case "/.well-known/oauth-authorization-server":
                let body = Data(#"{"issuer":"https://os.example.com","authorization_endpoint":"https://os.example.com/oauth/authorize","token_endpoint":"https://os.example.com/oauth/token","registration_endpoint":"https://os.example.com/oauth/register","revocation_endpoint":"https://os.example.com/oauth/revoke"}"#.utf8)
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, body)
            case "/oauth/register":
                return (HTTPURLResponse(url: req.url!, statusCode: 201, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"client_id":"cli_cancel"}"#.utf8))
            case "/oauth/token":
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"access_token":"os_cancelled_tok","token_type":"Bearer","scope":"profile:read inbox:drop"}"#.utf8))
            case "/api/me":
                meReached.signal()
                releaseMe.waitSync(timeout: 5)
                let me = Data(#"{"user":{"name":"Aaron","email":"a@example.com"},"workspace":{"name":"Home"},"drops":{"endpoint":"https://os.example.com/api/drops"}}"#.utf8)
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, me)
            case "/oauth/revoke":
                cancelledRevokeCount.increment()
                var bodyStr = ""
                if let stream = req.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var buf = [UInt8](repeating: 0, count: 1024)
                    let n = stream.read(&buf, maxLength: buf.count)
                    bodyStr = String(bytes: buf.prefix(max(0, n)), encoding: .utf8) ?? ""
                } else if let data = req.httpBody {
                    bodyStr = String(data: data, encoding: .utf8) ?? ""
                }
                cancelledRevokeBody.set(bodyStr)
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"ok":true}"#.utf8))
            default:
                return (HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        let cancelledTask = Task {
            try await client.signIn(rawBaseURL: "https://os.example.com", clientName: "OS Drop Cancel") { authURL in
                guard let comps = URLComponents(url: authURL, resolvingAgainstBaseURL: false),
                      let redirectRaw = comps.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
                      let state = comps.queryItems?.first(where: { $0.name == "state" })?.value,
                      var cbComps = URLComponents(string: redirectRaw) else {
                    return false
                }
                cbComps.queryItems = [
                    URLQueryItem(name: "code", value: "auth_code_cancel"),
                    URLQueryItem(name: "state", value: state),
                ]
                guard let cbURL = cbComps.url else { return false }
                Task.detached { _ = try? await loadLoopbackCallback(cbURL) }
                return true
            }
        }
        let waited = await meReached.waitAsync(timeout: 5)
        XCTAssertTrue(waited)
        cancelledTask.cancel()
        releaseMe.signal()
        do {
            _ = try await cancelledTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // expected
        }
        XCTAssertEqual(cancelledRevokeBody.get(), "token=os_cancelled_tok&client_id=cli_cancel")
        XCTAssertEqual(cancelledRevokeCount.get(), 1)

        // RFC 9207 §2.4: when discovery advertises authorization_response_iss_parameter_supported=true,
        // missing iss on callback is rejected, and matching normalized iss succeeds.
        FlowURLProtocol.handler = { req in
            switch req.url?.path ?? "" {
            case "/.well-known/oauth-authorization-server":
                let body = Data(#"{"issuer":"https://os.example.com","authorization_endpoint":"https://os.example.com/oauth/authorize","token_endpoint":"https://os.example.com/oauth/token","registration_endpoint":"https://os.example.com/oauth/register","revocation_endpoint":"https://os.example.com/oauth/revoke","authorization_response_iss_parameter_supported":true}"#.utf8)
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, body)
            case "/oauth/register":
                return (HTTPURLResponse(url: req.url!, statusCode: 201, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"client_id":"cli_iss"}"#.utf8))
            case "/oauth/token":
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"access_token":"os_iss_tok","token_type":"Bearer","scope":"profile:read inbox:drop"}"#.utf8))
            case "/api/me":
                let me = Data(#"{"user":{"name":"Aaron","email":"a@example.com"},"workspace":{"name":"Home"},"drops":{"endpoint":"https://os.example.com/api/drops"}}"#.utf8)
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, me)
            default:
                return (HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        do {
            _ = try await client.signIn(rawBaseURL: "https://os.example.com", clientName: "OS Drop") { authURL in
                guard let comps = URLComponents(url: authURL, resolvingAgainstBaseURL: false),
                      let redirectRaw = comps.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
                      let state = comps.queryItems?.first(where: { $0.name == "state" })?.value,
                      var cbComps = URLComponents(string: redirectRaw) else {
                    return false
                }
                cbComps.queryItems = [
                    URLQueryItem(name: "code", value: "auth_code_no_iss"),
                    URLQueryItem(name: "state", value: state),
                ]
                guard let cbURL = cbComps.url else { return false }
                Task.detached { _ = try? await loadLoopbackCallback(cbURL) }
                return true
            }
            XCTFail("Expected missing iss rejection when server advertises iss support")
        } catch let OAuthClientError.discoveryFailed(reason) {
            XCTAssertEqual(reason, "Missing issuer in authorization callback")
        }

        let issResult = try await client.signIn(rawBaseURL: "https://os.example.com", clientName: "OS Drop") { authURL in
            guard let comps = URLComponents(url: authURL, resolvingAgainstBaseURL: false),
                  let redirectRaw = comps.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
                  let state = comps.queryItems?.first(where: { $0.name == "state" })?.value,
                  var cbComps = URLComponents(string: redirectRaw) else {
                return false
            }
            cbComps.queryItems = [
                URLQueryItem(name: "code", value: "auth_code_with_iss"),
                URLQueryItem(name: "state", value: state),
                URLQueryItem(name: "iss", value: "HTTPS://OS.EXAMPLE.COM:443"),
            ]
            guard let cbURL = cbComps.url else { return false }
            Task.detached { _ = try? await loadLoopbackCallback(cbURL) }
            return true
        }
        XCTAssertEqual(issResult.accessToken, "os_iss_tok")
    }

    func testUploadDistinguishesScopeLossFromFileRejections() async throws {
        final class UploadStubProtocol: URLProtocol, @unchecked Sendable {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                if request.url?.lastPathComponent == "receipts" {
                    let response = HTTPURLResponse(url: request.url!, statusCode: 415, httpVersion: nil, headerFields: nil)!
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    let body = #"{"error":"unsupported_media_type","message":"This destination does not accept this type of file."}"#
                    client?.urlProtocol(self, didLoad: Data(body.utf8))
                    client?.urlProtocolDidFinishLoading(self)
                    return
                }
                let resp = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 403,
                    httpVersion: nil,
                    headerFields: [
                        "Content-Type": "application/json",
                        "WWW-Authenticate": #"Bearer realm="laravel-os", error="insufficient_scope", scope="inbox:drop""#,
                    ]
                )!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(#"{"error":"insufficient_scope"}"#.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("osdrop-403-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("drop.txt")
        try Data("hello".utf8).write(to: file)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [UploadStubProtocol.self]
        let uploader = DropUploader(configuration: cfg)

        do {
            _ = try await uploader.uploadFile(
                at: file,
                endpointRaw: "https://os.example.com/api/drops",
                auth: .bearer("os_narrowed"),
                routeHeader: nil,
                onProgress: { _ in }
            )
            XCTFail("Expected DropUploadError.insufficientScope")
        } catch DropUploadError.insufficientScope {
            // expected
        }
        do {
            _ = try await uploader.uploadFile(
                at: file, endpointRaw: "https://os.example.com/api/drops/receipts",
                auth: .bearer("valid"), routeHeader: nil, onProgress: { _ in }
            )
            XCTFail("Expected file type rejection")
        } catch let DropUploadError.httpFailure(status, detail) {
            XCTAssertEqual(status, 415)
            XCTAssertEqual(detail, "This destination does not accept this type of file.")
        }
    }
}

private final class AsyncSignal: @unchecked Sendable {
    private let lock = NSLock()
    private let sem = DispatchSemaphore(value: 0)
    private var signaled = false
    private var continuations: [CheckedContinuation<Bool, Never>] = []

    func signal() {
        lock.lock()
        let wasSignaled = signaled
        signaled = true
        let pending = continuations
        continuations.removeAll()
        lock.unlock()
        if !wasSignaled {
            sem.signal()
        }
        for cont in pending {
            cont.resume(returning: true)
        }
    }

    func waitSync(timeout: TimeInterval) {
        _ = sem.wait(timeout: .now() + timeout)
    }

    func waitAsync(timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { cont in
            lock.lock()
            if signaled {
                lock.unlock()
                cont.resume(returning: true)
                return
            }
            continuations.append(cont)
            lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                if self.signaled {
                    self.lock.unlock()
                    return
                }
                let pending = self.continuations
                self.continuations.removeAll()
                self.lock.unlock()
                for c in pending {
                    c.resume(returning: false)
                }
            }
        }
    }
}
