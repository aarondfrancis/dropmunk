import Foundation
import CoreGraphics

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

    /// Backwards-compatible helper mapping `windowFrame` into the full display texture.
    public static func normalizedDisplayRect(windowFrame: CGRect, screenFrame: CGRect) -> SIMD4<Float> {
        normalizedRect(windowFrame: windowFrame, screenFrame: screenFrame, inCaptureRect: nil)
    }
}

public enum WindowLayerMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case floating = "floating"
    case autoFloat = "auto_float"
    case desktop = "desktop"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .floating: return "Floating"
        case .autoFloat: return "Auto-Float"
        case .desktop: return "Desktop"
        }
    }

    public var subtitle: String {
        switch self {
        case .floating: return "Always stays above all other windows."
        case .autoFloat: return "Rests on desktop; floats up when dragging files."
        case .desktop: return "Stays pinned to your desktop behind windows."
        }
    }
}

public enum BackdropMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case snapshotAll = "snapshot_all"
    case snapshotWallpaper = "snapshot_wallpaper"
    case directWallpaper = "direct_wallpaper"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .snapshotAll: return "Behind"
        case .snapshotWallpaper: return "Wallpaper"
        case .directWallpaper: return "File"
        }
    }

    public var subtitle: String {
        switch self {
        case .snapshotAll: return "Bends windows and wallpaper behind the well."
        case .snapshotWallpaper: return "Bends your desktop wallpaper only."
        case .directWallpaper: return "Reads wallpaper file directly (no permission)."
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

public struct DropRecord: Identifiable, Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case uploading
        case delivered
        case failed
    }

    public let id: UUID
    public var filename: String
    public var byteSize: Int64
    public var fileExtension: String
    public let routeLabel: String
    public let timestamp: Date
    public var status: Status
    public var statusDetail: String?
    public let sourcePath: String?
    public let endpointURL: String?
    public let routeHeader: String?
    public let authMode: AuthMode?

    public init(
        id: UUID = UUID(),
        filename: String,
        byteSize: Int64,
        fileExtension: String,
        routeLabel: String,
        timestamp: Date = Date(),
        status: Status,
        statusDetail: String? = nil,
        sourcePath: String? = nil,
        endpointURL: String? = nil,
        routeHeader: String? = nil,
        authMode: AuthMode? = nil
    ) {
        self.id = id
        self.filename = filename
        self.byteSize = byteSize
        self.fileExtension = fileExtension
        self.routeLabel = routeLabel
        self.timestamp = timestamp
        self.status = status
        self.statusDetail = statusDetail
        self.sourcePath = sourcePath
        self.endpointURL = endpointURL
        self.routeHeader = routeHeader
        self.authMode = authMode
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: max(0, byteSize), countStyle: .file)
    }
}

/// Immutable snapshot of an accepted drop's source and destination captured at drop time
/// so later destination/account edits never misroute already-queued files.
public struct QueuedDropJob: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let sourceURL: URL
    public let displayFilename: String
    public let ownsTemporaryDirectory: URL?
    public let endpointURL: String
    public let auth: UploadAuth
    public let routeHeader: String?
    public let destinationLabel: String
    public let hostLabel: String
    public let authMode: AuthMode

    public init(
        id: UUID = UUID(),
        sourceURL: URL,
        displayFilename: String? = nil,
        ownsTemporaryDirectory: URL? = nil,
        endpointURL: String,
        auth: UploadAuth,
        routeHeader: String?,
        destinationLabel: String,
        hostLabel: String,
        authMode: AuthMode
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.displayFilename = displayFilename ?? sourceURL.lastPathComponent
        self.ownsTemporaryDirectory = ownsTemporaryDirectory
        self.endpointURL = endpointURL
        self.auth = auth
        self.routeHeader = routeHeader
        self.destinationLabel = destinationLabel
        self.hostLabel = hostLabel
        self.authMode = authMode
    }
}

@MainActor
public final class DropPreferences: ObservableObject {
    private let defaults: UserDefaults
    private let keychain: SecretStore
    private var suppressSecretPersistence = false

    @Published public var lastKeychainError: String?

