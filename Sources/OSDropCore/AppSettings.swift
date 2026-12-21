import Foundation
import CoreGraphics
import ColorSync

public enum DropCorner: String, CaseIterable, Codable, Identifiable, Sendable {
    case topLeft = "tl"
    case topRight = "tr"
    case bottomLeft = "bl"
    case bottomRight = "br"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .topLeft: return "Top Left"
        case .topRight: return "Top Right"
        case .bottomLeft: return "Bottom Left"
        case .bottomRight: return "Bottom Right"
        }
    }

    public var sentenceLabel: String {
        switch self {
        case .topLeft: return "Top left"
        case .topRight: return "Top right"
        case .bottomLeft: return "Bottom left"
        case .bottomRight: return "Bottom right"
        }
    }

    public var isTop: Bool { self == .topLeft || self == .topRight }
    public var isRight: Bool { self == .topRight || self == .bottomRight }

    /// Determines the nearest corner for a window center inside a screen frame.
    public static func nearest(to center: CGPoint, in bounds: CGRect) -> DropCorner {
        let isRight = center.x >= bounds.midX
        let isTop = center.y >= bounds.midY
        switch (isTop, isRight) {
        case (true, false): return .topLeft
        case (true, true): return .topRight
        case (false, false): return .bottomLeft
        case (false, true): return .bottomRight
        }
    }

    /// Computes AppKit window frame (origin bottom-left) inside `visibleFrame`.
    public func windowFrame(size: CGFloat, inset: CGFloat, in visibleFrame: CGRect) -> CGRect {
        let x: CGFloat = isRight ? (visibleFrame.maxX - size - inset) : (visibleFrame.minX + inset)
        let y: CGFloat = isTop ? (visibleFrame.maxY - size - inset) : (visibleFrame.minY + inset)
        return CGRect(x: round(x), y: round(y), width: round(size), height: round(size))
    }

    /// Converts an AppKit window frame (origin bottom-left) into display-local top-left point coordinates.
    public static func displayTopLeftRect(windowFrame: CGRect, screenFrame: CGRect) -> CGRect {
        let relX = windowFrame.minX - screenFrame.minX
        let relYBottom = windowFrame.minY - screenFrame.minY
        let relYTop = screenFrame.height - (relYBottom + windowFrame.height)
        return CGRect(x: relX, y: relYTop, width: windowFrame.width, height: windowFrame.height)
    }

    /// Computes normalized top-left UV rectangle `(x, y_top, w, h)` of `windowFrame` inside a captured `sourceRect`
    /// (where `sourceRect` is in display-local top-left coordinates; defaults to the full screen).
    public static func normalizedRect(
        windowFrame: CGRect,
        screenFrame: CGRect,
        inCaptureRect captureRect: CGRect? = nil
    ) -> SIMD4<Float> {
        let target = captureRect ?? CGRect(origin: .zero, size: screenFrame.size)
        guard target.width > 0, target.height > 0 else {
            return SIMD4<Float>(0, 0, 1, 1)
        }
        let winTopLeft = displayTopLeftRect(windowFrame: windowFrame, screenFrame: screenFrame)
        let rx = Float((winTopLeft.minX - target.minX) / target.width)
        let ry = Float((winTopLeft.minY - target.minY) / target.height)
        let rw = Float(winTopLeft.width / target.width)
        let rh = Float(winTopLeft.height / target.height)
        return SIMD4<Float>(rx, ry, rw, rh)
    }
}

public enum WindowLayerMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case floating = "floating"
    case autoFloat = "auto_float"
    case desktop = "desktop"

    public var id: String { rawValue }

    public func floats(draggingFiles: Bool) -> Bool {
        self == .floating || (self == .autoFloat && draggingFiles)
    }

    public var title: String {
        switch self {
        case .floating: return "Always"
        case .autoFloat: return "When dragging"
        case .desktop: return "Never"
        }
    }

    public var subtitle: String {
        switch self {
        case .floating: return "Always floats above other windows."
        case .autoFloat: return "Rests on desktop; floats up when dragging files."
        case .desktop: return "Stays pinned to your desktop behind windows."
        }
    }
}

