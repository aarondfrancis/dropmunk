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

public enum WindowLayerMode: String, CaseIterable, Codable, Sendable {
    case autoFloat = "auto_float"
    case desktop = "desktop"

    public func floats(draggingFiles: Bool) -> Bool {
        self == .autoFloat && draggingFiles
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
    case s3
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
    public static let widgetSizeRange = 48.0...220.0
    public static let cornerInsetRange = 0.0...56.0
    public static let depthRange = 0.0...1.8

    public struct WellPosition: Codable, Equatable, Sendable {
        public let corner: DropCorner
        public let offset: CGPoint?

        // AppKit stores the lower-left origin. Keep the distance to the two
        // nearest edges constant when the panel shrinks or grows.
        fileprivate func resized(by delta: CGFloat) -> Self {
            guard var offset else { return self }
            if corner.isRight { offset.x -= delta }
            if corner.isTop { offset.y -= delta }
            return Self(corner: corner, offset: offset)
        }
    }

    private let defaults: UserDefaults
    @Published var destinationStore: DestinationStore {
        didSet { destinations = destinationStore.resolveDestinations() }
    }
    public private(set) var destinations: [DropDestination]
    private let history: DropHistory?
    private let journalWriter = DispatchQueue(label: "app.dropmunk.journal", qos: .userInitiated)
    private var journalRevision: UInt64 = 0
    // Until a delivery is durable, the old journal still needs its retry copy.
    private var pendingCleanup: [UUID: DropRecord] = [:]
    public private(set) var historyLoadFailed = false
    @Published public private(set) var historyError: String?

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
        didSet {
            guard widgetSize != oldValue else { return }
            let resized = positions.mapValues { $0.resized(by: widgetSize - oldValue) }
            if resized != positions { positions = resized }
            defaults.set(widgetSize, forKey: Keys.widgetSize)
        }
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

    @Published public var chewingSounds: Bool {
        didSet { defaults.set(chewingSounds, forKey: Keys.chewingSounds) }
    }
    @Published public private(set) var recentDrops: [DropRecord] = []

    private enum Keys {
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
        static let chewingSounds = "osdrop.chewingSounds"
        static let recentDrops = "osdrop.recentDrops"
    }

    public init(
        defaults: UserDefaults = .standard,
        keychain: SecretStore = KeychainSecretStore(),
        historyDirectory: URL? = nil,
        deferMigration: Bool = false
    ) {
        self.history = historyDirectory.map(DropHistory.init)
        self.defaults = defaults
        let store = DestinationStore(defaults: defaults, keychain: keychain, deferMigration: deferMigration)
        self.destinationStore = store
        self.destinations = store.resolveDestinations()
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

        // Zero is a valid depth. double(forKey:) also returns zero for a missing key.
        func savedValue(_ key: String, in range: ClosedRange<Double>) -> Double? {
            guard let value = (defaults.object(forKey: key) as? NSNumber)?.doubleValue,
                  range.contains(value) else { return nil }
            return value
        }

        self.widgetSize = savedValue(Keys.widgetSize, in: Self.widgetSizeRange) ?? 148

        self.cornerInset = savedValue(Keys.cornerInset, in: Self.cornerInsetRange) ?? 24

        self.gravity = savedValue(Keys.gravity, in: Self.depthRange) ?? 1.0

        self.ambientSpeed = defaults.object(forKey: Keys.ambientSpeed) != nil
            ? defaults.double(forKey: Keys.ambientSpeed)
            : 1.0

        let savedLayer = defaults.string(forKey: Keys.windowLayer)
        self.windowLayer = savedLayer.flatMap(WindowLayerMode.init(rawValue:)) ?? .autoFloat
        if savedLayer == "floating" {
            // Retire Always while keeping the existing storage format for older builds.
            defaults.set(WindowLayerMode.autoFloat.rawValue, forKey: Keys.windowLayer)
        }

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
        self.chewingSounds = defaults.bool(forKey: Keys.chewingSounds)

        loadHistory(deferMigration: deferMigration)
    }

    public func dismissBlendMigrationNotice() {
        guard showBlendMigrationNotice else { return }
        showBlendMigrationNotice = false
        defaults.removeObject(forKey: Keys.showBlendMigrationNotice)
    }

    public func recoverDestinations() throws -> URL {
        guard let history else { throw DestinationError.invalidCatalog }
        return try destinationStore.recover(using: history)
    }

    /// Retry the original read first. Only undecodable JSON can be reset,
    /// and only after the user requests recovery and a backup reads back.
    public func recoverHistory() -> URL? {
        guard historyLoadFailed else { return nil }
        return loadHistory(allowBackup: true)
    }

    @discardableResult
    private func loadHistory(allowBackup: Bool = false, deferMigration: Bool = false) -> URL? {
        var backup: URL?
        do {
            let stored = try history?.read()
            let data = stored ?? defaults.data(forKey: Keys.recentDrops)
            var records: [DropRecord]
            do {
                records = try data.map { try JSONDecoder().decode([DropRecord].self, from: $0) } ?? []
            } catch let error as DecodingError {
                guard allowBackup, let history, let data else { throw error }
                backup = try history.backUp(data)
                records = []
            }
            var redacted = false
            for index in records.indices where records[index].redactSensitiveFields() { redacted = true }
            historyLoadFailed = false
            recentDrops = records
            historyError = nil
            if records.contains(where: { $0.status == .uploading }) {
                markInFlightDropsInterrupted(persist: !deferMigration)
            } else if !deferMigration && (redacted || (history != nil && ((stored == nil && data != nil) || backup != nil))) {
                try saveHistory(records)
            }
        } catch {
            historyLoadFailed = true
            historyError = "Could not load Drops. \(error.localizedDescription)"
        }
        return backup
    }

    public func acceptDrops(
        _ items: [DroppedFileItem], to destinationID: DropDestinationID? = nil
    ) throws -> [QueuedDropJob] {
        guard !historyLoadFailed else {
            throw DropUploadError.transportFailure("Recover your drop history in Settings before adding files.")
        }
        guard let targetID = destinationID ?? defaultDestinationID, let target = destination(targetID),
              target.isAvailable else { throw DropUploadError.invalidEndpoint }
        var jobs: [QueuedDropJob] = []
        var images: [(UUID, URL)] = []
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
                    images.append((id, source))
                    name = "dropped-image-\(Date.now.formatted(.iso8601).replacingOccurrences(of: ":", with: ""))-\(id.uuidString.prefix(8)).png"
                }
                guard let job = queuedJob(for: source, displayFilename: name, id: id, target: target) else {
                    throw DropUploadError.invalidEndpoint
                }
                jobs.append(job)
            }
            try saveHistory(jobs.reversed().map(\.record) + recentDrops)
            return jobs
        } catch {
            for (id, url) in images {
                history?.discardImage(id: id, sourcePath: url.path)
            }
            throw error
        }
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
            records[index].destinationID = confirmation.destinationID
        }
        let (job, message) = makeRetryJob(for: records[index])
        guard let job else { throw DropUploadError.transportFailure(message ?? "Cannot retry drop.") }
        records[index].destinationID = job.destinationID
        records[index].account = job.account
        records[index].sourceLabel = job.hostLabel
        records[index].endpointFingerprint = DropDestination.fingerprint(job.endpointURL)
        records[index].status = .uploading
        records[index].statusDetail = nil
        records[index].source = job.source
        records[index].objectKey = job.objectKey
        records[index].naming = job.record.naming
        let retried = records.remove(at: index)
        records.insert(retried, at: 0)
        try saveHistory(records)
        return job
    }

    public func savedRetryImage(for record: DropRecord) -> URL? {
        guard record.status == .failed else { return nil }
        return history?.savedImage(for: record)
    }

    public func savedRetryPayload(for record: DropRecord) -> URL? {
        guard record.status == .failed else { return nil }
        return history?.savedPayload(for: record)
    }

    public func keepArchive(_ staged: URL, filename: String, id: UUID) async throws {
        guard let history else { return }
        let saved = try await history.storeArchive(staged, id: id)
        do {
            try Task.checkCancellation()
            guard let index = recentDrops.firstIndex(where: { $0.id == id && $0.status == .uploading }) else {
                throw CancellationError()
            }
            var records = recentDrops
            let source = try UploadSource.read(saved)
            records[index].originalFolderPath = records[index].sourcePath
            records[index].sourcePath = saved.path
            records[index].source = source
            records[index].filename = filename
            records[index].fileExtension = "zip"
            records[index].byteSize = source.size
            try saveHistory(records)
        } catch {
            try? FileManager.default.removeItem(at: saved)
            throw error
        }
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

    public var failedDropSummary: String? {
        var failed = 0
        var bytes: Int64 = 0
        for record in recentDrops where record.status == .failed {
            failed += 1
            if record.sourcePath != nil, history?.savedPayload(for: record) != nil {
                bytes += record.source?.size ?? max(record.byteSize, 0)
            }
        }
        guard failed > 0 else { return nil }
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return bytes > 0 ? "\(failed) failed · \(size) saved" : "\(failed) failed"
    }

    /// Publish the result immediately. Only the writer touches the on-disk
    /// journal. An intervening drop or Clear History can supersede this write.
    public func finishDrop(_ result: DropRecord) async {
        guard let history else { return addOrUpdateDrop(result) }
        guard !historyLoadFailed,
              let index = recentDrops.firstIndex(where: { $0.id == result.id && $0.status == .uploading }) else { return }
        var record = result
        if record.status == .delivered, let folder = record.originalFolderPath {
            // The retry ZIP is about to go away. Show the original in Finder.
            record.sourcePath = folder
            record.originalFolderPath = nil
            record.source = nil
        }
        record.redactSensitiveFields()
        recentDrops[index] = record
        if record.status == .delivered {
            if history.savedPayload(for: result) != nil { pendingCleanup[result.id] = result }
            recentDrops = DropHistory.retained(recentDrops)
        }
        journalRevision &+= 1
        let revision = journalRevision
        let records = recentDrops
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                journalWriter.async {
                    continuation.resume(with: Result { try history.save(records) })
                }
            }
            if revision == journalRevision {
                historyError = nil
                discardDeliveredCopies(in: history)
            }
        } catch {
            guard revision == journalRevision else { return }
            historyError = "Could not save Drops. \(error.localizedDescription)"
        }
    }

    public func addOrUpdateDrop(_ record: DropRecord) {
        var record = record
        record.redactSensitiveFields()
        var records = recentDrops
        if let idx = records.firstIndex(where: { $0.id == record.id }) {
            records[idx] = record
        } else {
            records.insert(record, at: 0)
        }
        persistChanges(records)
        if record.status == .delivered, historyError == nil {
            history?.discardPayload(for: record)
        }
    }

    public func markInFlightDropsInterrupted(
        reason: String = "Interrupted. Check delivery before retrying.", persist: Bool = true
    ) {
        var records = recentDrops
        for i in records.indices where records[i].status == .uploading {
            records[i].status = .failed
            records[i].statusDetail = reason
        }
        guard records != recentDrops else { return }
        if persist { persistChanges(records) }
        else { recentDrops = records }
    }

    public func clearHistory() {
        let cleared = recentDrops.filter { $0.status != .uploading }
        do {
            try saveHistory(recentDrops.filter { $0.status == .uploading })
            for record in cleared {
                history?.discardPayload(for: record)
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

    private func discardDeliveredCopies(in history: DropHistory) {
        for record in pendingCleanup.values { history.discardPayload(for: record) }
        pendingCleanup.removeAll()
    }

    private func saveHistory(_ records: [DropRecord]) throws {
        guard !historyLoadFailed else {
            throw DropUploadError.transportFailure(historyError ?? "Could not load Drops.")
        }
        let retained = DropHistory.retained(records)
        if let history {
            // Finder requires a durable acceptance result before returning from performDragOperation.
            try journalWriter.sync { try history.save(retained) }
            journalRevision &+= 1
            discardDeliveredCopies(in: history)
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

}
