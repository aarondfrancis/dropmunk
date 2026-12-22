import Foundation

public enum DroppedFileItem: Sendable {
    case file(URL)
    case png(Data)
}

/// Prefer stable profile IDs. Older profiles fall back to email or the original
/// client registration. Keep the workspace label for older journals.
public struct DropAccount: Codable, Equatable, Sendable {
    let email: String
    let workspace: String
    let registration: String?
    let userID: String?
    let workspaceID: String?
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
    public var objectKey: String?
    var naming: S3Filename?
    var source: UploadSource?
    var originalFolderPath: String?
    public internal(set) var sourcePath: String?
    public internal(set) var endpointURL: String?
    public let routeHeader: String?
    public let authMode: AuthMode?
    public internal(set) var destinationID: DropDestinationID?
    public internal(set) var endpointFingerprint: String?
    public internal(set) var sourceLabel: String?
    public internal(set) var account: DropAccount?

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
        authMode: AuthMode? = nil,
        destinationID: DropDestinationID? = nil,
        endpointFingerprint: String? = nil,
        sourceLabel: String? = nil,
        account: DropAccount? = nil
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
        self.destinationID = destinationID
        self.endpointFingerprint = endpointFingerprint
        self.sourceLabel = sourceLabel
        self.account = account
    }

    /// Webhook URLs in older journals can include capability tokens.
    @discardableResult
    mutating func redactSensitiveFields() -> Bool {
        // An HTTP error can echo a private URL, even in a JSON message.
        var changed = false
        if authMode != .s3, let detail = statusDetail, detail.hasPrefix("HTTP "),
           let code = Int(detail.dropFirst(5).prefix(3)), (100...599).contains(code) {
            statusDetail = "Server returned HTTP \(code)"
            changed = true
        }
        guard authMode == .customWebhook, let endpointURL else { return changed }
        if endpointFingerprint == nil { endpointFingerprint = DropDestination.fingerprint(endpointURL) }
        self.endpointURL = nil
        return true
    }

    public var formattedSize: String {
        byteSize < 0 ? "—" : ByteCountFormatter.string(fromByteCount: byteSize, countStyle: .file)
    }
}

/// Older Inbox records kept the endpoint but not the recipient. Bind the
/// user's confirmation to both the exact record and the account shown.
public struct LegacyRetryConfirmation: Identifiable, Equatable, Sendable {
    public var id: UUID { record.id }
    public let record: DropRecord
    public let email: String
    public let workspace: String
    public let server: String
    let account: DropAccount
    let destinationID: DropDestinationID
}

/// Immutable snapshot of an accepted drop's source and destination captured at drop time
/// so later destination/account edits never misroute already-queued files.
public struct QueuedDropJob: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let sourceURL: URL
    public let source: UploadSource?
    public let acceptedAt: Date
    public let objectKey: String?
    public let displayFilename: String
    public let endpointURL: String
    public let auth: UploadAuth
    public let routeHeader: String?
    public let destinationLabel: String
    public let hostLabel: String
    public let authMode: AuthMode
    public let destinationID: DropDestinationID?
    public let maxBytes: Int64?
    public let account: DropAccount?

    public init(
        id: UUID = UUID(),
        sourceURL: URL,
        source: UploadSource? = nil,
        acceptedAt: Date = .now,
        displayFilename: String? = nil,
        endpointURL: String,
        auth: UploadAuth,
        routeHeader: String?,
        destinationLabel: String,
        hostLabel: String,
        authMode: AuthMode,
        destinationID: DropDestinationID? = nil,
        maxBytes: Int64? = nil,
        account: DropAccount? = nil
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.source = source ?? (try? UploadSource.read(sourceURL))
        self.acceptedAt = acceptedAt
        self.displayFilename = displayFilename ?? sourceURL.lastPathComponent
        if case .s3(let settings) = auth {
            let name = self.displayFilename
            let payload = self.source?.directory == true && !name.hasSuffix(".zip") ? name + ".zip" : name
            self.objectKey = try? settings.objectKey(for: payload, date: acceptedAt, id: id)
        } else {
            self.objectKey = nil
        }
        self.endpointURL = endpointURL
        self.auth = auth
        self.routeHeader = routeHeader
        self.destinationLabel = destinationLabel
        self.hostLabel = hostLabel
        self.authMode = authMode
        self.destinationID = destinationID
        self.maxBytes = maxBytes
        self.account = account
    }
}