    @Published public var authMode: AuthMode {
        didSet { defaults.set(authMode.rawValue, forKey: Keys.authMode) }
    }
    @Published public var osBaseURL: String {
        didSet { defaults.set(osBaseURL, forKey: Keys.osBaseURL) }
    }
    @Published public var oauthAccessToken: String {
        didSet {
            guard !suppressSecretPersistence else { return }
            _ = writeSecretToKeychain(oauthAccessToken, account: Keys.oauthTokenAccount)
        }
    }
    @Published public var oauthRevocationEndpoint: String {
        didSet { defaults.set(oauthRevocationEndpoint, forKey: Keys.oauthRevocationEndpoint) }
    }
    @Published public var oauthUserinfoEndpoint: String {
        didSet { defaults.set(oauthUserinfoEndpoint, forKey: Keys.oauthUserinfoEndpoint) }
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
    @Published public var discoveredDestinations: [DropDestination] {
        didSet {
            if let encoded = try? JSONEncoder().encode(discoveredDestinations) {
                defaults.set(encoded, forKey: Keys.discoveredDestinations)
            }
        }
    }
    @Published public var selectedDestinationID: String {
        didSet { defaults.set(selectedDestinationID, forKey: Keys.selectedDestinationID) }
    }

    @Published public var endpointURL: String {
        didSet { defaults.set(endpointURL, forKey: Keys.endpointURL) }
    }
    @Published public var signingKey: String {
        didSet {
            guard !suppressSecretPersistence else { return }
            _ = writeSecretToKeychain(signingKey, account: Keys.signingKeyAccount)
        }
    }
    @Published public var route: DropRoute {
        didSet { defaults.set(route.rawValue, forKey: Keys.route) }
    }
    @Published public var corner: DropCorner {
        didSet { defaults.set(corner.rawValue, forKey: Keys.corner) }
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
    @Published public var showMenuBarIcon: Bool {
        didSet { defaults.set(showMenuBarIcon, forKey: Keys.showMenuBarIcon) }
    }
    @Published public var recentDrops: [DropRecord] {
        didSet { persistRecentDrops() }
    }

    private enum Keys {
        static let authMode = "osdrop.authMode"
        static let osBaseURL = "osdrop.osBaseURL"
        static let oauthTokenAccount = "oauth-access-token"
        static let oauthRevocationEndpoint = "osdrop.oauthRevocationEndpoint"
        static let oauthUserinfoEndpoint = "osdrop.oauthUserinfoEndpoint"
        static let accountEmail = "osdrop.accountEmail"
        static let accountName = "osdrop.accountName"
        static let workspaceName = "osdrop.workspaceName"
        static let discoveredDropsEndpoint = "osdrop.discoveredDropsEndpoint"
        static let discoveredDestinations = "osdrop.discoveredDestinations"
        static let selectedDestinationID = "osdrop.selectedDestinationID"
        static let endpointURL = "osdrop.endpointURL"
        static let signingKeyAccount = "webhook-signing-key"
        static let route = "osdrop.route"
        static let corner = "osdrop.corner"
        static let customX = "osdrop.customOriginX"
        static let customY = "osdrop.customOriginY"
        static let customDisplayID = "osdrop.customDisplayID"
        static let widgetSize = "osdrop.widgetSize"
        static let cornerInset = "osdrop.cornerInset"
        static let gravity = "osdrop.gravity"
        static let ambientSpeed = "osdrop.ambientSpeed"
        static let windowLayer = "osdrop.windowLayer"
        static let backdropMode = "osdrop.backdropMode"
        static let showMenuBarIcon = "osdrop.showMenuBarIcon"
        static let recentDrops = "osdrop.recentDrops"
    }

    public init(defaults: UserDefaults = .standard, keychain: SecretStore = KeychainSecretStore()) {
        self.defaults = defaults
        self.keychain = keychain

        self.authMode = AuthMode(rawValue: defaults.string(forKey: Keys.authMode) ?? "") ?? .laravelOS
        self.osBaseURL = defaults.string(forKey: Keys.osBaseURL) ?? ""
        var initialKeychainError: String?
        do {
            self.oauthAccessToken = try keychain.readSecret(account: Keys.oauthTokenAccount) ?? ""
        } catch {
            self.oauthAccessToken = ""
            initialKeychainError = error.localizedDescription
        }
        self.oauthRevocationEndpoint = defaults.string(forKey: Keys.oauthRevocationEndpoint) ?? ""
        self.oauthUserinfoEndpoint = defaults.string(forKey: Keys.oauthUserinfoEndpoint) ?? ""
        self.accountEmail = defaults.string(forKey: Keys.accountEmail) ?? ""
        self.accountName = defaults.string(forKey: Keys.accountName) ?? ""
        self.workspaceName = defaults.string(forKey: Keys.workspaceName) ?? ""
        self.discoveredDropsEndpoint = defaults.string(forKey: Keys.discoveredDropsEndpoint) ?? ""
        if let data = defaults.data(forKey: Keys.discoveredDestinations),
           let decoded = try? JSONDecoder().decode([DropDestination].self, from: data),
           !decoded.isEmpty {
            self.discoveredDestinations = decoded
        } else {
            self.discoveredDestinations = [DropDestination(id: "inbox", label: "Inbox", isDefault: true)]
        }
        self.selectedDestinationID = defaults.string(forKey: Keys.selectedDestinationID) ?? "inbox"

        self.endpointURL = defaults.string(forKey: Keys.endpointURL) ?? ""
        do {
            self.signingKey = try keychain.readSecret(account: Keys.signingKeyAccount) ?? ""
        } catch {
            self.signingKey = ""
            initialKeychainError = initialKeychainError ?? error.localizedDescription
        }
        self.lastKeychainError = initialKeychainError
        self.route = DropRoute(rawValue: defaults.string(forKey: Keys.route) ?? "") ?? .auto
        self.corner = DropCorner(rawValue: defaults.string(forKey: Keys.corner) ?? "") ?? .topRight

        if defaults.object(forKey: Keys.customX) != nil, defaults.object(forKey: Keys.customY) != nil {
            self.customOriginX = defaults.double(forKey: Keys.customX)
            self.customOriginY = defaults.double(forKey: Keys.customY)
        } else {
            self.customOriginX = nil
            self.customOriginY = nil
        }
        if defaults.object(forKey: Keys.customDisplayID) != nil {
            let storedID = defaults.integer(forKey: Keys.customDisplayID)
            self.customDisplayID = storedID > 0 ? UInt32(storedID) : nil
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
        self.backdropMode = BackdropMode(rawValue: defaults.string(forKey: Keys.backdropMode) ?? "") ?? .snapshotAll
        self.showMenuBarIcon = defaults.bool(forKey: Keys.showMenuBarIcon)

        if let data = defaults.data(forKey: Keys.recentDrops),
           let decoded = try? JSONDecoder().decode([DropRecord].self, from: data) {
            // Reconcile any uploads that were interrupted by an abrupt exit or crash.
            let reconciled = decoded.map { rec -> DropRecord in
                guard rec.status == .uploading else { return rec }
                var copy = rec
                copy.status = .failed
                copy.statusDetail = "Interrupted before completion"
                return copy
            }
            self.recentDrops = reconciled
        } else {
            self.recentDrops = []
        }
    }

    public var isSignedInToOS: Bool {
        !oauthAccessToken.isEmpty && !discoveredDropsEndpoint.isEmpty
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
            return discoveredDestinations.first(where: { $0.id == selectedDestinationID })?.label ?? "Inbox"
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
            return isSignedInToOS && WebhookSigner.validateEndpoint(discoveredDropsEndpoint) != nil
        case .customWebhook:
            return WebhookSigner.validateEndpoint(endpointURL) != nil
        }
    }

    @discardableResult
    public func applyOAuthSignIn(_ result: OAuthSignInResult) -> Bool {
        // Persist token to Keychain FIRST; never commit account metadata if persistence fails.
        guard writeSecretToKeychain(result.accessToken, account: Keys.oauthTokenAccount) else {
            return false
        }
        suppressSecretPersistence = true
        oauthAccessToken = result.accessToken
        suppressSecretPersistence = false

        authMode = .laravelOS
        osBaseURL = result.baseURL
        oauthRevocationEndpoint = result.revocationEndpoint
        oauthUserinfoEndpoint = result.userinfoEndpoint
        applyAccountSnapshot(result.account)
        return true
    }

    @discardableResult
    public func updateSigningKey(_ newKey: String) -> Bool {
        guard writeSecretToKeychain(newKey, account: Keys.signingKeyAccount) else {
            return false
        }
        suppressSecretPersistence = true
        signingKey = newKey
        suppressSecretPersistence = false
        return true
    }

    public func applyAccountSnapshot(_ snapshot: OSAccountSnapshot) {
        accountName = snapshot.userName
        accountEmail = snapshot.userEmail
        workspaceName = snapshot.workspaceName
        discoveredDropsEndpoint = snapshot.dropsEndpoint
        discoveredDestinations = snapshot.destinations
        if !snapshot.destinations.contains(where: { $0.id == selectedDestinationID }) {
            selectedDestinationID = snapshot.destinations.first(where: { $0.isDefault == true })?.id
                ?? snapshot.destinations.first?.id
                ?? "inbox"
        }
    }

    @discardableResult
    public func clearOAuthSession() -> Bool {
        let deleted = writeSecretToKeychain("", account: Keys.oauthTokenAccount)
        suppressSecretPersistence = true
        oauthAccessToken = ""
        suppressSecretPersistence = false
        oauthRevocationEndpoint = ""
        oauthUserinfoEndpoint = ""
        accountEmail = ""
        accountName = ""
        workspaceName = ""
        discoveredDropsEndpoint = ""
        discoveredDestinations = [DropDestination(id: "inbox", label: "Inbox", isDefault: true)]
        selectedDestinationID = "inbox"
        return deleted
    }

    /// Captures an immutable snapshot of the active destination & credentials for a drop job.
    public func makeQueuedDropJob(
        for sourceURL: URL,
        displayFilename: String? = nil,
        ownsTemporaryDirectory: URL? = nil
    ) -> QueuedDropJob? {
        guard isConfigured else { return nil }
        let endpoint = activeEndpointURL
        let auth: UploadAuth
        let routeHeader: String?
        switch authMode {
        case .laravelOS:
            auth = .bearer(oauthAccessToken)
            routeHeader = selectedDestinationID
        case .customWebhook:
            auth = .hmacSecret(signingKey)
            routeHeader = route.headerValue
        }
        return QueuedDropJob(
            sourceURL: sourceURL,
            displayFilename: displayFilename,
            ownsTemporaryDirectory: ownsTemporaryDirectory,
            endpointURL: endpoint,
            auth: auth,
            routeHeader: routeHeader,
            destinationLabel: activeDestinationLabel,
            hostLabel: endpointHostLabel,
            authMode: authMode
        )
    }

    /// Creates a retry job targeting the drop's recorded destination when it matches the active auth mode.
    public func makeRetryJob(for record: DropRecord) -> (job: QueuedDropJob?, error: String?) {
        guard let sourcePath = record.sourcePath else {
            return (nil, "Original file path is unavailable.")
        }
        guard FileManager.default.fileExists(atPath: sourcePath) else {
            return (nil, "Original file no longer exists on disk.")
        }
        guard isConfigured else {
            return (nil, "Configure or sign in to a destination first.")
        }
        if let recordedMode = record.authMode, recordedMode != authMode {
            let expected = recordedMode == .laravelOS ? "Laravel OS" : "Custom Webhook"
            return (nil, "This drop targeted \(expected) — switch back or re-drop the file.")
        }
        if let recordedEndpoint = record.endpointURL, !recordedEndpoint.isEmpty, recordedEndpoint != activeEndpointURL {
            return (nil, "Destination endpoint changed since this drop failed — re-drop to send to the new endpoint.")
        }

        let auth: UploadAuth
        let routeHeader: String?
        switch authMode {
        case .laravelOS:
            auth = .bearer(oauthAccessToken)
            routeHeader = record.routeHeader ?? selectedDestinationID
        case .customWebhook:
            auth = .hmacSecret(signingKey)
            routeHeader = record.routeHeader ?? route.headerValue
        }

        let job = QueuedDropJob(
            sourceURL: URL(fileURLWithPath: sourcePath),
            displayFilename: record.filename,
            ownsTemporaryDirectory: nil,
            endpointURL: record.endpointURL ?? activeEndpointURL,
            auth: auth,
            routeHeader: routeHeader,
            destinationLabel: record.routeLabel,
            hostLabel: endpointHostLabel,
            authMode: record.authMode ?? authMode
        )
        return (job, nil)
    }

    public func addOrUpdateDrop(_ record: DropRecord) {
        if let idx = recentDrops.firstIndex(where: { $0.id == record.id }) {
            recentDrops[idx] = record
        } else {
            recentDrops.insert(record, at: 0)
            if recentDrops.count > 40 {
                recentDrops = Array(recentDrops.prefix(40))
            }
        }
    }

    public func markInFlightDropsInterrupted(reason: String = "Interrupted before completion") {
        var changed = false
        for i in recentDrops.indices where recentDrops[i].status == .uploading {
            recentDrops[i].status = .failed
            recentDrops[i].statusDetail = reason
            changed = true
        }
        if changed {
            persistRecentDrops()
        }
    }

    public func clearCustomOrigin() {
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
            lastKeychainError = nil
            return true
        } catch {
            lastKeychainError = error.localizedDescription
            return false
        }
    }

    private func persistRecentDrops() {
        if let encoded = try? JSONEncoder().encode(Array(recentDrops.prefix(40))) {
            defaults.set(encoded, forKey: Keys.recentDrops)
        }
    }
}
