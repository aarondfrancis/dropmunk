import Foundation
import Security
import XCTest
@testable import OSDropCore

final class KeychainSecretStoreTests: XCTestCase {
    /// Stands in for Security.framework. These tests never open a real keychain.
    private final class FakeSecurity: @unchecked Sendable {
        private let lock = NSLock()
        private var log: [(call: String, query: NSDictionary)] = []
        var update = errSecSuccess
        var add = errSecSuccess
        var copy: (OSStatus, CFTypeRef?) = (errSecSuccess, nil)
        var delete = errSecSuccess

        var names: [String] { lock.withLock { log.map(\.call) } }
        func query(_ index: Int) -> NSDictionary { lock.withLock { log[index].query } }
        private func record(_ call: String, _ query: CFDictionary) { lock.withLock { log.append((call, query as NSDictionary)) } }

        var store: KeychainSecretStore {
            KeychainSecretStore(service: "test.service", calls: .init(
                update: { self.record("update", $0); self.record("attributes", $1); return self.update },
                add: { self.record("add", $0); return self.add },
                copy: { self.record("copy", $0); return self.copy },
                delete: { self.record("delete", $0); return self.delete }
            ))
        }
    }

    private let denied: [OSStatus] = [errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled]

    private func assertItem(_ query: NSDictionary, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(query[kSecClass] as? String, kSecClassGenericPassword as String, file: file, line: line)
        XCTAssertEqual(query[kSecAttrService] as? String, "test.service", file: file, line: line)
        XCTAssertEqual(query[kSecAttrAccount] as? String, "account", file: file, line: line)
    }

    private func assertStatus(
        _ status: OSStatus, file: StaticString = #filePath, line: UInt = #line, _ work: () throws -> Void
    ) {
        XCTAssertThrowsError(try work(), file: file, line: line) {
            XCTAssertEqual($0 as? KeychainError, .unexpectedStatus(status), file: file, line: line)
        }
    }

    func testSaveUpdatesAnExistingItem() throws {
        let security = FakeSecurity()
        try security.store.saveSecret("påss", account: "account")
        XCTAssertEqual(security.names, ["update", "attributes"])
        assertItem(security.query(0))
        XCTAssertNil(security.query(0)[kSecValueData], "The secret must not be part of the search")
        XCTAssertEqual(security.query(1), [kSecValueData as String: Data("påss".utf8)])
    }

    func testSaveAddsAMissingItem() throws {
        let security = FakeSecurity()
        security.update = errSecItemNotFound
        try security.store.saveSecret("value", account: "account")
        XCTAssertEqual(security.names, ["update", "attributes", "add"])
        assertItem(security.query(2))
        XCTAssertEqual(security.query(2)[kSecValueData] as? Data, Data("value".utf8))
    }

    func testSaveReportsFailures() {
        for status in denied {
            let security = FakeSecurity()
            security.update = status
            assertStatus(status) { try security.store.saveSecret("value", account: "account") }
            XCTAssertFalse(security.names.contains("add"), "Only a missing item can be added")

            security.update = errSecItemNotFound
            security.add = status
            assertStatus(status) { try security.store.saveSecret("value", account: "account") }
        }
    }

    func testReadReturnsTheValueOrNilWhenMissing() throws {
        let security = FakeSecurity()
        security.copy = (errSecSuccess, Data("påss".utf8) as CFData)
        XCTAssertEqual(try security.store.readSecret(account: "account"), "påss")
        assertItem(security.query(0))
        XCTAssertEqual(security.query(0)[kSecReturnData] as? Bool, true)
        XCTAssertEqual(security.query(0)[kSecMatchLimit] as? String, kSecMatchLimitOne as String)

        security.copy = (errSecItemNotFound, nil)
        XCTAssertNil(try security.store.readSecret(account: "account"))
    }

    func testReadNeverReportsALockedOrUnreadableItemAsMissing() {
        let security = FakeSecurity()
        for status in denied {
            security.copy = (status, nil)
            assertStatus(status) { _ = try security.store.readSecret(account: "account") }
        }
        let unreadable: [CFTypeRef?] = [nil, Data([0xff, 0xfe]) as CFData, "text" as CFString]
        for item in unreadable {
            security.copy = (errSecSuccess, item)
            assertStatus(errSecDecode) { _ = try security.store.readSecret(account: "account") }
        }
    }

    func testDeleteErasesAnItemSavedFromAnotherPath() throws {
        let security = FakeSecurity()
        security.delete = errSecInvalidOwnerEdit
        for status in [errSecSuccess, errSecItemNotFound] {
            security.update = status
            try security.store.deleteSecret(account: "account")
        }
        XCTAssertEqual(Array(security.names.prefix(3)), ["delete", "update", "attributes"])
        assertItem(security.query(1))
        XCTAssertEqual(security.query(2), [kSecValueData as String: Data()])
        for status in denied {
            security.update = status
            assertStatus(status) { try security.store.deleteSecret(account: "account") }
        }

        security.copy = (errSecSuccess, Data() as CFData)
        XCTAssertNil(try security.store.readSecret(account: "account"), "An erased secret is gone")
    }

