import Foundation

extension DropPreferences {
    public var oauthConnections: [OAuthConnection] { destinationStore.catalog.accounts }
    public var webhookConnections: [WebhookConnection] { destinationStore.catalog.webhooks }
    public var s3Connections: [S3Connection] { destinationStore.catalog.storage ?? [] }
    public func s3Settings(for id: UUID) -> S3Settings? { destinationStore.storage[id] }

    @discardableResult
    public func saveS3(id: UUID? = nil, name: String, settings: S3Settings) throws -> UUID {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DropDestination.validName(label) else { throw DestinationError.invalidName }
        guard !s3Connections.contains(where: { $0.id != id && $0.name.lowercased() == label.lowercased() })
        else { throw DestinationError.duplicateName }
        if let id, s3Settings(for: id) == nil { throw DestinationError.unavailable }
        let connection = S3Connection(id: id ?? UUID(), name: label)
        try destinationStore.store(connection, settings: settings)
        return connection.id
    }

    public func removeS3(_ id: UUID) throws {
        guard s3Connections.contains(where: { $0.id == id }) else { throw DestinationError.unavailable }
        try destinationStore.remove(id)
    }

    public var destinationLoadFailed: Bool { destinationStore.loadFailed }
    public var defaultDestinationID: DropDestinationID? { destinationStore.catalog.defaultID }
    public var defaultDestination: DropDestination? { defaultDestinationID.flatMap(destination) }
    public var activeEndpointURL: String { defaultDestination?.endpoint ?? "" }
    public var activeDestinationLabel: String { defaultDestination?.name ?? "Choose a destination" }
    public var endpointHostLabel: String { defaultDestination?.source ?? "Not configured" }
    public var isConfigured: Bool { defaultDestination?.isAvailable == true }

    public func destination(_ id: DropDestinationID) -> DropDestination? {
        destinations.first { $0.id == id }
    }

    public func oauthConnection(_ id: UUID) -> OAuthConnection? {
        oauthConnections.first { $0.id == id }
    }

    public func oauthToken(for id: UUID) -> String? { destinationStore.tokens[id] }
    public func webhookSettings(for id: UUID) -> WebhookSettings? { destinationStore.webhooks[id] }
    public func credentialError(for id: UUID) -> String? { destinationStore.errors[id] }
    public func reloadCredentials(for id: UUID) {
        destinationStore.reload(id)
        if id == DestinationCatalog.legacyWebhookID { destinationStore.migrateLegacyWebhookIfNeeded() }
    }

    public func setDefaultDestination(_ id: DropDestinationID) throws {
        guard destination(id)?.isAvailable == true else { throw DestinationError.unavailable }
        var catalog = destinationStore.catalog
        catalog.defaultID = id
        try destinationStore.commit(catalog)
    }

    @discardableResult
    public func saveWebhook(
        id: UUID? = nil, name: String, endpoint: String, signingKey: String,
        route: DropRoute = .auto, makeDefault: Bool = false
    ) throws -> UUID {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DropDestination.validName(label) else { throw DestinationError.invalidName }
        guard let url = WebhookSigner.validateEndpoint(endpoint) else { throw DestinationError.invalidEndpoint }
        // App Transport Security blocks HTTP to these hosts. Checked only here so webhooks saved earlier still load.
        if url.scheme?.lowercased() == "http", let host = url.host?.lowercased(),
           host.hasSuffix(".test") || host.hasSuffix(".internal") {
            throw DestinationError.requiresHTTPS
        }
        guard !webhookConnections.contains(where: {
            $0.id != id && ($0.name.isEmpty ? $0.route.label : $0.name).lowercased() == label.lowercased()
        }) else { throw DestinationError.duplicateName }
        if let id {
            guard webhookConnections.contains(where: { $0.id == id }) else { throw DestinationError.unavailable }
            guard webhookSettings(for: id) != nil else { throw DestinationError.missingSecret }
        }
        let id = id ?? UUID()
        let hook = WebhookConnection(id: id, name: label, route: route, signed: !signingKey.isEmpty)
        let settings = WebhookSettings(endpoint: url.absoluteString, signingKey: signingKey)
        try destinationStore.store(hook, settings: settings, makeDefault: makeDefault)
        return id
    }