public enum BackdropMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case glass
    case wallpaper

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .glass: return "Glass"
        case .wallpaper: return "Wallpaper"
        }
    }
}

public enum AuthMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case laravelOS = "laravel_os"
    case customWebhook = "custom_webhook"

    public var id: String { rawValue }
}

public enum DropRoute: String, CaseIterable, Codable, Identifiable, Sendable {
    case auto = "auto"
    case inbox = "inbox"
    case receipts = "receipts"
    case knowledge = "knowledge"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .auto: return "Auto"
        case .inbox: return "Inbox"
        case .receipts: return "Receipts"
        case .knowledge: return "Knowledge"
        }
    }

    public var headerValue: String? {
        self == .auto ? nil : rawValue
    }
}

@MainActor
public final class DropPreferences: ObservableObject {
    public struct WellPosition: Codable, Equatable, Sendable {
        public let corner: DropCorner
        public let offset: CGPoint?
    }

    private let defaults: UserDefaults
    private let keychain: SecretStore
    private let history: DropHistory?
    public private(set) var historyLoadFailed = false
    @Published public private(set) var historyError: String?

    @Published public private(set) var signingKeyAvailable = true
    @Published private var keychainErrors: [String: String] = [:]

    public var lastKeychainError: String? {
        keychainErrors[authMode == .laravelOS ? Keys.oauthTokenAccount : Keys.signingKeyAccount]
    }

    @Published public var authMode: AuthMode {
        didSet { defaults.set(authMode.rawValue, forKey: Keys.authMode) }
    }
    @Published public var osBaseURL: String {
        didSet { defaults.set(osBaseURL, forKey: Keys.osBaseURL) }
    }
    @Published public private(set) var oauthAccessToken: String
    @Published public var oauthRevocationEndpoint: String {
        didSet { defaults.set(oauthRevocationEndpoint, forKey: Keys.oauthRevocationEndpoint) }
    }
    @Published public var oauthClientID: String {
        didSet { defaults.set(oauthClientID, forKey: Keys.oauthClientID) }
    }
    @Published public var accountEmail: String {
        didSet { defaults.set(accountEmail, forKey: Keys.accountEmail) }
    }
    @Published public var accountName: String {
        didSet { defaults.set(accountName, forKey: Keys.accountName) }
    }
    @Published public var workspaceName: String {
        didSet { defaults.set(workspaceName, forKey: Keys.workspaceName) }
    }
    @Published public var discoveredDropsEndpoint: String {
        didSet { defaults.set(discoveredDropsEndpoint, forKey: Keys.discoveredDropsEndpoint) }
    }

    @Published public var endpointURL: String {
        didSet { defaults.set(endpointURL, forKey: Keys.endpointURL) }
    }
    @Published public private(set) var signingKey: String
    @Published public var route: DropRoute {
        didSet { defaults.set(route.rawValue, forKey: Keys.route) }
    }
    @Published public var corner: DropCorner {
        didSet { defaults.set(corner.rawValue, forKey: Keys.corner) }
    }
    @Published private var positions: [String: WellPosition] = [:] {
        didSet { defaults.set(try? JSONEncoder().encode(positions), forKey: Keys.positions) }
    }
    @Published public var customOriginX: Double? {
        didSet {
            if let v = customOriginX { defaults.set(v, forKey: Keys.customX) }
            else { defaults.removeObject(forKey: Keys.customX) }
        }
    }
    @Published public var customOriginY: Double? {
        didSet {
            if let v = customOriginY { defaults.set(v, forKey: Keys.customY) }
            else { defaults.removeObject(forKey: Keys.customY) }
        }
    }
    @Published public var customDisplayID: UInt32? {
        didSet {
            if let v = customDisplayID { defaults.set(Int(v), forKey: Keys.customDisplayID) }
            else { defaults.removeObject(forKey: Keys.customDisplayID) }
        }
    }
    @Published public var widgetSize: Double {
        didSet { defaults.set(widgetSize, forKey: Keys.widgetSize) }
    }
    @Published public var cornerInset: Double {
        didSet { defaults.set(cornerInset, forKey: Keys.cornerInset) }
    }
    @Published public var gravity: Double {
        didSet { defaults.set(gravity, forKey: Keys.gravity) }
    }
    @Published public var ambientSpeed: Double {
        didSet { defaults.set(ambientSpeed, forKey: Keys.ambientSpeed) }
    }
    @Published public var windowLayer: WindowLayerMode {
        didSet { defaults.set(windowLayer.rawValue, forKey: Keys.windowLayer) }
    }
    @Published public var backdropMode: BackdropMode {
        didSet { defaults.set(backdropMode.rawValue, forKey: Keys.backdropMode) }
    }
    @Published public private(set) var showBlendMigrationNotice: Bool
    @Published public var showMenuBarIcon: Bool {
        didSet { defaults.set(showMenuBarIcon, forKey: Keys.showMenuBarIcon) }
    }
    @Published public private(set) var recentDrops: [DropRecord] = []

