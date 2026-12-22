import Foundation

/// A cheap check before and after staging. Directory metadata describes the
/// top-level folder only. ditto still snapshots the folder's contents at send time.
public struct UploadSource: Codable, Equatable, Sendable {
    let volume: String?
    let inode: UInt64
    let modified: Date
    let size: Int64
    let directory: Bool

    static func read(_ url: URL) throws -> Self {
        let resolved = url.resolvingSymlinksInPath()
        let path = resolved.path
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date,
              let size = attributes[.size] as? NSNumber,
              let type = attributes[.type] as? FileAttributeType,
              type == .typeRegular || type == .typeDirectory else {
            throw WebhookSignerError.unreadableFile(url)
        }
        let volume = try? resolved.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        return Self(volume: volume, inode: inode.uint64Value, modified: modified,
                    size: size.int64Value, directory: type == .typeDirectory)
    }

    func validate(_ url: URL) throws {
        let current = try Self.read(url)
        // Mount device numbers change. Finder also writes .DS_Store without
        // replacing the folder. Only files have meaningful size and mtime here.
        guard volume == current.volume, inode == current.inode, directory == current.directory,
              directory || (size == current.size && modified == current.modified) else {
            throw DropUploadError.transportFailure("File changed since it was dropped. Drop it again to send the new version.")
        }
    }
}

extension DropUploader {
    // PID-less folders from older versions have no reliable ownership signal.
    public static func sweepStaging(in root: URL = FileManager.default.temporaryDirectory) {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let files = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        // Never sweep .updating-* next to the app. It may be a rollback backup.
        for url in files {
            let name = url.lastPathComponent
            guard let prefix = ["osdrop-stage-", "os-drop-update-"].first(where: name.hasPrefix) else { continue }
            let parts = name.dropFirst(prefix.count).split(
                separator: "-", maxSplits: 1, omittingEmptySubsequences: false
            )
            guard parts.count == 2, let pid = pid_t(parts[0]), pid > 0, String(pid) == parts[0],
                  UUID(uuidString: String(parts[1])) != nil,
                  let info = try? url.resourceValues(forKeys: keys),
                  info.isSymbolicLink == false, info.isDirectory == true,
                  kill(pid, 0) == -1, errno == ESRCH else { continue }
            try? fm.removeItem(at: url)
        }
    }
}