    public func removeWebhook(_ id: UUID) throws {
        guard webhookConnections.contains(where: { $0.id == id }) else { throw DestinationError.unavailable }
        try destinationStore.remove(id)
    }

    /// A reconnect may refresh authorization, never silently replace the owner of a connection.
    @discardableResult
    public func saveOAuthConnection(
        _ result: OAuthSignInResult, replacing id: UUID? = nil, makeDefault: Bool = false
    ) throws -> UUID {
        guard let base = OAuthClient.normalizeBaseURL(result.baseURL) else { throw DestinationError.invalidEndpoint }
        let updated = OAuthConnection(
            id: id ?? UUID(), baseURL: base.absoluteString, clientID: result.clientID,
            revocationEndpoint: result.revocationEndpoint,
            profile: try result.account.authorized(for: result.dropScope), dropScope: result.dropScope
        )
        if let id {
            guard let old = oauthConnection(id) else { throw DestinationError.unavailable }
            guard old.baseURL == updated.baseURL, updated.matches(old.account) else {
                throw DestinationError.changedAccount
            }
        } else if oauthConnections.contains(where: {
            $0.baseURL == updated.baseURL && (updated.matches($0.account) || $0.matches(updated.account))
        }) {
            throw DestinationError.duplicateAccount
        }
        try destinationStore.store(updated, token: result.accessToken, makeDefault: makeDefault)
        return updated.id
    }

    public func updateDestinations(_ profile: OSAccountSnapshot, for id: UUID, token: String) throws {
        guard var connection = oauthConnection(id), oauthToken(for: id) == token else {
            throw DestinationError.unavailable
        }
        let original = connection.account
        connection.profile = try profile.authorized(for: connection.dropScope)
        guard connection.matches(original) else { throw DestinationError.changedAccount }
        try destinationStore.store(connection, token: token, makeDefault: false)
    }

    /// A valid token with no remaining grants can still refresh or sign out.
    /// Remove its old targets so they can't be selected or retried after a restart.
    public func clearDestinations(for id: UUID, token: String) throws {
        var catalog = destinationStore.catalog
        guard let index = catalog.accounts.firstIndex(where: { $0.id == id }),
              oauthToken(for: id) == token else { throw DestinationError.unavailable }
        let old = catalog.accounts[index].profile
        catalog.accounts[index].profile = OSAccountSnapshot(
            userName: old.userName, userEmail: old.userEmail, workspaceName: old.workspaceName,
            destinations: [], defaultDestinationID: "", userID: old.userID, workspaceID: old.workspaceID
        )
        if catalog.defaultID?.connectionID == id { catalog.defaultID = nil }
        try destinationStore.commit(catalog)
    }

    public func signOut(_ id: UUID) throws {
        guard oauthConnection(id) != nil else { throw DestinationError.unavailable }
        try destinationStore.remove(id, signOut: true)
    }

    // MARK: - Single-connection API for existing OSDropCore callers

    private var legacyOAuth: OAuthConnection? { oauthConnection(DestinationCatalog.legacyAccountID) }
    private var legacyHook: WebhookConnection? {
        webhookConnections.first { $0.id == DestinationCatalog.legacyWebhookID }
    }

    public var authMode: AuthMode {
        get {
            if let active = defaultDestination { return active.authMode }
            return defaultDestinationID?.connectionID == DestinationCatalog.legacyWebhookID ? .customWebhook : .laravelOS
        }
        set {
            var catalog = destinationStore.catalog
            guard newValue != .s3 else { return }
            catalog.defaultID = newValue == .laravelOS ? legacyOAuth?.preferredID : .webhook(DestinationCatalog.legacyWebhookID)
            try? destinationStore.commit(catalog)
        }
    }