    private enum Keys {
        static let authMode = "osdrop.authMode"
        static let osBaseURL = "osdrop.osBaseURL"
        static let oauthTokenAccount = "oauth-access-token"
        static let oauthRevocationEndpoint = "osdrop.oauthRevocationEndpoint"
        static let oauthClientID = "osdrop.oauthClientID"
        static let userID = "osdrop.userID"
        static let workspaceID = "osdrop.workspaceID"
        static let accountEmail = "osdrop.accountEmail"
        static let accountName = "osdrop.accountName"
        static let workspaceName = "osdrop.workspaceName"
        static let discoveredDropsEndpoint = "osdrop.discoveredDropsEndpoint"
        static let endpointURL = "osdrop.endpointURL"
        static let signingKeyAccount = "webhook-signing-key"
        static let route = "osdrop.route"
        static let corner = "osdrop.corner"
        static let positions = "osdrop.displayPositions"
        static let customX = "osdrop.customOriginX"
        static let customY = "osdrop.customOriginY"
        static let customDisplayID = "osdrop.customDisplayID"
        static let displayOffsetX = "osdrop.displayOffsetX"
        static let displayOffsetY = "osdrop.displayOffsetY"
        static let widgetSize = "osdrop.widgetSize"
        static let cornerInset = "osdrop.cornerInset"
        static let gravity = "osdrop.gravity"
        static let ambientSpeed = "osdrop.ambientSpeed"
        static let windowLayer = "osdrop.windowLayer"
        static let backdropMode = "osdrop.backdropMode"
        static let showBlendMigrationNotice = "osdrop.showBlendMigrationNotice"
        static let showMenuBarIcon = "osdrop.showMenuBarIcon"
        static let recentDrops = "osdrop.recentDrops"
    }

