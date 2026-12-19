import Foundation
import CoreGraphics

public enum DropCorner: String, CaseIterable, Codable, Identifiable {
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

public enum WindowLayerMode: String, CaseIterable, Codable, Identifiable {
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
        case .floating: return "Always visible above windows"
        case .autoFloat: return "Rests on desktop; rises when dragging files"
        case .desktop: return "Pinned directly to your desktop wallpaper"
        }
    }
}

public enum BackdropMode: String, CaseIterable, Codable, Identifiable {
    case snapshotAll = "snapshot_all"
    case snapshotWallpaper = "snapshot_wallpaper"
    case directWallpaper = "direct_wallpaper"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .snapshotAll: return "Behind"
        case .snapshotWallpaper: return "Wallpaper"
        case .directWallpaper: return "Direct File"
        }
    }

    public var subtitle: String {
        switch self {
        case .snapshotAll: return "One-shot backdrop behind widget (zero recording dot)"
        case .snapshotWallpaper: return "One-shot wallpaper layer (supports Aerials & dynamic)"
        case .directWallpaper: return "Reads wallpaper file directly (no permission needed)"
        }
    }
}

public enum AuthMode: String, CaseIterable, Codable, Identifiable {
    case laravelOS = "laravel_os"
    case customWebhook = "custom_webhook"

    public var id: String { rawValue }
}

public enum DropRoute: String, CaseIterable, Codable, Identifiable {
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

public struct DropRecord: Identifiable, Codable, Equatable {
    public enum Status: String, Codable {
        case uploading
        case delivered
        case failed
    }

    public let id: UUID
    public let filename: String
    public let byteSize: Int64
    public let fileExtension: String
    public let routeLabel: String
    public let timestamp: Date
    public var status: Status
    public var statusDetail: String?
    public let sourcePath: String?

    public init(
        id: UUID = UUID(),
        filename: String,
        byteSize: Int64,
        fileExtension: String,
        routeLabel: String,
        timestamp: Date = Date(),
        status: Status,
        statusDetail: String? = nil,
        sourcePath: String? = nil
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
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: max(0, byteSize), countStyle: .file)
    }
}

public final class DropPreferences: ObservableObject {
    private let defaults: UserDefaults
    private let keychain: SecretStore

    @Published public var authMode: AuthMode {
        didSet { defaults.set(authMode.rawValue, forKey: Keys.authMode) }
    }
    @Published public var osBaseURL: String {
        didSet { defaults.set(osBaseURL, forKey: Keys.osBaseURL) }
    }
    @Published public var oauthAccessToken: String {
        didSet {
            if oauthAccessToken.isEmpty {
                try? keychain.deleteSecret(account: Keys.oauthTokenAccount)
            } else {
                try? keychain.saveSecret(oauthAccessToken, account: Keys.oauthTokenAccount)
            }
        }
    }
    @Published public var oauthRevocationEndpoint: String {
        didSet { defaults.set(oauthRevocationEndpoint, forKey: Keys.oauthRevocationEndpoint) }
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
            if signingKey.isEmpty {
                try? keychain.deleteSecret(account: Keys.signingKeyAccount)
            } else {
                try? keychain.saveSecret(signingKey, account: Keys.signingKeyAccount)
            }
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
        self.oauthAccessToken = (try? keychain.readSecret(account: Keys.oauthTokenAccount)) ?? ""
        self.oauthRevocationEndpoint = defaults.string(forKey: Keys.oauthRevocationEndpoint) ?? ""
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
        self.signingKey = (try? keychain.readSecret(account: Keys.signingKeyAccount)) ?? ""
        self.route = DropRoute(rawValue: defaults.string(forKey: Keys.route) ?? "") ?? .auto
        self.corner = DropCorner(rawValue: defaults.string(forKey: Keys.corner) ?? "") ?? .topRight

        if defaults.object(forKey: Keys.customX) != nil, defaults.object(forKey: Keys.customY) != nil {
            self.customOriginX = defaults.double(forKey: Keys.customX)
            self.customOriginY = defaults.double(forKey: Keys.customY)
        } else {
            self.customOriginX = nil
            self.customOriginY = nil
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
            self.recentDrops = decoded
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

    public func applyOAuthSignIn(_ result: OAuthSignInResult) {
        authMode = .laravelOS
        osBaseURL = result.baseURL
        oauthAccessToken = result.accessToken
        oauthRevocationEndpoint = result.revocationEndpoint
        applyAccountSnapshot(result.account)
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

    public func clearOAuthSession() {
        oauthAccessToken = ""
        oauthRevocationEndpoint = ""
        accountEmail = ""
        accountName = ""
        workspaceName = ""
        discoveredDropsEndpoint = ""
        discoveredDestinations = [DropDestination(id: "inbox", label: "Inbox", isDefault: true)]
        selectedDestinationID = "inbox"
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

    public func clearCustomOrigin() {
        customOriginX = nil
        customOriginY = nil
    }

    private func persistRecentDrops() {
        let storable = recentDrops.filter { $0.status != .uploading }
        if let encoded = try? JSONEncoder().encode(Array(storable.prefix(40))) {
            defaults.set(encoded, forKey: Keys.recentDrops)
        }
    }
}