    func testDeleteAcceptsAMissingItemButReportsFailures() throws {
        let security = FakeSecurity()
        for status in [errSecSuccess, errSecItemNotFound] {
            security.delete = status
            try security.store.deleteSecret(account: "account")
        }
        assertItem(security.query(0))
        for status in denied {
            security.delete = status
            assertStatus(status) { try security.store.deleteSecret(account: "account") }
        }
    }
}

/// Signing out always ends the local session, even when Keychain won't delete the token.
final class PendingDeletionTests: XCTestCase {
    private final class LockableStore: SecretStore, @unchecked Sendable {
        private let items = InMemorySecretStore()
        private let lock = NSLock()
        private var refusesDeletes = false
        var locked: Bool {
            get { lock.withLock { refusesDeletes } }
            set { lock.withLock { refusesDeletes = newValue } }
        }
        func saveSecret(_ secret: String, account: String) throws { try items.saveSecret(secret, account: account) }
        func readSecret(account: String) throws -> String? { try items.readSecret(account: account) }
        func deleteSecret(account: String) throws {
            if locked { throw KeychainError.unexpectedStatus(errSecInteractionNotAllowed) }
            try items.deleteSecret(account: account)
        }
    }

    private let catalogKey = "osdrop.destinations.v1"

    private func defaults() throws -> UserDefaults {
        let suite = "DropmunkTests-\(UUID())"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func result(_ token: String, email: String = "alex@example.com") -> OAuthSignInResult {
        OAuthSignInResult(
            baseURL: "https://home.example.com", accessToken: token, clientID: "fixture",
            revocationEndpoint: "https://home.example.com/oauth/revoke",
            account: OSAccountSnapshot(
                userName: "Alex", userEmail: email, workspaceName: "Home",
                dropsEndpoint: "https://home.example.com/api/drops"
            )
        )
    }

    private func pending(_ defaults: UserDefaults) throws -> [UUID]? {
        let data = try XCTUnwrap(defaults.data(forKey: catalogKey))
        return try JSONDecoder().decode(DestinationCatalog.self, from: data).pendingDeletions
    }

    @MainActor
    func testFailedDeletionIsRetriedUntilItSucceeds() throws {
        let defaults = try defaults()
        let store = LockableStore()
        let prefs = DropPreferences(defaults: defaults, keychain: store)
        let id = try prefs.saveOAuthConnection(result("secret-token"))
        let other = try prefs.saveOAuthConnection(result("other-token", email: "sam@example.com"))
        let item = "dropmunk.connection." + id.uuidString

        store.locked = true
        XCTAssertThrowsError(try prefs.signOut(id)) {
            XCTAssertEqual($0 as? KeychainError, .unexpectedStatus(errSecInteractionNotAllowed))
        }
        XCTAssertNil(prefs.oauthConnection(id))
        XCTAssertNil(prefs.oauthToken(for: id))
        XCTAssertEqual(try pending(defaults), [id])
        XCTAssertNil(defaults.data(forKey: catalogKey)?.range(of: Data("secret-token".utf8)))

        // Still locked at the next launch, so the ID has to survive.
        let blocked = DropPreferences(defaults: defaults, keychain: store)
        XCTAssertNil(blocked.oauthConnection(id))
        XCTAssertEqual(try pending(defaults), [id])
        XCTAssertEqual(try store.readSecret(account: item), "secret-token")

        // An update that can still roll back must leave Keychain alone.
        store.locked = false
        _ = DropPreferences(defaults: defaults, keychain: store, deferMigration: true)
        XCTAssertEqual(try store.readSecret(account: item), "secret-token")

        let restarted = DropPreferences(defaults: defaults, keychain: store)
        XCTAssertNil(try store.readSecret(account: item))
        XCTAssertNil(try pending(defaults))
        XCTAssertNil(restarted.oauthConnection(id))
        XCTAssertNil(restarted.oauthToken(for: id))
        XCTAssertEqual(restarted.oauthToken(for: other), "other-token")
    }

    @MainActor
    func testSuccessfulSignOutLeavesNothingPending() throws {
        let defaults = try defaults()
        let store = LockableStore()
        let prefs = DropPreferences(defaults: defaults, keychain: store)
        let id = try prefs.saveOAuthConnection(result("secret-token"))
        try prefs.signOut(id)
        XCTAssertNil(try pending(defaults))
        XCTAssertNil(try store.readSecret(account: "dropmunk.connection." + id.uuidString))
    }

    @MainActor
    func testSigningInAgainWithAReusedIDKeepsTheNewToken() throws {
        let defaults = try defaults()
        let store = LockableStore()
        let prefs = DropPreferences(defaults: defaults, keychain: store)
        XCTAssertTrue(prefs.applyOAuthSignIn(result("old")))
        store.locked = true
        XCTAssertFalse(prefs.clearOAuthSession())
        XCTAssertEqual(try pending(defaults), [DestinationCatalog.legacyAccountID])
        XCTAssertTrue(prefs.applyOAuthSignIn(result("new")))
        XCTAssertNil(try pending(defaults))

        store.locked = false
        let restarted = DropPreferences(defaults: defaults, keychain: store)
        XCTAssertEqual(restarted.oauthAccessToken, "new")
        XCTAssertEqual(try store.readSecret(account: "oauth-access-token"), "new")
    }
}