    public init(
        defaults: UserDefaults = .standard,
        keychain: SecretStore = KeychainSecretStore(),
        historyDirectory: URL? = nil
    ) {
        self.history = historyDirectory.map(DropHistory.init)
        self.defaults = defaults
        self.keychain = keychain

        self.authMode = AuthMode(rawValue: defaults.string(forKey: Keys.authMode) ?? "") ?? .laravelOS
        self.osBaseURL = defaults.string(forKey: Keys.osBaseURL) ?? ""
        var initialErrors: [String: String] = [:]
        do {
            self.oauthAccessToken = try keychain.readSecret(account: Keys.oauthTokenAccount) ?? ""
        } catch {
            self.oauthAccessToken = ""
            initialErrors[Keys.oauthTokenAccount] = error.localizedDescription
        }
        self.oauthRevocationEndpoint = defaults.string(forKey: Keys.oauthRevocationEndpoint) ?? ""
        self.oauthClientID = defaults.string(forKey: Keys.oauthClientID) ?? ""
        self.accountEmail = defaults.string(forKey: Keys.accountEmail) ?? ""
        self.accountName = defaults.string(forKey: Keys.accountName) ?? ""
        self.workspaceName = defaults.string(forKey: Keys.workspaceName) ?? ""
        self.discoveredDropsEndpoint = defaults.string(forKey: Keys.discoveredDropsEndpoint) ?? ""

        self.endpointURL = defaults.string(forKey: Keys.endpointURL) ?? ""
        do {
            self.signingKey = try keychain.readSecret(account: Keys.signingKeyAccount) ?? ""
        } catch {
            self.signingKey = ""
            self.signingKeyAvailable = false
            initialErrors[Keys.signingKeyAccount] = error.localizedDescription
        }
        self.keychainErrors = initialErrors
        self.route = DropRoute(rawValue: defaults.string(forKey: Keys.route) ?? "") ?? .auto
        self.corner = DropCorner(rawValue: defaults.string(forKey: Keys.corner) ?? "") ?? .topRight
        if let data = defaults.data(forKey: Keys.positions),
           let positions = try? JSONDecoder().decode([String: WellPosition].self, from: data) {
            self.positions = positions
        }

        if defaults.object(forKey: Keys.customX) != nil, defaults.object(forKey: Keys.customY) != nil {
            self.customOriginX = defaults.double(forKey: Keys.customX)
            self.customOriginY = defaults.double(forKey: Keys.customY)
        } else {
            self.customOriginX = nil
            self.customOriginY = nil
        }
        if defaults.object(forKey: Keys.customDisplayID) != nil {
            let storedID = defaults.integer(forKey: Keys.customDisplayID)
            self.customDisplayID = storedID > 0 ? UInt32(exactly: storedID) : nil
        } else {
            self.customDisplayID = nil
        }

        let storedSize = defaults.double(forKey: Keys.widgetSize)
        self.widgetSize = storedSize >= 88 ? storedSize : 148

        self.cornerInset = defaults.object(forKey: Keys.cornerInset) != nil
            ? defaults.double(forKey: Keys.cornerInset)
            : 24

        let storedGravity = defaults.double(forKey: Keys.gravity)
        self.gravity = storedGravity >= 0.35 ? storedGravity : 1.0

        self.ambientSpeed = defaults.object(forKey: Keys.ambientSpeed) != nil
            ? defaults.double(forKey: Keys.ambientSpeed)
            : 1.0

        self.windowLayer = WindowLayerMode(rawValue: defaults.string(forKey: Keys.windowLayer) ?? "") ?? .autoFloat
        let savedMode = defaults.string(forKey: Keys.backdropMode)
        // The old Wallpaper option captured the screen. Only File read a static image.
        switch savedMode {
        case "snapshot_all", "snapshot_wallpaper":
            self.backdropMode = .glass
            defaults.set(BackdropMode.glass.rawValue, forKey: Keys.backdropMode)
            defaults.set(true, forKey: Keys.showBlendMigrationNotice)
        case "direct_wallpaper":
            self.backdropMode = .wallpaper
            defaults.set(BackdropMode.wallpaper.rawValue, forKey: Keys.backdropMode)
        default:
            self.backdropMode = savedMode.flatMap(BackdropMode.init(rawValue:)) ?? .glass
        }
        self.showBlendMigrationNotice = defaults.bool(forKey: Keys.showBlendMigrationNotice)
        self.showMenuBarIcon = defaults.bool(forKey: Keys.showMenuBarIcon)

        loadHistory()
    }

    public func dismissBlendMigrationNotice() {
        guard showBlendMigrationNotice else { return }
        showBlendMigrationNotice = false
        defaults.removeObject(forKey: Keys.showBlendMigrationNotice)
    }

    /// Retry the original read first. Only undecodable JSON can be reset,
    /// and only after the user requests recovery and a backup reads back.
    public func recoverHistory() -> URL? {
        guard historyLoadFailed else { return nil }
        return loadHistory(allowBackup: true)
    }

