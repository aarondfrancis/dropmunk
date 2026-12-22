import Foundation
import CryptoKit

/// Remote IDs belong to one authorized connection, even if two accounts share a server.
public struct DropDestinationID: Hashable, Codable, Sendable {
    public let connectionID: UUID
    public let destinationID: String

    public init(connectionID: UUID, destinationID: String) {
        self.connectionID = connectionID
        self.destinationID = destinationID
    }

    static func webhook(_ id: UUID) -> Self { .init(connectionID: id, destinationID: "webhook") }
}

public struct DropDestination: Identifiable, Equatable, Sendable {
    public let id: DropDestinationID
    public let name: String
    public let source: String
    public let authMode: AuthMode
    public let maxBytes: Int64?
    public let isAvailable: Bool
    let endpoint: String
    let routeHeader: String?
    let account: DropAccount?

    public var sizeLimitLabel: String? {
        guard let maxBytes else { return nil }
        for (unit, suffix) in [(Int64(1 << 30), "GiB"), (1 << 20, "MiB"), (1 << 10, "KiB")] where maxBytes % unit == 0 {
            return "\(maxBytes / unit) \(suffix)"
        }
        return ByteCountFormatter.string(fromByteCount: maxBytes, countStyle: .file)
    }

    static func validName(_ name: String) -> Bool {
        // Laravel OS counts Unicode scalars and permits joiners in emoji.
        let scalars = name.unicodeScalars
        guard (1...64).contains(scalars.count),
              scalars.first?.properties.isWhitespace == false,
              scalars.last?.properties.isWhitespace == false else { return false }
        return !scalars.contains {
            $0.properties.generalCategory == .control || $0 == "\u{2028}" || $0 == "\u{2029}"
        }
    }

    // Webhook paths and query strings often contain secrets. History only needs
    // to know whether the URL still matches the one we accepted the file for.
    static func fingerprint(_ endpoint: String) -> String {
        Data(SHA256.hash(data: Data(endpoint.utf8))).base64EncodedString()
    }
}

public struct OAuthConnection: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let baseURL: String
    public let clientID: String
    public internal(set) var revocationEndpoint: String
    public internal(set) var profile: OSAccountSnapshot
    public let dropScope: OAuthDropScope
    public var name: String {
        let workspace = profile.workspaceName
        return workspace.isEmpty ? URL(string: baseURL)?.host ?? "Laravel OS" : workspace
    }

    func label(among accounts: [OAuthConnection]) -> String {
        let peers = accounts.filter { $0.name == name && $0.id != id }
        guard !peers.isEmpty else { return name }
        let email = profile.userEmail
        if !email.isEmpty && !peers.contains(where: { $0.profile.userEmail == email }) {
            return "\(name) · \(email)"
        }
        let host = String(baseURL.split(separator: "/").last ?? "")
        let sameHost = peers.filter { $0.baseURL == baseURL }
        if sameHost.isEmpty { return "\(name) · \(host)" }
        let details = [profile.userID, profile.workspaceID].compactMap { $0 }.joined(separator: "/")
        return "\(name) · \(host) · \(details.isEmpty ? String(id.uuidString.prefix(8)) : details)"
    }

    var account: DropAccount {
        DropAccount(
            email: profile.userID == nil ? profile.userEmail : "",
            workspace: profile.workspaceID == nil ? profile.workspaceName : "",
            registration: profile.userID == nil && profile.userEmail.isEmpty ? clientID : nil,
            userID: profile.userID, workspaceID: profile.workspaceID
        )
    }

    /// The caller pins the server or upload endpoint. IDs can be added, but
    /// once known they must remain present. Workspace names are editable labels.
    func matches(_ saved: DropAccount) -> Bool {
        if let workspace = saved.workspaceID, workspace != profile.workspaceID { return false }
        if let user = saved.userID { return !user.isEmpty && user == profile.userID }
        if !saved.email.isEmpty { return saved.email == profile.userEmail }
        return !clientID.isEmpty && saved.registration == clientID
    }

    var preferredID: DropDestinationID {
        .init(connectionID: id, destinationID: profile.defaultDestinationID)
    }
}

public struct WebhookConnection: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let route: DropRoute
    public let signed: Bool

    public var destinationID: DropDestinationID { .webhook(id) }
}

public struct WebhookSettings: Codable, Equatable, Sendable {
    public var endpoint: String
    public var signingKey: String