extension QueuedDropJob {
    var record: DropRecord {
        let ext = sourceURL.pathExtension.lowercased()
        var record = DropRecord(
            id: id, filename: displayFilename, byteSize: -1, fileExtension: ext.isEmpty ? "file" : ext,
            routeLabel: destinationLabel, timestamp: acceptedAt, status: .uploading, sourcePath: sourceURL.path,
            endpointURL: authMode == .laravelOS ? endpointURL : nil,
            routeHeader: routeHeader, authMode: authMode, destinationID: destinationID,
            endpointFingerprint: DropDestination.fingerprint(endpointURL), sourceLabel: hostLabel, account: account
        )
        record.source = source
        record.objectKey = objectKey
        if case .s3(let settings) = auth { record.naming = settings.filename }
        return record
    }
}

/// Dropmunk writes a small atomic journal before acknowledging each batch. Image-only
/// drags have no original URL, so keep a private copy until delivery or Clear History.
struct DropHistory: Sendable {
    private let directory: URL
    private var journal: URL { directory.appendingPathComponent("drops.json") }
    private var images: URL { directory.appendingPathComponent("Pending Images", isDirectory: true) }

    init(directory: URL) {
        self.directory = directory
    }

    func read() throws -> Data? {
        do {
            return try Data(contentsOf: journal)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    func backUp(_ data: Data, prefix: String = "drops", fileExtension: String = "json") throws -> URL {
        try createDirectory(directory)
        let url = directory.appendingPathComponent("\(prefix)-backup-\(UUID().uuidString).\(fileExtension)")
        try data.write(to: url, options: .withoutOverwriting)
        guard try Data(contentsOf: url) == data else { throw CocoaError(.fileWriteUnknown) }
        return url
    }

    func save(_ records: [DropRecord]) throws {
        try createDirectory(directory)
        try JSONEncoder().encode(records).write(to: journal, options: .atomic)
    }

    private func createDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
    }

    func storeImage(_ data: Data, id: UUID) throws -> URL {
        try createDirectory(images)
        let url = imageURL(id: id)
        try data.write(to: url, options: [.atomic])
        return url
    }

    private func imageURL(id: UUID) -> URL {
        images.appendingPathComponent("\(id.uuidString).png")
    }

    private func archiveURL(id: UUID) -> URL {
        directory.appendingPathComponent("Pending Archives", isDirectory: true)
            .appendingPathComponent("\(id.uuidString).zip")
    }

    /// ditto produces different bytes on each run. Journal the exact archive
    /// before sending so a lost response can be retried with the same digest.
    func storeArchive(_ staged: URL, id: UUID) async throws -> URL {
        let destination = archiveURL(id: id)
        try createDirectory(destination.deletingLastPathComponent())
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            // The transfer won't start until the journal points to the copy.
            // A crash during copying may have left an unreferenced partial file.
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            do {
                try fm.copyItem(at: staged, to: destination)
            } catch {
                try? fm.removeItem(at: destination)
                throw error
            }
        }.value
        return destination
    }

    func savedPayload(for record: DropRecord) -> URL? {
        if let image = savedImage(for: record) { return image }
        let archive = archiveURL(id: record.id)
        return record.sourcePath == archive.path ? archive : nil
    }

    func discardPayload(for record: DropRecord) {
        discardImage(id: record.id, sourcePath: record.sourcePath)
        // Also reclaim any archive interrupted before its journal commit.
        if record.source?.directory == true || record.sourcePath == archiveURL(id: record.id).path {
            try? FileManager.default.removeItem(at: archiveURL(id: record.id))
        }
    }

    func savedImage(for record: DropRecord) -> URL? {
        let url = imageURL(id: record.id)
        return record.sourcePath == url.path ? url : nil
    }

    func discardImage(id: UUID, sourcePath: String?) {
        // Never delete a path supplied by a Finder drop or decoded from history.
        let url = imageURL(id: id)
        guard sourcePath == url.path else { return }
        try? FileManager.default.removeItem(at: url)
    }

    static func retained(_ records: [DropRecord]) -> [DropRecord] {
        var delivered = 0
        return records.filter { record in
            guard record.status == .delivered else { return true }
            delivered += 1
            return delivered <= 40
        }
    }
}