    @discardableResult
    private func loadHistory(allowBackup: Bool = false) -> URL? {
        var backup: URL?
        do {
            let stored = try history?.read()
            let data = stored ?? defaults.data(forKey: Keys.recentDrops)
            let records: [DropRecord]
            do {
                records = try data.map { try JSONDecoder().decode([DropRecord].self, from: $0) } ?? []
            } catch let error as DecodingError {
                guard allowBackup, let history, let data else { throw error }
                backup = try history.backUp(data)
                records = []
            }
            historyLoadFailed = false
            recentDrops = records
            historyError = nil
            if records.contains(where: { $0.status == .uploading }) {
                markInFlightDropsInterrupted()
            } else if history != nil, (stored == nil && data != nil) || backup != nil {
                try saveHistory(records)
            }
        } catch {
            historyLoadFailed = true
            historyError = "Could not load Drops. \(error.localizedDescription)"
        }
        return backup
    }

    public var isSignedInToOS: Bool {
        guard !oauthAccessToken.isEmpty, let base = OAuthClient.normalizeBaseURL(osBaseURL) else { return false }
        return OAuthClient.validateSameOriginEndpoint(discoveredDropsEndpoint, baseURL: base) != nil
    }

    public var activeEndpointURL: String {
        switch authMode {
        case .laravelOS: return discoveredDropsEndpoint
        case .customWebhook: return endpointURL
        }
    }

    public var activeDestinationLabel: String {
        switch authMode {
        case .laravelOS:
            return "Inbox"
        case .customWebhook:
            return route.label
        }
    }

    public var endpointHostLabel: String {
        let raw = activeEndpointURL
        guard let url = WebhookSigner.validateEndpoint(raw), let host = url.host else {
            return authMode == .laravelOS ? "Sign in" : "Unconfigured"
        }
        if authMode == .laravelOS && !workspaceName.isEmpty {
            return workspaceName
        }
        return host
    }

    public var isConfigured: Bool {
        switch authMode {
        case .laravelOS:
            return isSignedInToOS
        case .customWebhook:
            return signingKeyAvailable && WebhookSigner.validateEndpoint(endpointURL) != nil
        }
    }

    @discardableResult
    public func applyOAuthSignIn(_ result: OAuthSignInResult) -> Bool {
        // Persist token to Keychain FIRST; never commit account metadata if persistence fails.
        guard writeSecretToKeychain(result.accessToken, account: Keys.oauthTokenAccount) else {
            return false
        }
        oauthAccessToken = result.accessToken

        authMode = .laravelOS
        osBaseURL = result.baseURL
        oauthRevocationEndpoint = result.revocationEndpoint
        oauthClientID = result.clientID
        applyAccountSnapshot(result.account)
        return true
    }

    @discardableResult
    public func updateSigningKey(_ newKey: String) -> Bool {
        guard writeSecretToKeychain(newKey, account: Keys.signingKeyAccount) else {
            return false
        }
        signingKeyAvailable = true
        signingKey = newKey
        return true
    }

    public func reloadSigningKey() {
        do {
            signingKey = try keychain.readSecret(account: Keys.signingKeyAccount) ?? ""
            signingKeyAvailable = true
            keychainErrors[Keys.signingKeyAccount] = nil
        } catch {
            signingKeyAvailable = false
            keychainErrors[Keys.signingKeyAccount] = error.localizedDescription
        }
    }

    public func applyAccountSnapshot(_ snapshot: OSAccountSnapshot) {
        defaults.set(snapshot.userID, forKey: Keys.userID)
        defaults.set(snapshot.workspaceID, forKey: Keys.workspaceID)
        accountName = snapshot.userName
        accountEmail = snapshot.userEmail
        workspaceName = snapshot.workspaceName
        discoveredDropsEndpoint = snapshot.dropsEndpoint
    }

    @discardableResult
    public func clearOAuthSession() -> Bool {
        let deleted = writeSecretToKeychain("", account: Keys.oauthTokenAccount)
        oauthAccessToken = ""
        defaults.removeObject(forKey: Keys.userID)
        defaults.removeObject(forKey: Keys.workspaceID)
        oauthRevocationEndpoint = ""
        oauthClientID = ""
        accountEmail = ""
        accountName = ""
        workspaceName = ""
        discoveredDropsEndpoint = ""
        return deleted
    }