    public init(endpoint: String, signingKey: String) {
        self.endpoint = endpoint
        self.signingKey = signingKey
    }
}

public enum DestinationError: LocalizedError {
    case unavailable
    case invalidName
    case invalidEndpoint
    case requiresHTTPS
    case changedAccount
    case invalidCatalog
    case missingSecret
    case duplicateAccount
    case duplicateName

    public var errorDescription: String? {
        switch self {
        case .unavailable: return "This destination is unavailable. Check Destinations and try again."
        case .invalidName: return "Enter a name between 1 and 64 characters on one line."
        case .invalidEndpoint: return "Enter a valid HTTPS or local upload URL."
        case .requiresHTTPS: return "macOS requires HTTPS for .test and .internal addresses."
        case .changedAccount: return "This is a different account. Add it as a new connection."
        case .invalidCatalog: return "Couldn’t read your saved destinations. Your settings haven’t been replaced."
        case .missingSecret: return "The saved credentials are missing. Reconnect or restore Keychain access."
        case .duplicateName: return "That destination name is taken. Pick another name so you can tell them apart."
        case .duplicateAccount: return "That account is already connected. Use Sign In Again to reconnect."
        }
    }
}

/// This is the only part of the destination store written to UserDefaults.
struct DestinationCatalog: Codable {
    var accounts: [OAuthConnection] = []
    var webhooks: [WebhookConnection] = []
    // Optional so existing v1 catalogs decode without a migration.
    var storage: [S3Connection]?
    // Signed-out accounts whose saved token still has to be removed from Keychain.
    var pendingDeletions: [UUID]?
    var defaultID: DropDestinationID?

    var ids: [UUID] { accounts.map(\.id) + webhooks.map(\.id) + (storage ?? []).map(\.id) }

    mutating func finishDeletion(of id: UUID) {
        pendingDeletions?.removeAll { $0 == id }
        if pendingDeletions?.isEmpty == true { pendingDeletions = nil }
    }

    // If Keychain is locked, refer to the original OS Drop setting until the
    // migration can finish. Never copy that URL into the new catalog.
    var usesLegacyWebhook = false
    var legacyServer: String?

    static let legacyAccountID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    static let legacyWebhookID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    static func migrate(_ defaults: UserDefaults) -> Self {
        func old(_ key: String) -> String { defaults.string(forKey: "osdrop." + key) ?? "" }
        var catalog = Self()
        let baseURL = old("osBaseURL")
        catalog.legacyServer = baseURL
        let profile = OSAccountSnapshot(
            userName: old("accountName"), userEmail: old("accountEmail"), workspaceName: old("workspaceName"),
            dropsEndpoint: old("discoveredDropsEndpoint"), userID: defaults.string(forKey: "osdrop.userID"),
            workspaceID: defaults.string(forKey: "osdrop.workspaceID")
        )
        if let base = OAuthClient.normalizeBaseURL(baseURL), profile.isValid(for: base) {
            catalog.accounts = [OAuthConnection(
                id: legacyAccountID, baseURL: base.absoluteString, clientID: old("oauthClientID"),
                revocationEndpoint: old("oauthRevocationEndpoint"), profile: profile, dropScope: .inbox
            )]
        }
        let endpoint = old("endpointURL")
        let route = DropRoute(rawValue: old("route")) ?? .auto
        if !endpoint.isEmpty {
            catalog.usesLegacyWebhook = true
            let label = route == .auto ? "Webhook" : route.label
            catalog.webhooks = [WebhookConnection(id: legacyWebhookID, name: label, route: route, signed: false)]
        }
        if old("authMode") == AuthMode.customWebhook.rawValue {
            catalog.defaultID = catalog.webhooks.first?.destinationID
        } else {
            catalog.defaultID = catalog.accounts.first?.preferredID
        }
        return catalog
    }
}

/// Operated by DropPreferences on the main actor. A failure reading one credential
/// disables only that connection. No unsigned fallback for a previously signed hook.
struct DestinationStore {
    private static let key = "osdrop.destinations.v1"
    private static let legacyEndpointKey = "osdrop.endpointURL"

    var legacyWebhookURL: String? {
        catalog.usesLegacyWebhook ? defaults.string(forKey: Self.legacyEndpointKey) : nil
    }