    public var osBaseURL: String {
        get { legacyOAuth?.baseURL ?? destinationStore.catalog.legacyServer ?? "" }
        set {
            var catalog = destinationStore.catalog
            catalog.legacyServer = newValue
            try? destinationStore.commit(catalog)
        }
    }
    public var oauthAccessToken: String { oauthToken(for: DestinationCatalog.legacyAccountID) ?? "" }
    public var oauthRevocationEndpoint: String {
        get { legacyOAuth?.revocationEndpoint ?? "" }
        set {
            var catalog = destinationStore.catalog
            guard let index = catalog.accounts.firstIndex(where: { $0.id == DestinationCatalog.legacyAccountID }) else { return }
            catalog.accounts[index].revocationEndpoint = newValue
            try? destinationStore.commit(catalog)
        }
    }
    public var oauthClientID: String { legacyOAuth?.clientID ?? "" }
    public var accountEmail: String { legacyOAuth?.profile.userEmail ?? "" }
    public var accountName: String { legacyOAuth?.profile.userName ?? "" }
    public var workspaceName: String { legacyOAuth?.profile.workspaceName ?? "" }
    public var discoveredDropsEndpoint: String { legacyOAuth?.profile.dropsEndpoint ?? "" }
    public var isSignedInToOS: Bool { legacyOAuth.flatMap { destination($0.preferredID) }?.isAvailable == true }
    public var signingKeyAvailable: Bool { credentialError(for: DestinationCatalog.legacyWebhookID) == nil }
    public var signingKey: String { webhookSettings(for: DestinationCatalog.legacyWebhookID)?.signingKey ?? "" }
    public var lastKeychainError: String? {
        credentialError(for: authMode == .laravelOS ? DestinationCatalog.legacyAccountID : DestinationCatalog.legacyWebhookID)
    }

    public var endpointURL: String {
        get { destinationStore.legacyWebhookURL ?? webhookSettings(for: DestinationCatalog.legacyWebhookID)?.endpoint ?? "" }
        set { updateLegacyHook(endpoint: newValue, route: route) }
    }
    public var route: DropRoute {
        get { legacyHook?.route ?? .auto }
        set { updateLegacyHook(endpoint: endpointURL, route: newValue) }
    }

    private func updateLegacyHook(endpoint: String, route: DropRoute) {
        let id = DestinationCatalog.legacyWebhookID
        let hook = WebhookConnection(id: id, name: legacyHook?.name ?? "", route: route, signed: legacyHook?.signed ?? false)
        if legacyHook != nil, !destinationStore.catalog.usesLegacyWebhook {
            guard let saved = webhookSettings(for: id) else { return }
            try? destinationStore.store(hook, settings: .init(endpoint: endpoint, signingKey: saved.signingKey), makeDefault: false)
            return
        }
        try? destinationStore.stageLegacyWebhook(hook, endpoint: endpoint)
    }

    @discardableResult
    public func updateSigningKey(_ newKey: String) -> Bool {
        let hook = WebhookConnection(
            id: DestinationCatalog.legacyWebhookID, name: legacyHook?.name ?? "", route: route, signed: !newKey.isEmpty
        )
        do {
            let legacyFormat = legacyHook == nil || destinationStore.catalog.usesLegacyWebhook
            try destinationStore.store(
                hook, settings: .init(endpoint: endpointURL, signingKey: newKey), makeDefault: false, legacyFormat: legacyFormat
            )
            return true
        } catch { return false }
    }

    public func reloadSigningKey() { reloadCredentials(for: DestinationCatalog.legacyWebhookID) }

    @discardableResult
    public func applyOAuthSignIn(_ result: OAuthSignInResult) -> Bool {
        let account = OAuthConnection(
            id: DestinationCatalog.legacyAccountID, baseURL: result.baseURL, clientID: result.clientID,
            revocationEndpoint: result.revocationEndpoint, profile: result.account, dropScope: result.dropScope
        )
        do {
            try destinationStore.store(account, token: result.accessToken, makeDefault: true)
            return true
        } catch { return false }
    }

    public func applyAccountSnapshot(_ snapshot: OSAccountSnapshot) {
        try? updateDestinations(snapshot, for: DestinationCatalog.legacyAccountID, token: oauthAccessToken)
    }

    @discardableResult
    public func clearOAuthSession() -> Bool {
        do {
            try signOut(DestinationCatalog.legacyAccountID)
            return true
        } catch { return false }
    }
}