    private var currentAccount: DropAccount? {
        guard authMode == .laravelOS else { return nil }
        let userID = defaults.string(forKey: Keys.userID)
        let workspaceID = defaults.string(forKey: Keys.workspaceID)
        return DropAccount(
            email: userID == nil ? accountEmail : "",
            workspace: workspaceID == nil ? workspaceName : "",
            registration: userID == nil && accountEmail.isEmpty ? oauthClientID : nil,
            userID: userID, workspaceID: workspaceID
        )
    }

    public func makeQueuedDropJob(
        for sourceURL: URL, displayFilename: String? = nil, id: UUID = UUID()
    ) -> QueuedDropJob? {
        guard isConfigured else { return nil }
        return QueuedDropJob(
            id: id, sourceURL: sourceURL, displayFilename: displayFilename, endpointURL: activeEndpointURL,
            auth: authMode == .laravelOS ? .bearer(oauthAccessToken) : .hmacSecret(signingKey),
            routeHeader: authMode == .laravelOS ? nil : route.headerValue,
            destinationLabel: activeDestinationLabel, hostLabel: endpointHostLabel,
            authMode: authMode, account: currentAccount
        )
    }

    /// Routes stay pinned to the drop. Changes of account or credentials require a manual retry.
    public func canStart(_ job: QueuedDropJob) -> Bool {
        guard isConfigured, job.authMode == authMode, job.endpointURL == activeEndpointURL,
              job.account == currentAccount else { return false }
        switch job.auth {
        case .bearer(let token): return token == oauthAccessToken
        case .hmacSecret(let key): return key == signingKey
        }
    }

    public func acceptDrops(_ items: [DroppedFileItem]) throws -> [QueuedDropJob] {
        guard !historyLoadFailed else {
            throw DropUploadError.transportFailure("Recover your drop history in Settings before adding files.")
        }
        guard isConfigured else { throw DropUploadError.invalidEndpoint }
        var jobs: [QueuedDropJob] = []
        do {
            for item in items {
                let id = UUID()
                let source: URL
                let name: String
                switch item {
                case .file(let url):
                    source = url
                    name = url.lastPathComponent
                case .png(let data):
                    guard let history, !data.isEmpty else {
                        throw DropUploadError.transportFailure("Could not save the dropped image.")
                    }
                    source = try history.storeImage(data, id: id)
                    name = "dropped-image-\(Date.now.formatted(.iso8601).replacingOccurrences(of: ":", with: ""))-\(id.uuidString.prefix(8)).png"
                }
                guard let job = makeQueuedDropJob(for: source, displayFilename: name, id: id) else {
                    throw DropUploadError.invalidEndpoint
                }
                jobs.append(job)
            }
            try saveHistory(jobs.reversed().map(\.record) + recentDrops)
            return jobs
        } catch {
            for job in jobs {
                history?.discardImage(id: job.id, sourcePath: job.sourceURL.path)
            }
            throw error
        }
    }

    public func makeRetryJob(for record: DropRecord) -> (job: QueuedDropJob?, error: String?) {
        guard record.status == .failed, let sourcePath = record.sourcePath else {
            return (nil, "Original file path is unavailable.")
        }
        guard FileManager.default.fileExists(atPath: sourcePath) else {
            return (nil, "Original file no longer exists on disk.")
        }
        guard isConfigured else {
            return (nil, "Configure or sign in to a destination first.")
        }
        guard record.authMode == authMode, record.endpointURL == activeEndpointURL,
              record.account == currentAccount else {
            return (nil, "Return to the original account and endpoint or drop the file again.")
        }
        // A nil header is a recorded Auto route. Never fill it from current preferences.
        let job = QueuedDropJob(
            id: record.id, sourceURL: URL(fileURLWithPath: sourcePath),
            displayFilename: record.filename, endpointURL: activeEndpointURL,
            auth: authMode == .laravelOS ? .bearer(oauthAccessToken) : .hmacSecret(signingKey),
            routeHeader: record.routeHeader, destinationLabel: record.routeLabel,
            hostLabel: endpointHostLabel, authMode: authMode, account: record.account
        )
        return (job, nil)
    }

