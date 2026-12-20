import Foundation

public enum DroppedFileItem: Sendable {
    case file(URL)
    case png(Data)
}

/// Prefer stable profile IDs. Older profiles fall back to email and workspace
/// name, or the original client registration when no email is available.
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
    public let sourcePath: String?
    public let endpointURL: String?
    public let routeHeader: String?
    public let authMode: AuthMode?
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
        self.account = account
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
}

/// Immutable snapshot of an accepted drop's source and destination captured at drop time
/// so later destination/account edits never misroute already-queued files.
public struct QueuedDropJob: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let sourceURL: URL
    public let displayFilename: String
    public let endpointURL: String
    public let auth: UploadAuth
    public let routeHeader: String?
    public let destinationLabel: String
    public let hostLabel: String
    public let authMode: AuthMode
    public let account: DropAccount?

    public init(
        id: UUID = UUID(),
        sourceURL: URL,
        displayFilename: String? = nil,
        endpointURL: String,
        auth: UploadAuth,
        routeHeader: String?,
        destinationLabel: String,
        hostLabel: String,
        authMode: AuthMode,
        account: DropAccount? = nil
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.displayFilename = displayFilename ?? sourceURL.lastPathComponent
        self.endpointURL = endpointURL
        self.auth = auth
        self.routeHeader = routeHeader
        self.destinationLabel = destinationLabel
        self.hostLabel = hostLabel
        self.authMode = authMode
        self.account = account
    }
}

extension QueuedDropJob {
    var record: DropRecord {
        let ext = sourceURL.pathExtension.lowercased()
        return DropRecord(
            id: id, filename: displayFilename, byteSize: -1, fileExtension: ext.isEmpty ? "file" : ext,
            routeLabel: destinationLabel, status: .uploading, sourcePath: sourceURL.path,
            endpointURL: endpointURL, routeHeader: routeHeader, authMode: authMode, account: account
        )
    }
}

/// OS Drop writes a small atomic journal before acknowledging each batch. Image-only
/// drags have no original URL, so keep a private copy until delivery or Clear History.
struct DropHistory {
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

    func backUp(_ data: Data) throws -> URL {
        try createDirectory(directory)
        let url = directory.appendingPathComponent("drops-backup-\(UUID().uuidString).json")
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