    /// Resolve display labels and validate endpoints once per catalog or credential change.
    func resolveDestinations() -> [DropDestination] {
        var result: [DropDestination] = []
        for connection in catalog.accounts {
            let profile = connection.profile
            let source = connection.label(among: catalog.accounts)
            let valid = OAuthClient.normalizeBaseURL(connection.baseURL).map { profile.isValid(for: $0) } ?? false
            for target in profile.destinations {
                result.append(DropDestination(
                    id: .init(connectionID: connection.id, destinationID: target.id),
                    name: target.name, source: source, authMode: .laravelOS,
                    maxBytes: target.maxBytes, isAvailable: valid && tokens[connection.id] != nil &&
                        (connection.dropScope == .destinations || target.id == "inbox"),
                    endpoint: target.endpoint, routeHeader: nil, account: connection.account
                ))
            }
        }
        for hook in catalog.webhooks {
            let settings = webhooks[hook.id]
            let endpoint = settings?.endpoint ?? ""
            let url = WebhookSigner.validateEndpoint(endpoint)
            result.append(DropDestination(
                id: hook.destinationID, name: hook.name.isEmpty ? hook.route.label : hook.name,
                source: url?.host ?? "Webhook", authMode: .customWebhook, maxBytes: nil,
                isAvailable: url != nil && (!hook.signed || settings?.signingKey.isEmpty == false),
                endpoint: endpoint, routeHeader: hook.route.headerValue, account: nil
            ))
        }
        for connection in catalog.storage ?? [] {
            let settings = storage[connection.id]
            let url = try? settings?.bucketURL()
            result.append(DropDestination(
                id: connection.destinationID, name: connection.name,
                source: settings?.bucket ?? "S3", authMode: .s3,
                maxBytes: 5 * 1024 * 1024 * 1024, isAvailable: url != nil,
                endpoint: url?.absoluteString ?? "", routeHeader: nil, account: settings?.owner
            ))
        }
        return result
    }

    private let defaults: UserDefaults
    private let keychain: SecretStore
    private(set) var catalog: DestinationCatalog
    private var unreadableCatalog: Any?
    var loadFailed: Bool { unreadableCatalog != nil }
    private(set) var tokens: [UUID: String] = [:]
    private(set) var webhooks: [UUID: WebhookSettings] = [:]
    private(set) var storage: [UUID: S3Settings] = [:]
    private(set) var errors: [UUID: String] = [:]

    init(defaults: UserDefaults, keychain: SecretStore, deferMigration: Bool = false) {
        self.defaults = defaults
        self.keychain = keychain
        let stored = defaults.object(forKey: Self.key)
        let migrating = stored == nil
        if migrating {
            catalog = DestinationCatalog.migrate(defaults)
        } else if let data = stored as? Data,
                  let saved = try? JSONDecoder().decode(DestinationCatalog.self, from: data),
                  Set(saved.ids).count == saved.ids.count {
            catalog = saved
        } else {
            catalog = DestinationCatalog()
            unreadableCatalog = stored
            return
        }
        var ids = catalog.ids
        if migrating {
            // Check legacy items even when the old setup was interrupted halfway.
            ids += [DestinationCatalog.legacyAccountID, DestinationCatalog.legacyWebhookID]
        }
        for id in Set(ids) { reload(id) }
        // The installer can still restore OS Drop during this launch. Leave its
        // defaults and signing key intact and migrate on the next normal launch.
        guard !deferMigration else { return }
        migrateLegacyWebhookIfNeeded()
        if migrating { try? commit(catalog) }
        for id in catalog.pendingDeletions ?? [] { try? deleteSignedOutToken(id) }
    }

    /// The ID stays in the catalog until Keychain confirms, so the next launch can try again.
    private mutating func deleteSignedOutToken(_ id: UUID) throws {
        if !catalog.ids.contains(id) { try write(nil, for: id) }
        var updated = catalog
        updated.finishDeletion(of: id)
        try commit(updated)
    }

    mutating func recover(using history: DropHistory) throws -> URL {
        guard let original = unreadableCatalog as? NSObject, original.isEqual(defaults.object(forKey: Self.key)) else {
            throw DestinationError.invalidCatalog
        }
        let empty = DestinationCatalog()
        let encoded = try JSONEncoder().encode(empty)
        let backup: URL
        if let data = original as? Data {
            backup = try history.backUp(data, prefix: "destinations")
        } else {
            let data = try PropertyListSerialization.data(fromPropertyList: original, format: .binary, options: 0)
            backup = try history.backUp(data, prefix: "destinations", fileExtension: "plist")
        }
        // Persist an empty catalog so old connections cannot be auto-imported again.
        defaults.set(encoded, forKey: Self.key)
        catalog = empty
        unreadableCatalog = nil
        return backup
    }

