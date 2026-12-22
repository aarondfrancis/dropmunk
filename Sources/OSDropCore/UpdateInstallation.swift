import Darwin
import Foundation

extension AppUpdater {
    /// Dropmunk ships a single, self-contained app with regular files and directories.
    /// The release workflow validates its archive with this same code.
    static func extractArchive(_ archive: URL, to destination: URL) async throws -> URL {
        let listing = try await runTool("/usr/bin/tar", arguments: ["--numeric-owner", "-tvzf", archive.path])
        guard listing.status == 0, !listing.truncated, !listing.stdout.isEmpty else {
            throw AppUpdaterError.extractionFailed("Could not read a complete archive listing.")
        }
        // bsdtar with LC_ALL=C and numeric owners uses eight metadata columns.
        var remaining: Int64 = maxArchiveBytes * 2
        for line in listing.stdout.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 8)
            guard parts.count == 9, line.first == "-" || line.first == "d",
                  let size = Int64(parts[4]), size >= 0, size <= remaining else {
                throw AppUpdaterError.extractionFailed("Unsupported archive entry or expanded size.")
            }
            remaining -= size
            let path = parts[8]
            let components = path.split(separator: "/")
            guard path.hasPrefix("OS Drop.app/"), !path.contains("\\"),
                  !components.contains("."), !components.contains("..") else {
                throw AppUpdaterError.extractionFailed("Unexpected path in the update archive.")
            }
        }
        try FileManager.default.createDirectory(
            at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        let result = try await runTool("/usr/bin/tar", arguments: [
            "--no-same-owner", "--no-same-permissions", "--no-mac-metadata",
            "-xzf", archive.path, "-C", destination.path
        ])
        guard result.status == 0 else {
            throw AppUpdaterError.extractionFailed(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let entries = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        guard entries == ["OS Drop.app"] else { throw AppUpdaterError.missingAppBundle }
        return destination.appendingPathComponent("OS Drop.app", isDirectory: true)
    }

    static func exchange(_ first: URL, _ second: URL) throws {
        guard renamex_np(first.path, second.path, UInt32(RENAME_SWAP)) == 0 else {
            throw AppUpdaterError.installFailed(
                "Could not exchange apps at \(second.path) (\(String(cString: strerror(errno)))). Use the DMG to update manually."
            )
        }
    }

    private static func installMarker(for app: URL) -> URL {
        app.deletingLastPathComponent().appendingPathComponent(".\(app.lastPathComponent).install.lock")
    }

    /// The running updater keeps its PID beside the app until the new process
    /// finishes launching. Older releases already write this marker.
    public static func installingProcessID(for app: URL) -> pid_t? {
        let marker = installMarker(for: app)
        guard let pid = markerProcessID(marker), !isAbandoned(marker, pid: pid) else { return nil }
        return pid
    }

    /// The writer must have started before its marker. A live process that started
    /// later has only reused the PID. Comparing against the file's date keeps the
    /// marker readable by older releases and the shell installer.
    private static func isAbandoned(_ marker: URL, pid: pid_t) -> Bool {
        if kill(pid, 0) != 0, errno == ESRCH { return true }
        guard let started = processStartDate(pid),
              let written = try? FileManager.default.attributesOfItem(atPath: marker.path)[.modificationDate] as? Date
        else { return false }
        // Some volumes store whole seconds.
        return started.timeIntervalSince(written) > 2
    }

    private static func processStartDate(_ pid: pid_t) -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, u_int(name.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }

    private static func markerProcessID(_ marker: URL) -> pid_t? {
        guard let values = try? marker.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, (1...32).contains(size),
              let raw = try? String(contentsOf: marker, encoding: .utf8),
              let pid = pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return nil }
        return pid
    }

    /// The shell installer uses the same directory lock. RENAME_SWAP exchanges both
    /// names in one filesystem operation. Keep the old app until startup succeeds.
    static func atomicSwapApp(
        extractedApp: URL,
        destination: URL,
        verifyStaged: @Sendable (URL) async throws -> Void,
        exchangeApps: @Sendable (URL, URL) throws -> Void = { try exchange($0, $1) },
        launch: @Sendable (URL) async throws -> Void
    ) async throws {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        let name = destination.lastPathComponent
        let lockURL = installMarker(for: destination)
        let busy = AppUpdaterError.installFailed(
            "Could not lock \(destination.path). Check write access or wait for another install to finish."
        )
        // A directory descriptor stays stable across the exchange, even if
        // another process exits abruptly. Also honor older PID-based installers.
        let descriptor = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw busy }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw busy }
        if fm.fileExists(atPath: lockURL.path) {
            guard let pid = markerProcessID(lockURL), isAbandoned(lockURL, pid: pid) else { throw busy }
            try fm.removeItem(at: lockURL)
        }
        try Data("\(getpid())\n".utf8).write(to: lockURL, options: .withoutOverwriting)
        defer { try? fm.removeItem(at: lockURL) }

        let staging = parent.appendingPathComponent(".\(name).updating-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var retainBackup = false
        defer { if !retainBackup { try? fm.removeItem(at: staging) } }
        let staged = staging.appendingPathComponent(name, isDirectory: true)
        let copy = try await runTool("/usr/bin/ditto", arguments: [extractedApp.path, staged.path])
        guard copy.status == 0 else {
            throw AppUpdaterError.installFailed("Could not stage the update in \(parent.path). Use the DMG to update manually.")
        }
        try await verifyStaged(staged)
        try Task.checkCancellation()
        try exchangeApps(staged, destination)
        do {
            try await launch(destination)
        } catch {
            let reason = error.localizedDescription
            do {
                try exchangeApps(staged, destination)
            } catch {
                retainBackup = true
                throw AppUpdaterError.installFailed(
                    "Relaunch failed (\(reason)). Could not restore the previous app. Recover it from \(staged.path)."
                )
            }
            throw AppUpdaterError.relaunchFailed("Relaunch failed (\(reason)). Your previous app was restored.")
        }
    }
}