    public func legacyRetryConfirmation(for record: DropRecord) -> LegacyRetryConfirmation? {
        guard record.status == .failed, record.account == nil, record.authMode == .laravelOS,
              record.routeHeader == nil || record.routeHeader == "inbox",
              record.endpointURL == activeEndpointURL, authMode == .laravelOS, isConfigured,
              let account = currentAccount, !accountEmail.isEmpty,
              let path = record.sourcePath, FileManager.default.fileExists(atPath: path) else { return nil }
        return LegacyRetryConfirmation(
            record: record, email: accountEmail, workspace: workspaceName, server: osBaseURL, account: account
        )
    }

    public func acceptRetry(
        _ record: DropRecord, confirming confirmation: LegacyRetryConfirmation? = nil
    ) throws -> QueuedDropJob {
        guard let index = recentDrops.firstIndex(where: { $0.id == record.id && $0.status == .failed }) else {
            throw DropUploadError.transportFailure("This drop is no longer available to retry.")
        }
        var records = recentDrops
        if let confirmation {
            guard confirmation == legacyRetryConfirmation(for: records[index]) else {
                throw DropUploadError.transportFailure("The drop or account changed. Review the destination and retry.")
            }
            records[index].account = confirmation.account
        }
        let (job, message) = makeRetryJob(for: records[index])
        guard let job else { throw DropUploadError.transportFailure(message ?? "Cannot retry drop.") }
        records[index].status = .uploading
        records[index].statusDetail = nil
        try saveHistory(records)
        return job
    }

    public func savedRetryImage(for record: DropRecord) -> URL? {
        guard record.status == .failed else { return nil }
        return history?.savedImage(for: record)
    }

    /// Keep prepared metadata in the UI and persist it with the terminal state.
    public func notePreparedPayload(id: UUID, filename: String, byteCount: Int64) {
        guard let index = recentDrops.firstIndex(where: { $0.id == id && $0.status == .uploading }) else { return }
        var record = recentDrops[index]
        record.filename = filename
        record.byteSize = byteCount
        let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
        record.fileExtension = ext.isEmpty ? "file" : ext
        recentDrops[index] = record
    }

    public func addOrUpdateDrop(_ record: DropRecord) {
        var records = recentDrops
        if let idx = records.firstIndex(where: { $0.id == record.id }) {
            records[idx] = record
        } else {
            records.insert(record, at: 0)
        }
        persistChanges(records)
        if record.status == .delivered, historyError == nil {
            history?.discardImage(id: record.id, sourcePath: record.sourcePath)
        }
    }

    public func markInFlightDropsInterrupted(reason: String = "Interrupted. Check delivery before retrying.") {
        var records = recentDrops
        for i in records.indices where records[i].status == .uploading {
            records[i].status = .failed
            records[i].statusDetail = reason
        }
        if records != recentDrops { persistChanges(records) }
    }

    public func clearHistory() {
        let cleared = recentDrops.filter { $0.status != .uploading }
        do {
            try saveHistory(recentDrops.filter { $0.status == .uploading })
            for record in cleared {
                history?.discardImage(id: record.id, sourcePath: record.sourcePath)
            }
        } catch {
            historyError = error.localizedDescription
        }
    }

    private func persistChanges(_ records: [DropRecord]) {
        do {
            try saveHistory(records)
        } catch {
            // Delivery already happened. Reflect reality even if we can't save the result.
            recentDrops = DropHistory.retained(records)
            historyError = "Could not save Drops. \(error.localizedDescription)"
        }
    }

    private func saveHistory(_ records: [DropRecord]) throws {
        guard !historyLoadFailed else {
            throw DropUploadError.transportFailure(historyError ?? "Could not load Drops.")
        }
        let retained = DropHistory.retained(records)
        if let history {
            try history.save(retained)
            defaults.removeObject(forKey: Keys.recentDrops)
        } else {
            defaults.set(try JSONEncoder().encode(retained), forKey: Keys.recentDrops)
        }
        recentDrops = retained
        historyError = nil
    }

