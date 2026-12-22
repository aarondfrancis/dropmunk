import AppKit
import OSDropCore

@MainActor
enum S3Clipboard {
    /// Prepare every value before touching the pasteboard. Temporary links start their
    /// lifetime here, after the last upload finishes, even for long-running batches.
    static func copy(_ keys: [String], settings: S3Settings, action: S3Copy,
                     expiry: S3Expiry? = nil, to board: NSPasteboard = .general) throws -> String {
        let values = try keys.compactMap { try settings.copyValue(for: $0, action: action, expiry: expiry) }
        guard !values.isEmpty else { throw DestinationError.unavailable }
        board.clearContents()
        guard board.setString(values.joined(separator: "\n"), forType: .string) else {
            throw DropUploadError.transportFailure("Couldn’t write to the clipboard.")
        }
        let noun = action == .path ? "path" : "link"
        let label = keys.count == 1 ? noun.capitalized : "\(keys.count) \(noun)s"
        return "\(label) copied"
    }

    /// A drop or its destination can change while its sharing pane is open.
    static func copyDelivered(_ record: DropRecord, from prefs: DropPreferences, action: S3Copy,
                              expiry: S3Expiry? = nil, to board: NSPasteboard = .general) throws -> String {
        guard prefs.recentDrops.contains(record), let key = record.objectKey,
              let settings = prefs.storageForDeliveredDrop(record),
              action != .publicLink || settings.afterUpload == .publicLink else {
            throw DestinationError.unavailable
        }
        return try copy([key], settings: settings, action: action, expiry: expiry, to: board)
    }
}