    private static let legacyHookKey = "webhook-signing-key"

    private func key(for id: UUID) -> String {
        if id == DestinationCatalog.legacyAccountID { return "oauth-access-token" }
        if id == DestinationCatalog.legacyWebhookID,
           catalog.usesLegacyWebhook || !catalog.webhooks.contains(where: { $0.id == id }) {
            return Self.legacyHookKey
        }
        if catalog.storage?.contains(where: { $0.id == id }) == true { return Self.storageKey(id) }
        return Self.connectionKey(id)
    }

    // Keep storage credentials out of the token namespace even if a catalog entry changes type.
    private static func storageKey(_ id: UUID) -> String { "dropmunk.s3." + id.uuidString }
    private static func connectionKey(_ id: UUID) -> String { "dropmunk.connection." + id.uuidString }

    mutating func stageLegacyWebhook(_ hook: WebhookConnection, endpoint: String) throws {
        guard !loadFailed else { throw DestinationError.invalidCatalog }
        var updated = catalog
        updated.usesLegacyWebhook = true
        updated.webhooks.removeAll { $0.id == hook.id }
        updated.webhooks.append(hook)
        defaults.set(endpoint, forKey: Self.legacyEndpointKey)
        try commit(updated)
        reload(hook.id)
    }

    mutating func migrateLegacyWebhookIfNeeded() {
        let id = DestinationCatalog.legacyWebhookID
        guard legacyWebhookURL != nil,
              let hook = catalog.webhooks.first(where: { $0.id == id }), let settings = webhooks[id] else { return }
        // A locked Keychain leaves the original settings intact for the next retry.
        try? store(hook, settings: settings, makeDefault: false)
    }

    mutating func reload(_ id: UUID) {
        tokens[id] = nil
        webhooks[id] = nil
        storage[id] = nil
        do {
            let item = key(for: id)
            let value = try keychain.readSecret(account: item)
            if item == Self.legacyHookKey {
                let key = value ?? ""
                if let index = catalog.webhooks.firstIndex(where: { $0.id == id }) {
                    let hook = catalog.webhooks[index]
                    if key.isEmpty && hook.signed { throw DestinationError.missingSecret }
                    if !key.isEmpty && !hook.signed {
                        catalog.webhooks[index] = .init(id: id, name: hook.name, route: hook.route, signed: true)
                    }
                }
                webhooks[id] = WebhookSettings(endpoint: legacyWebhookURL ?? "", signingKey: key)
            } else if let hook = catalog.webhooks.first(where: { $0.id == id }) {
                guard let value,
                      let settings = try? JSONDecoder().decode(WebhookSettings.self, from: Data(value.utf8)),
                      !hook.signed || !settings.signingKey.isEmpty else { throw DestinationError.missingSecret }
                webhooks[id] = settings
            } else if catalog.storage?.contains(where: { $0.id == id }) == true {
                guard let value, let settings = try? JSONDecoder().decode(S3Settings.self, from: Data(value.utf8)) else {
                    throw DestinationError.missingSecret
                }
                try settings.validate()
                storage[id] = settings
            } else if catalog.accounts.contains(where: { $0.id == id }) {
                guard let value, !value.isEmpty else { throw DestinationError.missingSecret }
                tokens[id] = value
            }
            errors[id] = nil
        } catch {
            errors[id] = error.localizedDescription
        }
    }

    mutating func commit(_ updated: DestinationCatalog) throws {
        guard !loadFailed else { throw DestinationError.invalidCatalog }
        let bytes = try JSONEncoder().encode(updated)
        defaults.set(bytes, forKey: Self.key)
        catalog = updated
    }

    private mutating func write(_ value: String?, for id: UUID, account: String? = nil) throws {
        guard !loadFailed else { throw DestinationError.invalidCatalog }
        do {
            if let value, !value.isEmpty {
                try keychain.saveSecret(value, account: account ?? key(for: id))
            } else {
                try keychain.deleteSecret(account: key(for: id))
            }
            errors[id] = nil
        } catch {
            errors[id] = error.localizedDescription
            throw error
        }
    }