    // A display's numeric ID can change when it reconnects. Keep offsets in
    // AppKit points relative to that display, independent of the main screen.
    private func positionKey(_ displayID: UInt32) -> String {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else {
            return "id-\(displayID)"
        }
        return CFUUIDCreateString(nil, uuid) as String
    }

    public func position(displayID: UInt32?, screenFrame: CGRect) -> WellPosition {
        if let displayID, let saved = positions[positionKey(displayID)] { return saved }
        // Older releases saved only one position. An untagged global point
        // belongs to the screen that contains it, never all connected screens.
        if let x = customOriginX, let y = customOriginY {
            if let customDisplayID, customDisplayID == displayID,
               defaults.object(forKey: Keys.displayOffsetX) != nil,
               defaults.object(forKey: Keys.displayOffsetY) != nil {
                return WellPosition(corner: corner, offset: CGPoint(
                    x: defaults.double(forKey: Keys.displayOffsetX), y: defaults.double(forKey: Keys.displayOffsetY)
                ))
            }
            let onThisScreen = customDisplayID.map { $0 == displayID } ?? screenFrame.contains(CGPoint(x: x, y: y))
            if onThisScreen {
                return WellPosition(corner: corner, offset: CGPoint(x: x - screenFrame.minX, y: y - screenFrame.minY))
            }
        }
        return WellPosition(corner: corner, offset: nil)
    }

    public func selectCorner(_ corner: DropCorner, displayID: UInt32) {
        positions[positionKey(displayID)] = WellPosition(corner: corner, offset: nil)
    }

    public func saveCustomOrigin(_ origin: CGPoint, displayID: UInt32?, screenFrame: CGRect) {
        if let displayID {
            let center = CGPoint(x: origin.x + widgetSize / 2, y: origin.y + widgetSize / 2)
            positions[positionKey(displayID)] = WellPosition(
                corner: DropCorner.nearest(to: center, in: screenFrame),
                offset: CGPoint(x: origin.x - screenFrame.minX, y: origin.y - screenFrame.minY)
            )
            return
        }
        customOriginX = origin.x
        customOriginY = origin.y
        customDisplayID = displayID
        defaults.set(origin.x - screenFrame.minX, forKey: Keys.displayOffsetX)
        defaults.set(origin.y - screenFrame.minY, forKey: Keys.displayOffsetY)
    }

    public func windowFrame(displayID: UInt32?, screenFrame: CGRect, visibleFrame: CGRect) -> CGRect {
        let size = CGFloat(widgetSize)
        let saved = position(displayID: displayID, screenFrame: screenFrame)
        guard let offset = saved.offset else {
            return saved.corner.windowFrame(size: size, inset: CGFloat(cornerInset), in: visibleFrame)
        }
        let x = screenFrame.minX + offset.x
        let y = screenFrame.minY + offset.y
        let clampedX = max(visibleFrame.minX, min(visibleFrame.maxX - size, x))
        let clampedY = max(visibleFrame.minY, min(visibleFrame.maxY - size, y))
        return CGRect(x: round(clampedX), y: round(clampedY), width: round(size), height: round(size))
    }

    public func clearCustomOrigin() {
        positions.removeAll()
        defaults.removeObject(forKey: Keys.displayOffsetX)
        defaults.removeObject(forKey: Keys.displayOffsetY)
        customOriginX = nil
        customOriginY = nil
        customDisplayID = nil
    }

    private func writeSecretToKeychain(_ value: String, account: String) -> Bool {
        do {
            if value.isEmpty {
                try keychain.deleteSecret(account: account)
            } else {
                try keychain.saveSecret(value, account: account)
            }
            keychainErrors[account] = nil
            return true
        } catch {
            keychainErrors[account] = error.localizedDescription
            return false
        }
    }
}
