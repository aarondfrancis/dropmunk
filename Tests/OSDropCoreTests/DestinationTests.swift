import Foundation
import XCTest
@testable import OSDropCore

final class DestinationTests: XCTestCase {
    private let base = URL(string: "https://home.example.com")!
    private let inbox = "https://home.example.com/api/drops"
    private let receipts = "https://home.example.com/api/drops/receipts"

    private func sample() throws -> OSAccountSnapshot {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "homeos-destinations", withExtension: "json"))
        return try OAuthClient.decodeAccount(Data(contentsOf: url), baseURL: base)
    }

    private func profile(_ targets: [OAuthDropDestination], userID: String = "42") -> OSAccountSnapshot {
        OSAccountSnapshot(
            userName: "Alex", userEmail: "alex@example.com", workspaceName: "HomeOS",
            destinations: targets, defaultDestinationID: targets.first?.id ?? "", userID: userID
        )
    }

    private func result(_ profile: OSAccountSnapshot, token: String = "test-token") -> OAuthSignInResult {
        OAuthSignInResult(
            baseURL: base.absoluteString, accessToken: token, clientID: "registration",
            revocationEndpoint: base.absoluteString + "/oauth/revoke", account: profile
        )
    }

    @MainActor
    private func fixture(
        _ initial: [String: String] = [:], secrets: SecretStore = InMemorySecretStore()
    ) throws -> (DropPreferences, UserDefaults, URL) {
        let suite = "DropmunkTests-\(UUID())"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        for (key, value) in initial { defaults.set(value, forKey: "osdrop." + key) }
        return (DropPreferences(defaults: defaults, keychain: secrets, historyDirectory: dir), defaults, dir)
    }

    func testHomeOSContractAndLegacyInbox() throws {
        let account = try sample()
        XCTAssertEqual(account.workspaceName, "HomeOS")
        XCTAssertEqual(account.userID, "42")
        XCTAssertEqual(account.defaultDestinationID, "inbox")
        XCTAssertEqual(account.destinations, [
            .inbox(inbox, maxBytes: 104_857_600),
            .init(id: "receipts", name: "Receipts", endpoint: receipts, maxBytes: 10_485_760)
        ])
        let old = Data(#"{"user":{"id":"42"},"drops":{"endpoint":"https://home.example.com/api/drops","max_bytes":13}}"#.utf8)
        let legacy = try OAuthClient.decodeAccount(old, baseURL: base)
        XCTAssertEqual(legacy.userID, account.userID)
        XCTAssertEqual(legacy.destinations, [.inbox(inbox, maxBytes: 13)])
        let partial = Data(#"{"drops":{"destinations":[{"id":"receipts","name":"Receipts","endpoint":"https://home.example.com/api/drops/receipts"}]}}"#.utf8)
        let limited = try OAuthClient.decodeAccount(partial, baseURL: base)
        XCTAssertEqual(limited.defaultDestinationID, "receipts")
        XCTAssertEqual(limited.destinations.map(\.id), ["receipts"])
        XCTAssertNil(limited.destinations[0].maxBytes)
    }

    func testExplicitEmptyOrMalformedListNeverFallsBackToLegacyInbox() throws {
        let valid: [String: Any] = ["id": "inbox", "name": "Inbox", "endpoint": inbox]
        let malformed: [Any] = [
            NSNull(), "bogus", [], [valid, valid], [valid, ["id": "two", "name": "Two", "endpoint": inbox]],
            [["id": "other", "name": "Wrong", "endpoint": receipts]],
            [valid, ["id": "receipts", "name": "Missing URL"]]
        ]
        for list in malformed {
            let data = try JSONSerialization.data(withJSONObject: ["drops": ["endpoint": inbox, "destinations": list]])
            XCTAssertThrowsError(try OAuthClient.decodeAccount(data, baseURL: base))
        }
        let empty = Data(#"{"drops":{"destinations":[]}}"#.utf8)
        XCTAssertThrowsError(try OAuthClient.decodeAccount(empty, baseURL: base)) { error in
            guard case OAuthClientError.missingDropPermission = error else { return XCTFail("\(error)") }
        }
        let badDefault = try JSONSerialization.data(withJSONObject: [
            "drops": ["destinations": [valid], "default_destination_id": "missing"]
        ])
        XCTAssertThrowsError(try OAuthClient.decodeAccount(badDefault, baseURL: base))
    }

    func testDestinationListRejectsBadLabelsLimitsAndForeignOrigins() {
        func valid(_ id: String = "inbox", name: String = "Inbox", endpoint: String? = nil, limit: Int64? = nil) -> Bool {
            profile([.init(id: id, name: name, endpoint: endpoint ?? inbox, maxBytes: limit)]).isValid(for: base)
        }
        XCTAssertTrue(valid("finance.receipts-2_v1", name: "Reçus", limit: 1))
        XCTAssertTrue(valid(name: "👩‍💻 Work"))
        XCTAssertTrue(valid(name: String(repeating: "👋", count: 64)))
        for id in ["", "xx/yy", "Receipts", "bad id", String(repeating: "a", count: 65)] {
            XCTAssertFalse(valid(id))
        }
        for name in ["", " leading", "trailing ", "a\nb", "a\u{7f}b", "a\u{2028}b", "a\u{2029}b",
                     String(repeating: "A", count: 65), String(repeating: "👩‍💻", count: 22)] {
            XCTAssertFalse(valid(name: name))
        }
        for endpoint in ["/relative", "https://other.example.com/api/drops", "http://home.example.com/drops",
                         "https://home.example.com:1234/drops", "https://user@home.example.com/drops",
                         inbox + "?token=hidden", inbox + "#id", inbox + " "] {
            XCTAssertFalse(valid(endpoint: endpoint), endpoint)
        }
        XCTAssertFalse(valid(limit: -1))
        XCTAssertFalse(valid(limit: 0))
        let tooMany = (0...32).map { OAuthDropDestination(id: "item\($0)", name: "Item \($0)", endpoint: inbox + "/\($0)") }
        XCTAssertFalse(profile(tooMany).isValid(for: base))
    }

    @MainActor
    func testUpdateLaunchLeavesLegacyWebhookUsableOnRollback() throws {
        let store = InMemorySecretStore()
        let (_, defaults, dir) = try fixture()
        defaults.removeObject(forKey: "osdrop.destinations.v1")
        defaults.set(AuthMode.customWebhook.rawValue, forKey: "osdrop.authMode")
        defaults.set(inbox, forKey: "osdrop.endpointURL")
        try store.saveSecret("original", account: "webhook-signing-key")
        let record = DropRecord(
            filename: "a.txt", byteSize: 5, fileExtension: "txt", routeLabel: "Auto",
            status: .uploading, endpointURL: inbox, authMode: .customWebhook
        )
        let journal = try JSONEncoder().encode([record])
        defaults.set(journal, forKey: "osdrop.recentDrops")
        let duringLaunch = DropPreferences(
            defaults: defaults, keychain: store, historyDirectory: dir, deferMigration: true
        )
        XCTAssertEqual(duringLaunch.recentDrops.first?.status, .failed)
        XCTAssertNil(duringLaunch.recentDrops.first?.endpointURL)
        XCTAssertEqual(defaults.data(forKey: "osdrop.recentDrops"), journal)
        XCTAssertNil(try DropHistory(directory: dir).read())
        XCTAssertEqual(duringLaunch.makeQueuedDropJob(for: dir)?.auth, .hmacSecret("original"))
        XCTAssertEqual(defaults.string(forKey: "osdrop.endpointURL"), inbox)
        XCTAssertEqual(try store.readSecret(account: "webhook-signing-key"), "original")
        XCTAssertNil(defaults.object(forKey: "osdrop.destinations.v1"))

        // Simulate editing the webhook in the restored app, then upgrading again.
        defaults.set(receipts, forKey: "osdrop.endpointURL")
        try store.saveSecret("changed", account: "webhook-signing-key")
        let normalLaunch = DropPreferences(defaults: defaults, keychain: store, historyDirectory: dir)
        let job = try XCTUnwrap(normalLaunch.makeQueuedDropJob(for: dir))
        XCTAssertEqual(job.endpointURL, receipts)
        XCTAssertEqual(job.auth, .hmacSecret("changed"))
        XCTAssertNil(defaults.string(forKey: "osdrop.endpointURL"))
        XCTAssertNil(try store.readSecret(account: "webhook-signing-key"))
    }

    @MainActor
    func testMigratesBothConnectionsAndOriginalDefaultOnlyOnce() throws {
        // The pre-catalog app only supported these two modes.
        for mode in [AuthMode.laravelOS, .customWebhook] {
            let store = InMemorySecretStore()
            try store.saveSecret("old-token", account: "oauth-access-token")
            try store.saveSecret("old-key", account: "webhook-signing-key")
            let (prefs, defaults, dir) = try fixture([
                "authMode": mode.rawValue, "osBaseURL": base.absoluteString, "userID": "42",
                "accountEmail": "alex@example.com", "workspaceName": "HomeOS", "oauthClientID": "abc",
                "oauthRevocationEndpoint": base.absoluteString + "/oauth/revoke",
                "discoveredDropsEndpoint": inbox, "endpointURL": "https://hooks.example.com/private-path",
                "route": "receipts"
            ], secrets: store)
            XCTAssertNil(defaults.object(forKey: "osdrop.endpointURL"))
            XCTAssertNil(try store.readSecret(account: "webhook-signing-key"))
            let metadata = try XCTUnwrap(defaults.data(forKey: "osdrop.destinations.v1"))
            XCTAssertNil(metadata.range(of: Data("private-path".utf8)))
            let targets = prefs.destinations
            XCTAssertEqual(targets.map(\.name), ["Inbox", "Receipts"])
            XCTAssertEqual(prefs.defaultDestination?.authMode, mode)
            XCTAssertEqual(prefs.oauthConnections.first?.clientID, "abc")
            XCTAssertEqual(prefs.oauthConnections.first?.profile.userID, "42")
            let account = try XCTUnwrap(targets.first)
            let hook = try XCTUnwrap(targets.last)
            let job1 = try XCTUnwrap(prefs.makeQueuedDropJob(for: dir, to: account.id))
            let job2 = try XCTUnwrap(prefs.makeQueuedDropJob(for: dir, to: hook.id))
            XCTAssertEqual(job1.auth, .bearer("old-token"))
            XCTAssertEqual(job2.auth, .hmacSecret("old-key"))
            XCTAssertEqual(job2.routeHeader, "receipts")
            XCTAssertNil(job1.routeHeader)
            try prefs.setDefaultDestination(hook.id)
            try prefs.signOut(account.id.connectionID)
            let restored = DropPreferences(defaults: defaults, keychain: store, historyDirectory: dir)
            XCTAssertEqual(restored.destinations.map(\.id), [hook.id])
            XCTAssertEqual(restored.defaultDestinationID, hook.id)
            XCTAssertTrue(restored.canStart(job2))
            XCTAssertNil(try store.readSecret(account: "oauth-access-token"))
        }
    }

    @MainActor
    func testLockedLegacyKeychainCanRecoverWithoutUnsignedWindowOrPlaintextCatalog() throws {
        final class LockedStore: SecretStore, @unchecked Sendable {
            let secrets = InMemorySecretStore()
            private let lock = NSLock()
            private var locked = true
            func unlock() { lock.withLock { locked = false } }
            func readSecret(account: String) throws -> String? {
                if account == "webhook-signing-key", lock.withLock({ locked }) {
                    throw KeychainError.unexpectedStatus(-25308)
                }
                return try secrets.readSecret(account: account)
            }
            func saveSecret(_ secret: String, account: String) throws {
                try secrets.saveSecret(secret, account: account)
            }
            func deleteSecret(account: String) throws { try secrets.deleteSecret(account: account) }
        }

        let store = LockedStore()
        let endpoint = "https://example.com/hooks/private-event"
        try store.secrets.saveSecret("locked-secret", account: "webhook-signing-key")
        let (prefs, defaults, dir) = try fixture([
            "authMode": AuthMode.customWebhook.rawValue, "endpointURL": endpoint
        ], secrets: store)
        let hook = try XCTUnwrap(prefs.webhookConnections.first)
        XCTAssertFalse(prefs.isConfigured)
        XCTAssertNotNil(prefs.credentialError(for: hook.id))
        XCTAssertThrowsError(try prefs.acceptDrops([.png(Data([1]))]))
        XCTAssertEqual(defaults.string(forKey: "osdrop.endpointURL"), endpoint)
        let metadata = try XCTUnwrap(defaults.data(forKey: "osdrop.destinations.v1"))
        XCTAssertNil(metadata.range(of: Data("private-event".utf8)))

        try prefs.saveOAuthConnection(result(sample()))
        let accountID = try XCTUnwrap(prefs.oauthConnections.first?.preferredID)
        XCTAssertNotNil(prefs.makeQueuedDropJob(for: dir, to: accountID))
        XCTAssertFalse(prefs.isConfigured)
        store.unlock()
        prefs.reloadCredentials(for: hook.id)
        XCTAssertNil(prefs.credentialError(for: hook.id))
        XCTAssertEqual(prefs.makeQueuedDropJob(for: dir)?.auth, .hmacSecret("locked-secret"))
        XCTAssertNil(defaults.string(forKey: "osdrop.endpointURL"))
        XCTAssertNil(try store.readSecret(account: "webhook-signing-key"))
        let restored = DropPreferences(defaults: defaults, keychain: store, historyDirectory: dir)
        XCTAssertEqual(restored.defaultDestinationID, hook.destinationID)
        XCTAssertEqual(restored.makeQueuedDropJob(for: dir)?.auth, .hmacSecret("locked-secret"))
    }

    @MainActor
    func testMigratingLegacyWebhookJournalRedactsTheURLWithoutLosingRetry() throws {
        let endpoint = "https://example.com/hooks/secret-url?auth=hidden"
        let store = InMemorySecretStore()
        try store.saveSecret("legacy-signature", account: "webhook-signing-key")
        let (_, defaults, dir) = try fixture([
            "authMode": AuthMode.customWebhook.rawValue, "endpointURL": endpoint
        ], secrets: store)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("file.txt")
        let journal = dir.appendingPathComponent("drops.json")
        try Data([6]).write(to: file)
        let old = DropRecord(
            filename: file.lastPathComponent, byteSize: 1, fileExtension: "txt", routeLabel: "Auto",
            status: .failed, sourcePath: file.path, endpointURL: endpoint, authMode: .customWebhook
        )
        try JSONEncoder().encode([old]).write(to: journal)
        let restored = DropPreferences(defaults: defaults, keychain: store, historyDirectory: dir)
        let record = try XCTUnwrap(restored.recentDrops.first)
        XCTAssertNil(record.endpointURL)
        XCTAssertNotNil(record.endpointFingerprint)
        XCTAssertNil(try Data(contentsOf: journal).range(of: Data("secret-url".utf8)))
        let job = try restored.acceptRetry(record)
        XCTAssertEqual(job.endpointURL, endpoint)
        XCTAssertEqual(job.auth, .hmacSecret("legacy-signature"))
        XCTAssertEqual(restored.recentDrops.first?.destinationID, job.destinationID)
    }

    @MainActor
    func testMigratedInboxGrantCannotExpandFromProfileWithoutNewAuthorization() throws {
        let store = InMemorySecretStore()
        try store.saveSecret("legacy", account: "oauth-access-token")
        let (prefs, defaults, _) = try fixture([
            "osBaseURL": base.absoluteString, "userID": "42", "accountEmail": "alex@example.com",
            "workspaceName": "HomeOS", "discoveredDropsEndpoint": inbox
        ], secrets: store)
        let account = try XCTUnwrap(prefs.oauthConnections.first)
        XCTAssertEqual(account.dropScope, .inbox)
        try prefs.updateDestinations(sample(), for: account.id, token: "legacy")
        let restored = DropPreferences(defaults: defaults, keychain: store)
        XCTAssertEqual(restored.destinations.map(\.name), ["Inbox"])
        XCTAssertThrowsError(try restored.updateDestinations(
            profile([.init(id: "receipts", name: "Receipts", endpoint: receipts)]), for: account.id, token: "legacy"
        ))
        try restored.saveOAuthConnection(result(sample(), token: "new"), replacing: account.id)
        XCTAssertEqual(restored.destinations.map(\.name), ["Inbox", "Receipts"])
        XCTAssertEqual(restored.defaultDestinationID, account.preferredID)
    }

    @MainActor
    func testOptionTargetNeverChangesDefaultAndRetryStaysPinnedAcrossRestart() throws {
        let secrets = InMemorySecretStore()
        let (prefs, defaults, dir) = try fixture(secrets: secrets)
        let connection = try prefs.saveOAuthConnection(result(sample()))
        let hook = try prefs.saveWebhook(name: "Archive", endpoint: "https://other.example.com/put", signingKey: "key")
        let inboxID = DropDestinationID(connectionID: connection, destinationID: "inbox")
        let receiptsID = DropDestinationID(connectionID: connection, destinationID: "receipts")
        let hookID = try XCTUnwrap(prefs.webhookConnections.first?.destinationID)
        XCTAssertEqual(hookID.connectionID, hook)
        let jobs = try prefs.acceptDrops([.png(Data([1])), .png(Data([2]))], to: receiptsID)
        XCTAssertEqual(prefs.defaultDestinationID, inboxID)
        XCTAssertEqual(jobs.map(\.endpointURL), [receipts, receipts])
        XCTAssertTrue(jobs.allSatisfy { $0.routeHeader == nil && $0.auth == .bearer("test-token") })
        XCTAssertEqual(jobs.first?.maxBytes, 10_485_760)
        try prefs.setDefaultDestination(hookID)
        XCTAssertTrue(prefs.canStart(jobs[0]))
        let regular = try XCTUnwrap(prefs.acceptDrops([.png(Data([3]))]).first)
        XCTAssertEqual(regular.auth, .hmacSecret("key"))
        let restored = DropPreferences(defaults: defaults, keychain: secrets, historyDirectory: dir)
        XCTAssertEqual(restored.defaultDestinationID, hookID)
        let record = try XCTUnwrap(restored.recentDrops.first { $0.id == jobs[0].id })
        XCTAssertEqual(record.routeLabel, "Receipts")
        XCTAssertEqual(record.sourceLabel, "HomeOS")
        XCTAssertEqual(try restored.acceptRetry(record), jobs[0])
        try restored.removeWebhook(hook)
        XCTAssertNil(restored.defaultDestinationID)
        XCTAssertThrowsError(try restored.acceptDrops([.png(Data([4]))]))
        XCTAssertFalse(restored.canStart(regular))
        XCTAssertTrue(restored.canStart(jobs[0]))
    }

    @MainActor
    func testLegacyIdentityCanGainIDsAndRenameWithoutLosingDrops() throws {
        let store = InMemorySecretStore()
        try store.saveSecret("old", account: "oauth-access-token")
        let (prefs, defaults, dir) = try fixture([
            "osBaseURL": base.absoluteString, "accountEmail": "alex@example.com",
            "workspaceName": "Home", "discoveredDropsEndpoint": inbox
        ], secrets: store)
        let target = try XCTUnwrap(prefs.defaultDestinationID)
        let id = target.connectionID
        let job = try XCTUnwrap(prefs.acceptDrops([.png(Data([1]))]).first)
        prefs.markInFlightDropsInterrupted()
        let failed = try XCTUnwrap(prefs.recentDrops.first)
        func snapshot(_ user: String?, _ workspace: String?, _ name: String, email: String = "alex@example.com") -> OSAccountSnapshot {
            OSAccountSnapshot(userName: "Alex", userEmail: email, workspaceName: name,
                              dropsEndpoint: inbox, userID: user, workspaceID: workspace)
        }
        let upgraded = snapshot("42", nil, "HomeOS")
        XCTAssertThrowsError(try prefs.saveOAuthConnection(result(upgraded)))
        XCTAssertThrowsError(try prefs.updateDestinations(
            snapshot("42", nil, "Home", email: "other@example.com"), for: id, token: "old"
        ))
        try prefs.updateDestinations(upgraded, for: id, token: "old")
        try prefs.updateDestinations(snapshot("42", nil, "Renamed"), for: id, token: "old")
        XCTAssertTrue(prefs.canStart(job))
        XCTAssertEqual(prefs.defaultDestinationID, target)
        let withWorkspace = snapshot("42", "home", "New name")
        try prefs.saveOAuthConnection(result(withWorkspace, token: "new"), replacing: id)
        XCTAssertFalse(prefs.canStart(job))
        let restored = DropPreferences(defaults: defaults, keychain: store, historyDirectory: dir)
        XCTAssertEqual(restored.defaultDestinationID, target)
        for other in [upgraded, snapshot(nil, "home", "New name"), snapshot("99", "home", "New name"),
                      snapshot("42", "other", "New name")] {
            XCTAssertThrowsError(try restored.saveOAuthConnection(result(other), replacing: id))
            XCTAssertThrowsError(try restored.updateDestinations(other, for: id, token: "new"))
        }
        XCTAssertEqual(try restored.acceptRetry(failed).auth, .bearer("new"))
        XCTAssertEqual(restored.recentDrops.first?.account?.userID, "42")
        XCTAssertEqual(restored.recentDrops.first?.account?.workspaceID, "home")
    }

    @MainActor
    func testSecondAccountCannotInheritFirstAccountsTokensOrFailedJobs() throws {
        let (prefs, _, _) = try fixture()
        let original = try sample()
        let first = try prefs.saveOAuthConnection(result(original))
        let other = profile(original.destinations, userID: "88")
        let second = try prefs.saveOAuthConnection(result(other, token: "second"))
        XCTAssertThrowsError(try prefs.saveOAuthConnection(result(other, token: "mistake"), replacing: first))
        XCTAssertThrowsError(try prefs.saveOAuthConnection(result(original)))
        let firstReceipt = DropDestinationID(connectionID: first, destinationID: "receipts")
        let secondReceipt = DropDestinationID(connectionID: second, destinationID: "receipts")
        let job = try XCTUnwrap(prefs.acceptDrops([.png(Data([42]))], to: firstReceipt).first)
        let otherJob = try XCTUnwrap(prefs.acceptDrops([.png(Data([12]))], to: secondReceipt).first)
        XCTAssertNotEqual(job.hostLabel, otherJob.hostLabel)
        XCTAssertEqual(job.auth, .bearer("test-token"))
        XCTAssertEqual(otherJob.auth, .bearer("second"))
        XCTAssertEqual(job.endpointURL, otherJob.endpointURL)
        prefs.markInFlightDropsInterrupted()
        let failed = try XCTUnwrap(prefs.recentDrops.first { $0.id == job.id })
        try prefs.setDefaultDestination(secondReceipt)
        try prefs.saveOAuthConnection(result(original, token: "replacement"), replacing: first)
        XCTAssertFalse(prefs.canStart(job))
        XCTAssertTrue(prefs.canStart(otherJob))
        XCTAssertThrowsError(try prefs.updateDestinations(original, for: first, token: "test-token"))
        XCTAssertThrowsError(try prefs.updateDestinations(other, for: first, token: "replacement"))
        XCTAssertEqual(try prefs.acceptRetry(failed).auth, .bearer("replacement"))
        prefs.markInFlightDropsInterrupted()
        try prefs.signOut(first)
        XCTAssertEqual(prefs.defaultDestinationID, secondReceipt)
        XCTAssertTrue(prefs.canStart(otherJob))
        XCTAssertThrowsError(try prefs.acceptRetry(failed))
        XCTAssertThrowsError(try prefs.acceptDrops([.png(Data([1]))], to: firstReceipt))
    }

    @MainActor
    func testRefreshRespectsChosenDefaultAndChecksCurrentSizeLimitAndEndpoint() throws {
        let (prefs, _, _) = try fixture()
        let connection = try prefs.saveOAuthConnection(result(sample()))
        let target = DropDestinationID(connectionID: connection, destinationID: "receipts")
        try prefs.setDefaultDestination(target)
        let original = try XCTUnwrap(prefs.acceptDrops([.png(Data([1]))]).first)
        try prefs.validatePreparedUpload(original, byteCount: 10_485_760)
        XCTAssertThrowsError(try prefs.validatePreparedUpload(original, byteCount: 10_485_761))
        let renamed = OAuthDropDestination(id: "receipts", name: "Finance", endpoint: receipts, maxBytes: 300)
        try prefs.updateDestinations(profile([.inbox(inbox), renamed]), for: connection, token: "test-token")
        XCTAssertEqual(prefs.defaultDestinationID, target)
        XCTAssertEqual(prefs.activeDestinationLabel, "Finance")
        XCTAssertTrue(prefs.canStart(original))
        XCTAssertThrowsError(try prefs.validatePreparedUpload(original, byteCount: 301))
        let moved = OAuthDropDestination(id: "receipts", name: "Finance", endpoint: receipts + "/different")
        try prefs.updateDestinations(profile([moved, .inbox(inbox)]), for: connection, token: "test-token")
        XCTAssertNil(prefs.defaultDestinationID)
        XCTAssertFalse(prefs.canStart(original))
        prefs.markInFlightDropsInterrupted()
        XCTAssertThrowsError(try prefs.acceptRetry(XCTUnwrap(prefs.recentDrops.first)))
        try prefs.setDefaultDestination(target)
        try prefs.updateDestinations(profile([.inbox(inbox)]), for: connection, token: "test-token")
        XCTAssertNil(prefs.defaultDestinationID)
        XCTAssertThrowsError(try prefs.setDefaultDestination(target))
        XCTAssertThrowsError(try prefs.clearDestinations(for: connection, token: "stale"))
        XCTAssertEqual(prefs.destinations.count, 1)
        try prefs.clearDestinations(for: connection, token: "test-token")
        XCTAssertTrue(prefs.destinations.isEmpty)
        XCTAssertEqual(prefs.oauthConnections.count, 1)
        try prefs.updateDestinations(sample(), for: connection, token: "test-token")
        XCTAssertEqual(prefs.destinations.count, 2)
        XCTAssertNil(prefs.defaultDestinationID)
    }

    @MainActor
    func testWebhookSecretsAreIsolatedFromHistoryDefaultsAndOtherConnections() throws {
        let store = InMemorySecretStore()
        let (prefs, defaults, dir) = try fixture(secrets: store)
        let endpoint = "https://hooks.example.com/event/very-secret-path?key=very-secret-key"
        let a = try prefs.saveWebhook(name: "Receipts", endpoint: endpoint, signingKey: "private-signature", route: .receipts)
        let b = try prefs.saveWebhook(name: "Archive", endpoint: endpoint, signingKey: "other-signature")
        let original = try XCTUnwrap(prefs.acceptDrops([.png(Data([1]))]).first)
        XCTAssertEqual(original.routeHeader, "receipts")
        let other = try XCTUnwrap(prefs.acceptDrops([.png(Data([2]))], to: .webhook(b)).first)
        XCTAssertEqual(other.auth, .hmacSecret("other-signature"))
        XCTAssertNil(other.routeHeader)
        prefs.markInFlightDropsInterrupted()
        let record = try XCTUnwrap(prefs.recentDrops.first { $0.id == original.id })
        XCTAssertNil(record.endpointURL)
        let json = try Data(contentsOf: dir.appendingPathComponent("drops.json"))
        let metadata = try XCTUnwrap(defaults.data(forKey: "osdrop.destinations.v1"))
        for secret in ["very-secret-path", "very-secret-key", "private-signature", "other-signature"] {
            XCTAssertNil(json.range(of: Data(secret.utf8)))
            XCTAssertNil(metadata.range(of: Data(secret.utf8)))
        }
        try prefs.saveWebhook(id: a, name: "Receipts", endpoint: "https://hooks.example.com/other", signingKey: "")
        XCTAssertFalse(prefs.canStart(original))
        XCTAssertThrowsError(try prefs.acceptRetry(record))
        try prefs.removeWebhook(a)
        XCTAssertNil(try store.readSecret(account: "dropmunk.connection." + a.uuidString))
        XCTAssertTrue(prefs.canStart(other))
        try store.deleteSecret(account: "dropmunk.connection." + b.uuidString)
        let loaded = DropPreferences(defaults: defaults, keychain: store, historyDirectory: dir)
        XCTAssertEqual(loaded.destinations.first?.isAvailable, false)
        XCTAssertNotNil(loaded.credentialError(for: b))
        XCTAssertThrowsError(try loaded.acceptDrops([.png(Data([3]))], to: .webhook(b)))
        XCTAssertThrowsError(try loaded.saveWebhook(id: b, name: "Archive", endpoint: endpoint, signingKey: ""))
    }

    @MainActor
    func testSavingWebhookRejectsHTTPHostsBlockedByATS() throws {
        let (prefs, _, _) = try fixture()
        for endpoint in ["http://app.test/drops", "HTTP://APP.TEST/drops", " http://a.b.test ",
                         "http://os.home.internal:8080/drops"] {
            XCTAssertThrowsError(try prefs.saveWebhook(name: "Local", endpoint: endpoint, signingKey: ""), endpoint) {
                assertRequiresHTTPS($0)
            }
        }
        XCTAssertTrue(prefs.webhookConnections.isEmpty)
        XCTAssertNil(prefs.defaultDestinationID)
    }

    @MainActor
    func testSavingWebhookAllowsHTTPSAndHTTPHostsATSPermits() throws {
        let (prefs, _, _) = try fixture()
        let endpoints = [
            "https://app.test/drops", "https://os.home.internal/drops",
            "http://mac-mini.local/drops", "http://app.test.local/drops", "http://os.internal.local/drops",
            "http://localhost:8787/drops", "http://127.0.0.1:8787/drops", "http://[::1]:8787/drops",
            "http://localhost/app.test"
        ]
        for endpoint in endpoints {
            let id = try prefs.saveWebhook(name: endpoint, endpoint: endpoint, signingKey: "")
            XCTAssertEqual(prefs.webhookSettings(for: id)?.endpoint, endpoint)
            XCTAssertEqual(prefs.destination(.webhook(id))?.isAvailable, true, endpoint)
        }
    }

    @MainActor
    func testRejectedHTTPEditKeepsTheSavedWebhook() throws {
        let (prefs, _, _) = try fixture()
        let id = try prefs.saveWebhook(name: "Files", endpoint: "https://app.test/drops", signingKey: "key", route: .receipts)
        XCTAssertThrowsError(try prefs.saveWebhook(id: id, name: "Renamed", endpoint: "http://app.test/drops", signingKey: "other")) {
            assertRequiresHTTPS($0)
        }
        XCTAssertEqual(prefs.webhookConnections.map(\.name), ["Files"])
        XCTAssertEqual(prefs.webhookConnections.first?.route, .receipts)
        XCTAssertEqual(prefs.webhookSettings(for: id)?.endpoint, "https://app.test/drops")
        XCTAssertEqual(prefs.webhookSettings(for: id)?.signingKey, "key")
    }

    /// Webhooks saved before the check stay listed after a relaunch, and can be switched to HTTPS.
    @MainActor
    func testPreviouslySavedHTTPWebhookLoadsAndCanMoveToHTTPS() throws {
        let secrets = InMemorySecretStore()
        let (old, defaults, dir) = try fixture(secrets: secrets)
        let hook = WebhookConnection(id: UUID(), name: "Legacy", route: .auto, signed: false)
        try old.destinationStore.store(hook, settings: .init(endpoint: "http://app.test/drops", signingKey: ""), makeDefault: true)

        let prefs = DropPreferences(defaults: defaults, keychain: secrets, historyDirectory: dir)
        XCTAssertEqual(prefs.defaultDestinationID, hook.destinationID)
        XCTAssertEqual(prefs.destination(hook.destinationID)?.isAvailable, true)
        XCTAssertThrowsError(try prefs.saveWebhook(id: hook.id, name: "Renamed", endpoint: "http://app.test/drops", signingKey: "")) {
            assertRequiresHTTPS($0)
        }
        try prefs.saveWebhook(id: hook.id, name: "Renamed", endpoint: "https://app.test/drops", signingKey: "")
        XCTAssertEqual(prefs.webhookConnections.map(\.name), ["Renamed"])
        XCTAssertEqual(prefs.webhookSettings(for: hook.id)?.endpoint, "https://app.test/drops")
        XCTAssertEqual(prefs.defaultDestinationID, hook.destinationID)
    }

    private func assertRequiresHTTPS(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        guard case DestinationError.requiresHTTPS = error else {
            return XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }

    @MainActor
    func testCatalogRecoveryRequiresVerifiedBackupAndPreservesHistoryAndSecrets() throws {
        let store = InMemorySecretStore()
        let (prefs, defaults, dir) = try fixture(secrets: store)
        let hook = try prefs.saveWebhook(name: "Old", endpoint: inbox, signingKey: "key")
        let secretKey = "dropmunk.connection." + hook.uuidString
        let secret = try XCTUnwrap(store.readSecret(account: secretKey))
        let job = try XCTUnwrap(prefs.acceptDrops([.png(Data([5]))]).first)
        prefs.markInFlightDropsInterrupted()
        let corrupt = Data("truncated".utf8)
        let key = "osdrop.destinations.v1"
        defaults.set(corrupt, forKey: key)
        let blocked = DropPreferences(defaults: defaults, keychain: store, historyDirectory: dir.appendingPathComponent("drops.json"))
        XCTAssertThrowsError(try blocked.recoverDestinations())
        XCTAssertEqual(defaults.data(forKey: key), corrupt)
        XCTAssertTrue(blocked.destinationLoadFailed)
        let recovering = DropPreferences(defaults: defaults, keychain: store, historyDirectory: dir)
        let backup = try recovering.recoverDestinations()
        XCTAssertEqual(try Data(contentsOf: backup), corrupt)
        XCTAssertFalse(recovering.destinationLoadFailed)
        XCTAssertThrowsError(try recovering.recoverDestinations())
        XCTAssertEqual(try store.readSecret(account: secretKey), secret)
        XCTAssertEqual(recovering.recentDrops.first?.id, job.id)
        XCTAssertTrue(recovering.destinations.isEmpty)
        let added = try recovering.saveWebhook(name: "New", endpoint: receipts, signingKey: "other")
        let loaded = DropPreferences(defaults: defaults, keychain: store, historyDirectory: dir)
        XCTAssertEqual(loaded.defaultDestinationID?.connectionID, added)
        XCTAssertThrowsError(try loaded.acceptRetry(XCTUnwrap(loaded.recentDrops.first)))
    }

    @MainActor
    func testRecoveryBacksUpUnexpectedPropertyListAndRejectsStaleReset() throws {
        let (_, defaults, dir) = try fixture()
        let key = "osdrop.destinations.v1"
        defaults.set(["broken"], forKey: key)
        let prefs = DropPreferences(defaults: defaults, keychain: InMemorySecretStore(), historyDirectory: dir)
        XCTAssertTrue(prefs.destinationLoadFailed)
        let repaired = try JSONEncoder().encode(DestinationCatalog())
        defaults.set(repaired, forKey: key)
        XCTAssertThrowsError(try prefs.recoverDestinations())
        XCTAssertEqual(defaults.data(forKey: key), repaired)
        defaults.set(["broken"], forKey: key)
        let backup = try prefs.recoverDestinations()
        XCTAssertEqual(try PropertyListDecoder().decode([String].self, from: Data(contentsOf: backup)), ["broken"])
        XCTAssertFalse(prefs.destinationLoadFailed)
    }

    @MainActor
    func testCorruptCatalogCannotBeOverwrittenOrLeadToNewCredentials() throws {
        let store = InMemorySecretStore()
        let (_, defaults, _) = try fixture()
        let corrupt = Data("truncated".utf8)
        defaults.set(corrupt, forKey: "osdrop.destinations.v1")
        let prefs = DropPreferences(defaults: defaults, keychain: store)
        XCTAssertTrue(prefs.destinationLoadFailed)
        XCTAssertFalse(prefs.isConfigured)
        XCTAssertThrowsError(try prefs.saveWebhook(name: "Docs", endpoint: inbox, signingKey: "key"))
        XCTAssertThrowsError(try prefs.saveOAuthConnection(result(sample())))
        XCTAssertEqual(defaults.data(forKey: "osdrop.destinations.v1"), corrupt)
    }
}