    mutating func store(_ account: OAuthConnection, token: String, makeDefault: Bool) throws {
        guard !token.isEmpty, let base = OAuthClient.normalizeBaseURL(account.baseURL),
              account.profile.isValid(for: base) else { throw DestinationError.invalidEndpoint }
        var updated = catalog
        // A reused ID owns its new token. Don't delete it at the next launch.
        updated.finishDeletion(of: account.id)
        let previous = updated.accounts.first { $0.id == account.id }
        if let index = updated.accounts.firstIndex(where: { $0.id == account.id }) {
            updated.accounts[index] = account
        } else {
            updated.accounts.append(account)
        }
        if makeDefault || catalog.ids.isEmpty {
            updated.defaultID = account.preferredID
        } else if let current = updated.defaultID, current.connectionID == account.id,
                  previous?.profile.destinations.first(where: { $0.id == current.destinationID })?.endpoint !=
                    account.profile.destinations.first(where: { $0.id == current.destinationID })?.endpoint {
            // A removed or retargeted default needs an explicit choice.
            updated.defaultID = nil
        }
        if tokens[account.id] != token { try write(token, for: account.id) }
        tokens[account.id] = token
        try commit(updated)
    }

    mutating func store(
        _ webhook: WebhookConnection, settings: WebhookSettings, makeDefault: Bool, legacyFormat: Bool = false
    ) throws {
        let id = webhook.id
        var updated = catalog
        if let index = updated.webhooks.firstIndex(where: { $0.id == id }) {
            updated.webhooks[index] = webhook
        } else {
            updated.webhooks.append(webhook)
        }
        if makeDefault || catalog.ids.isEmpty {
            updated.defaultID = webhook.destinationID
        }
        let migrating = id == DestinationCatalog.legacyWebhookID && catalog.usesLegacyWebhook && !legacyFormat
        if legacyFormat {
            if webhooks[id]?.signingKey != settings.signingKey {
                try write(settings.signingKey, for: id)
            }
            updated.usesLegacyWebhook = true
        } else {
            let secret = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
            try write(secret, for: id, account: Self.connectionKey(id))
            if migrating { updated.usesLegacyWebhook = false }
        }
        webhooks[id] = settings
        try commit(updated)
        if migrating {
            defaults.removeObject(forKey: Self.legacyEndpointKey)
            try? keychain.deleteSecret(account: Self.legacyHookKey)
        }
    }

    mutating func store(_ connection: S3Connection, settings: S3Settings) throws {
        try settings.validate()
        var updated = catalog
        var entries = updated.storage ?? []
        if let index = entries.firstIndex(where: { $0.id == connection.id }) {
            entries[index] = connection
        } else {
            entries.append(connection)
        }
        updated.storage = entries
        if catalog.ids.isEmpty { updated.defaultID = connection.destinationID }
        let secret = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
        try write(secret, for: connection.id, account: Self.storageKey(connection.id))
        storage[connection.id] = settings
        try commit(updated)
    }

    mutating func remove(_ id: UUID, signOut: Bool = false) throws {
        var updated = catalog
        updated.accounts.removeAll { $0.id == id }
        updated.webhooks.removeAll { $0.id == id }
        updated.storage?.removeAll { $0.id == id }
        if id == DestinationCatalog.legacyWebhookID { updated.usesLegacyWebhook = false }
        if updated.defaultID?.connectionID == id { updated.defaultID = nil }
        // Sign-out must clear the local session even if the keychain is locked.
        if signOut {
            tokens[id] = nil
            updated.pendingDeletions = (updated.pendingDeletions ?? []).filter { $0 != id } + [id]
            try commit(updated)
            if id == DestinationCatalog.legacyAccountID {
                for key in ["accountName", "accountEmail", "userID", "workspaceName", "workspaceID",
                            "discoveredDropsEndpoint", "oauthClientID", "oauthRevocationEndpoint"] {
                    defaults.removeObject(forKey: "osdrop." + key)
                }
            }
            try deleteSignedOutToken(id)
        } else {
            try write(nil, for: id)
            webhooks[id] = nil
            storage[id] = nil
            try commit(updated)
            if id == DestinationCatalog.legacyWebhookID { defaults.removeObject(forKey: Self.legacyEndpointKey) }
        }
    }
}
