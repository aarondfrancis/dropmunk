import CryptoKit
@preconcurrency import Foundation

// MARK: - SemVer

public struct SemVer: Comparable, Sendable, Equatable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: [String]
    public let build: [String]

    public var description: String {
        var out = "\(major).\(minor).\(patch)"
        if !prerelease.isEmpty {
            out += "-" + prerelease.joined(separator: ".")
        }
        if !build.isEmpty {
            out += "+" + build.joined(separator: ".")
        }
        return out
    }

    public init(
        major: Int,
        minor: Int,
        patch: Int,
        prerelease: [String] = [],
        build: [String] = []
    ) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
        self.build = build
    }

    public static func parse(_ raw: String) throws -> SemVer {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AppUpdaterError.invalidVersion(raw)
        }

        let buildSplit = trimmed.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        if buildSplit.count == 2 && buildSplit[1].isEmpty {
            throw AppUpdaterError.invalidVersion(raw)
        }
        let buildParts: [String]
        if buildSplit.count == 2 {
            buildParts = buildSplit[1].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard buildParts.allSatisfy(Self.isValidBuildIdentifier) else {
                throw AppUpdaterError.invalidVersion(raw)
            }
        } else {
            buildParts = []
        }

        let preSplit = buildSplit[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        if preSplit.count == 2 && preSplit[1].isEmpty {
            throw AppUpdaterError.invalidVersion(raw)
        }
        let preParts: [String]
        if preSplit.count == 2 {
            preParts = preSplit[1].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard preParts.allSatisfy(Self.isValidPrereleaseIdentifier) else {
                throw AppUpdaterError.invalidVersion(raw)
            }
        } else {
            preParts = []
        }

        let coreParts = preSplit[0].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard coreParts.count == 3,
              coreParts.allSatisfy(Self.isValidNumericCorePart),
              let major = Int(coreParts[0]),
              let minor = Int(coreParts[1]),
              let patch = Int(coreParts[2]) else {
            throw AppUpdaterError.invalidVersion(raw)
        }

        return SemVer(major: major, minor: minor, patch: patch, prerelease: preParts, build: buildParts)
    }

    public static func == (lhs: SemVer, rhs: SemVer) -> Bool {
        lhs.major == rhs.major &&
        lhs.minor == rhs.minor &&
        lhs.patch == rhs.patch &&
        lhs.prerelease == rhs.prerelease
    }

    public static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        // A normal version has higher precedence than a pre-release version.
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }

        let count = min(lhs.prerelease.count, rhs.prerelease.count)
        for idx in 0..<count {
            let a = lhs.prerelease[idx]
            let b = rhs.prerelease[idx]
            if a == b { continue }
            let aNum = Int(a)
            let bNum = Int(b)
            switch (aNum, bNum) {
            case let (x?, y?):
                return x < y
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return a < b
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }

    private static func isValidNumericCorePart(_ part: String) -> Bool {
        guard !part.isEmpty, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber) else {
            return false
        }
        if part.count > 1 && part.first == "0" {
            return false
        }
        return true
    }

    private static func isValidPrereleaseIdentifier(_ part: String) -> Bool {
        guard !part.isEmpty else { return false }
        guard part.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
            return false
        }
        if part.allSatisfy(\.isNumber) && part.count > 1 && part.first == "0" {
            return false
        }
        return true
    }

    private static func isValidBuildIdentifier(_ part: String) -> Bool {
        guard !part.isEmpty else { return false }
        return part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }
}

// MARK: - Models & Errors

public struct UpdateManifest: Codable, Sendable, Equatable {
    public var version: String
    public var pubDate: String?
    public var notes: String?
    public var url: String
    public var sha256: String
    public var dmgUrl: String?

    public init(
        version: String,
        pubDate: String? = nil,
        notes: String? = nil,
        url: String,
        sha256: String,
        dmgUrl: String? = nil
    ) {
        self.version = version
        self.pubDate = pubDate
        self.notes = notes
        self.url = url
        self.sha256 = sha256
        self.dmgUrl = dmgUrl
    }
}

public struct UpdateInfo: Sendable, Equatable {
    public var available: Bool
    public var currentVersion: String
    public var newVersion: String?
    public var pubDate: String?
    public var releaseNotes: String?
    public var downloadURL: String?
    public var dmgURL: String?
    public var error: String?

    public init(
        available: Bool,
        currentVersion: String,
        newVersion: String? = nil,
        pubDate: String? = nil,
        releaseNotes: String? = nil,
        downloadURL: String? = nil,
        dmgURL: String? = nil,
        error: String? = nil
    ) {
        self.available = available
        self.currentVersion = currentVersion
        self.newVersion = newVersion
        self.pubDate = pubDate
        self.releaseNotes = releaseNotes
        self.downloadURL = downloadURL
        self.dmgURL = dmgURL
        self.error = error
    }
}

public struct UpdateDownloadProgress: Sendable, Equatable {
    public var downloaded: Int64
    public var total: Int64?
    public var percent: Double

    public init(downloaded: Int64, total: Int64?, percent: Double) {
        self.downloaded = downloaded
        self.total = total
        self.percent = percent
    }
}

public enum AppUpdaterError: LocalizedError, Equatable, Sendable {
    case invalidVersion(String)
    case insecureURL(String)
    case invalidSHA256
    case alreadyInstalling
    case notRunningFromAppBundle
    case alreadyUpToDate(String)
    case versionMismatch(expected: String, actual: String)
    case networkError(String)
    case httpError(Int)
    case archiveTooLarge
    case checksumMismatch
    case extractionFailed(String)
    case missingAppBundle
    case multipleAppBundles
    case signatureInvalid(String)
    case bundleIdentifierMismatch(expected: String, actual: String)
    case teamIdentifierMismatch
    case installFailed(String)
    case relaunchFailed(String)
    case processTimedOut(String)

    public var errorDescription: String? {
        switch self {
        case .invalidVersion(let v):
            return "Update manifest has an invalid version '\(v)'."
        case .insecureURL:
            return "Update URL must use HTTPS."
        case .invalidSHA256:
            return "Update manifest has an invalid SHA-256 checksum."
        case .alreadyInstalling:
            return "An update is already being installed."
        case .notRunningFromAppBundle:
            return "In-app updates only work from an installed OS Drop.app bundle."
        case .alreadyUpToDate(let v):
            return "OS Drop \(v) is already up to date."
        case .versionMismatch(let expected, let actual):
            return "Version \(expected) is no longer the latest release (now \(actual)). Check for updates again."
        case .networkError(let msg):
            return msg
        case .httpError(let code):
            return "GitHub Releases returned HTTP \(code)."
        case .archiveTooLarge:
            return "Update archive exceeds the maximum allowed size."
        case .checksumMismatch:
            return "Downloaded update failed SHA-256 verification."
        case .extractionFailed(let msg):
            return "Could not extract update archive: \(msg)"
        case .missingAppBundle:
            return "Update archive does not contain a macOS .app bundle."
        case .multipleAppBundles:
            return "Update archive contains multiple .app bundles."
        case .signatureInvalid(let msg):
            return "Update failed macOS code signature check: \(msg)"
        case .bundleIdentifierMismatch(let expected, let actual):
            return "Update bundle identifier '\(actual)' does not match '\(expected)'."
        case .teamIdentifierMismatch:
            return "Update is not signed by the same Apple Developer team."
        case .installFailed(let msg):
            return msg
        case .relaunchFailed(let msg):
            return msg
        case .processTimedOut(let cmd):
            return "Timed out waiting for \(cmd) while installing the update."
        }
    }
}

// MARK: - Custom GitHub Releases Auto-Updater

/// Custom auto-updater backed solely by GitHub Releases (`latest.json`).
///
/// Fetches `latest.json` from the latest GitHub Release, compares SemVer against the
/// running app, downloads the `.app.tar.gz` archive, verifies its SHA-256 digest,
/// macOS code signature, bundle ID, and Team ID, swaps the `.app` bundle atomically
/// beside the running copy, and relaunches.
public actor AppUpdater {
    public static let defaultManifestURL =
        "https://github.com/aarondfrancis/os-drop/releases/latest/download/latest.json"
    public static let updateURLEnvKey = "OS_DROP_UPDATE_URL"
    public static let expectedBundleID = "com.aarondfrancis.osdrop"
    public static let maxManifestBytes: Int = 1024 * 1024
    public static let maxArchiveBytes: Int64 = 512 * 1024 * 1024
    public static let initialCheckDelaySeconds: TimeInterval = 15
    public static let checkIntervalSeconds: TimeInterval = 4 * 60 * 60

    private let currentVersionProvider: @Sendable () -> String
    private let currentExecutableProvider: @Sendable () -> URL
    private let manifestURLProvider: @Sendable () -> (url: String, allowLocalhostHTTP: Bool)
    private let expectedBundleID: String
    private let session: URLSession

    private var cachedInfo: UpdateInfo?
    private var installing = false

    public init(
        currentVersionProvider: @escaping @Sendable () -> String = { AppUpdater.bundleShortVersion() },
        currentExecutableProvider: @escaping @Sendable () -> URL = { AppUpdater.currentExecutableURL() },
        manifestURLProvider: @escaping @Sendable () -> (url: String, allowLocalhostHTTP: Bool) = { AppUpdater.resolveManifestURL() },
        expectedBundleID: String = AppUpdater.expectedBundleID
    ) {
        self.currentVersionProvider = currentVersionProvider
        self.currentExecutableProvider = currentExecutableProvider
        self.manifestURLProvider = manifestURLProvider
        self.expectedBundleID = expectedBundleID

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    public func latestCached() -> UpdateInfo? {
        cachedInfo
    }

    public static func bundleShortVersion() -> String {
        if let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return v.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "0.1.0"
    }

    public static func currentExecutableURL() -> URL {
        if let exe = Bundle.main.executableURL {
            return exe.resolvingSymlinksInPath()
        }
        let firstArg = ProcessInfo.processInfo.arguments.first ?? ""
        return URL(fileURLWithPath: firstArg).resolvingSymlinksInPath()
    }

    public static func resolveManifestURL(env: [String: String] = ProcessInfo.processInfo.environment) -> (url: String, allowLocalhostHTTP: Bool) {
        if let custom = env[updateURLEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return (custom, true)
        }
        return (defaultManifestURL, false)
    }

    public static func shouldRunBackgroundChecks(
        executableURL: URL = currentExecutableURL(),
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if let custom = env[updateURLEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return true
        }
        return findAppBundleAncestor(of: executableURL) != nil
    }

    // MARK: - Pure Validation Helpers (Unit-Testable)

    public static func isAllowedURL(_ raw: String, allowLocalhostHTTP: Bool) -> Bool {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else {
            return false
        }
        if scheme == "https" && !host.isEmpty {
            return true
        }
        if allowLocalhostHTTP && scheme == "http" && (host == "127.0.0.1" || host == "localhost") {
            return true
        }
        return false
    }

    public static func validateSHA256Hex(_ hex: String) throws -> String {
        let normalized = hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.count == 64,
              normalized.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else {
            throw AppUpdaterError.invalidSHA256
        }
        return normalized
    }

    public static func validateManifest(
        _ manifest: UpdateManifest,
        allowLocalhostHTTP: Bool
    ) throws -> (version: SemVer, sha256: String) {
        let version = try SemVer.parse(manifest.version)
        guard isAllowedURL(manifest.url, allowLocalhostHTTP: allowLocalhostHTTP) else {
            throw AppUpdaterError.insecureURL(manifest.url)
        }
        if let dmg = manifest.dmgUrl, !dmg.isEmpty {
            guard isAllowedURL(dmg, allowLocalhostHTTP: allowLocalhostHTTP) else {
                throw AppUpdaterError.insecureURL(dmg)
            }
        }
        let sha = try validateSHA256Hex(manifest.sha256)
        return (version, sha)
    }

    public static func isNewer(current: String, candidate: SemVer) throws -> Bool {
        let parsed = try SemVer.parse(current)
        return candidate > parsed
    }

    public static func findAppBundleAncestor(of executableURL: URL) -> URL? {
        var cursor = executableURL.standardizedFileURL
        while cursor.path != "/" {
            if cursor.pathExtension == "app" {
                return cursor
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path {
                break
            }
            cursor = parent
        }
        return nil
    }

    public static func parseTeamIdentifier(from codesignOutput: String) -> String? {
        for rawLine in codesignOutput.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if line.hasPrefix("TeamIdentifier=") {
                let value = line.dropFirst("TeamIdentifier=".count).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty && value != "not set" {
                    return value
                }
            }
        }
        return nil
    }

    // MARK: - Check & Install

    public func checkNow() async -> UpdateInfo {
        let current = currentVersionProvider()
        let info: UpdateInfo
        do {
            let (manifest, candidate, _) = try await fetchManifest()
            if try Self.isNewer(current: current, candidate: candidate) {
                info = UpdateInfo(
                    available: true,
                    currentVersion: current,
                    newVersion: candidate.description,
                    pubDate: manifest.pubDate,
                    releaseNotes: manifest.notes,
                    downloadURL: manifest.url,
                    dmgURL: manifest.dmgUrl,
                    error: nil
                )
            } else {
                info = UpdateInfo(
                    available: false,
                    currentVersion: current,
                    pubDate: manifest.pubDate,
                    releaseNotes: manifest.notes,
                    dmgURL: manifest.dmgUrl,
                    error: nil
                )
            }
        } catch {
            info = UpdateInfo(
                available: false,
                currentVersion: current,
                error: error.localizedDescription
            )
        }
        cachedInfo = info
        return info
    }

    /// Downloads, verifies, atomically swaps the `.app` bundle, and spawns relaunch.
    /// Returns the installed app bundle URL so the caller can terminate the running app cleanly.
    public func downloadAndInstall(
        expectedVersion: String? = nil,
        onProgress: (@Sendable (UpdateDownloadProgress) -> Void)? = nil
    ) async throws -> URL {
        guard !installing else {
            throw AppUpdaterError.alreadyInstalling
        }
        installing = true
        defer { installing = false }

        guard let currentApp = Self.findAppBundleAncestor(of: currentExecutableProvider()) else {
            throw AppUpdaterError.notRunningFromAppBundle
        }

        let (manifest, candidate, expectedSHA256) = try await fetchManifest()
        let current = currentVersionProvider()
        guard try Self.isNewer(current: current, candidate: candidate) else {
            throw AppUpdaterError.alreadyUpToDate(current)
        }
        if let requested = expectedVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
           !requested.isEmpty,
           requested != candidate.description {
            throw AppUpdaterError.versionMismatch(expected: requested, actual: candidate.description)
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("os-drop-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let archivePath = workDir.appendingPathComponent("update.app.tar.gz")
        try await downloadAndVerifySHA256(
            urlString: manifest.url,
            destination: archivePath,
            expectedSHA256: expectedSHA256,
            onProgress: onProgress
        )

        let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

        try Self.extractArchive(archivePath, to: extractDir)
        let extractedApp = try Self.findSingleAppBundle(in: extractDir)
        try Self.verifyExtractedApp(
            extractedApp,
            againstCurrentApp: currentApp,
            expectedBundleID: expectedBundleID,
            expectedVersion: candidate
        )
        try Self.atomicSwapApp(extractedApp: extractedApp, destination: currentApp)
        try Self.spawnRelaunch(appBundle: currentApp)
        return currentApp
    }

    // MARK: - Networking

    private func fetchManifest() async throws -> (UpdateManifest, SemVer, String) {
        let (rawURL, allowLocalhost) = manifestURLProvider()
        guard Self.isAllowedURL(rawURL, allowLocalhostHTTP: allowLocalhost),
              let url = URL(string: rawURL) else {
            throw AppUpdaterError.insecureURL(rawURL)
        }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("OS-Drop/\(currentVersionProvider())", forHTTPHeaderField: "User-Agent")

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: req)
        } catch {
            throw AppUpdaterError.networkError("Could not reach GitHub Releases: \(error.localizedDescription)")
        }

        guard let http = response as? HTTPURLResponse else {
            throw AppUpdaterError.networkError("Invalid response from GitHub Releases.")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AppUpdaterError.httpError(http.statusCode)
        }
        if http.expectedContentLength > Int64(Self.maxManifestBytes) {
            throw AppUpdaterError.networkError("Update manifest exceeds maximum allowed size.")
        }

        var data = Data()
        data.reserveCapacity(min(Self.maxManifestBytes, max(4096, Int(max(0, http.expectedContentLength)))))
        do {
            for try await byte in bytes {
                if data.count >= Self.maxManifestBytes {
                    throw AppUpdaterError.networkError("Update manifest exceeds maximum allowed size.")
                }
                data.append(byte)
            }
        } catch let err as AppUpdaterError {
            throw err
        } catch {
            throw AppUpdaterError.networkError("Could not read update manifest: \(error.localizedDescription)")
        }

        let manifest: UpdateManifest
        do {
            manifest = try JSONDecoder().decode(UpdateManifest.self, from: data)
        } catch {
            throw AppUpdaterError.networkError("Could not parse update manifest: \(error.localizedDescription)")
        }

        let validated = try Self.validateManifest(manifest, allowLocalhostHTTP: allowLocalhost)
        return (manifest, validated.version, validated.sha256)
    }

    private func downloadAndVerifySHA256(
        urlString: String,
        destination: URL,
        expectedSHA256: String,
        onProgress: (@Sendable (UpdateDownloadProgress) -> Void)?
    ) async throws {
        guard let url = URL(string: urlString) else {
            throw AppUpdaterError.insecureURL(urlString)
        }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("OS-Drop/\(currentVersionProvider())", forHTTPHeaderField: "User-Agent")

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: req)
        } catch {
            throw AppUpdaterError.networkError("Could not download update archive: \(error.localizedDescription)")
        }

        guard let http = response as? HTTPURLResponse else {
            throw AppUpdaterError.networkError("Invalid download response.")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AppUpdaterError.httpError(http.statusCode)
        }

        let total: Int64? = http.expectedContentLength > 0 ? http.expectedContentLength : nil
        if let total, total > Self.maxArchiveBytes {
            throw AppUpdaterError.archiveTooLarge
        }

        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        var hasher = SHA256()
        var buffer = Data()
        buffer.reserveCapacity(65_536)
        var downloaded: Int64 = 0
        var lastReportedPercent: Int = -1
        var lastReportedTime: CFTimeInterval = 0

        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 65_536 {
                downloaded += Int64(buffer.count)
                if downloaded > Self.maxArchiveBytes {
                    throw AppUpdaterError.archiveTooLarge
                }
                hasher.update(data: buffer)
                try handle.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)

                let now = CFAbsoluteTimeGetCurrent()
                let pct: Double = if let total, total > 0 {
                    min(99.0, (Double(downloaded) / Double(total)) * 100.0)
                } else {
                    0.0
                }
                let intPct = Int(floor(pct))
                if (intPct != lastReportedPercent && now - lastReportedTime >= 0.10)
                    || (total == nil && now - lastReportedTime >= 0.15) {
                    lastReportedPercent = intPct
                    lastReportedTime = now
                    onProgress?(UpdateDownloadProgress(downloaded: downloaded, total: total, percent: pct))
                }
            }
        }

        if !buffer.isEmpty {
            downloaded += Int64(buffer.count)
            if downloaded > Self.maxArchiveBytes {
                throw AppUpdaterError.archiveTooLarge
            }
            hasher.update(data: buffer)
            try handle.write(contentsOf: buffer)
        }
        try handle.synchronize()

        onProgress?(UpdateDownloadProgress(downloaded: downloaded, total: total ?? downloaded, percent: 100.0))

        let actual = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard actual == expectedSHA256 else {
            throw AppUpdaterError.checksumMismatch
        }
    }

    // MARK: - Local Bundle Verification & Atomic Swap

    /// Runs a child process while concurrently draining stdout/stderr (bounded in memory)
    /// and enforcing a timeout so verbose or wedged subprocesses can never deadlock the updater.
    internal static func runProcess(
        _ executable: String,
        arguments: [String],
        timeoutSeconds: TimeInterval = 120,
        maxRetainedBytes: Int = 256 * 1024
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        final class LockedOutput: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            private let limit: Int

            init(limit: Int) { self.limit = limit }

            func append(_ chunk: Data) {
                lock.lock()
                let remaining = limit - data.count
                if remaining > 0 {
                    data.append(chunk.prefix(remaining))
                }
                lock.unlock()
            }

            func string() -> String {
                lock.lock()
                defer { lock.unlock() }
                return String(data: data, encoding: .utf8) ?? ""
            }
        }

        let outStore = LockedOutput(limit: maxRetainedBytes)
        let errStore = LockedOutput(limit: maxRetainedBytes)
        let exitSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in
            exitSem.signal()
        }

        let drainGroup = DispatchGroup()
        let drainQueue = DispatchQueue.global(qos: .utility)

        func startDrain(_ handle: FileHandle, into store: LockedOutput) {
            drainGroup.enter()
            drainQueue.async {
                defer {
                    try? handle.close()
                    drainGroup.leave()
                }
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    store.append(chunk)
                }
            }
        }

        try proc.run()
        // Close parent's write ends so EOF arrives reliably when child exits.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        startDrain(outPipe.fileHandleForReading, into: outStore)
        startDrain(errPipe.fileHandleForReading, into: errStore)

        let waitResult = exitSem.wait(timeout: .now() + timeoutSeconds)
        if waitResult == .timedOut {
            proc.terminate()
            if exitSem.wait(timeout: .now() + 2.0) == .timedOut {
                kill(proc.processIdentifier, SIGKILL)
                _ = exitSem.wait(timeout: .now() + 2.0)
            }
            _ = drainGroup.wait(timeout: .now() + 2.0)
            throw AppUpdaterError.processTimedOut(URL(fileURLWithPath: executable).lastPathComponent)
        }

        drainGroup.wait()
        return (proc.terminationStatus, outStore.string(), errStore.string())
    }

    private static func extractArchive(_ archive: URL, to destination: URL) throws {
        let res = try runProcess("/usr/bin/tar", arguments: ["-xzf", archive.path, "-C", destination.path])
        guard res.status == 0 else {
            throw AppUpdaterError.extractionFailed(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private static func findSingleAppBundle(in directory: URL) throws -> URL {
        let entries = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        let apps = entries.filter { url in
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            return isDir && url.pathExtension == "app"
        }
        switch apps.count {
        case 1: return apps[0]
        case 0: throw AppUpdaterError.missingAppBundle
        default: throw AppUpdaterError.multipleAppBundles
        }
    }

    internal static func verifyExtractedApp(
        _ extractedApp: URL,
        againstCurrentApp currentApp: URL,
        expectedBundleID: String,
        expectedVersion: SemVer
    ) throws {
        let verify = try runProcess("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", extractedApp.path])
        guard verify.status == 0 else {
            throw AppUpdaterError.signatureInvalid(verify.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let plistURL = extractedApp.appendingPathComponent("Contents/Info.plist")
        guard let plistData = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let bundleID = dict["CFBundleIdentifier"] as? String else {
            throw AppUpdaterError.bundleIdentifierMismatch(expected: expectedBundleID, actual: "<missing>")
        }
        guard bundleID == expectedBundleID else {
            throw AppUpdaterError.bundleIdentifierMismatch(expected: expectedBundleID, actual: bundleID)
        }

        guard let rawBundledVersion = dict["CFBundleShortVersionString"] as? String,
              let bundledVer = try? SemVer.parse(rawBundledVersion) else {
            let actual = (dict["CFBundleShortVersionString"] as? String) ?? "<missing>"
            throw AppUpdaterError.versionMismatch(expected: expectedVersion.description, actual: actual)
        }
        guard bundledVer == expectedVersion else {
            throw AppUpdaterError.versionMismatch(expected: expectedVersion.description, actual: bundledVer.description)
        }

        // If the running copy has a Developer ID TeamIdentifier, require the update
        // to be signed by the exact same Apple Developer team.
        if let currentTeam = readTeamIdentifier(at: currentApp) {
            let newTeam = readTeamIdentifier(at: extractedApp)
            guard newTeam == currentTeam else {
                throw AppUpdaterError.teamIdentifierMismatch
            }
        }
    }

    private static func readTeamIdentifier(at appURL: URL) -> String? {
        guard let res = try? runProcess("/usr/bin/codesign", arguments: ["-dvv", appURL.path]) else {
            return nil
        }
        return parseTeamIdentifier(from: res.stderr)
    }

    private static func acquireInstallLock(at lockURL: URL) throws -> () -> Void {
        let fm = FileManager.default
        let myPID = ProcessInfo.processInfo.processIdentifier

        for attempt in 0..<2 {
            let fd = open(lockURL.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
            if fd >= 0 {
                let payload = "\(myPID)\n"
                _ = payload.withCString { ptr in
                    write(fd, ptr, strlen(ptr))
                }
                close(fd)
                return {
                    try? fm.removeItem(at: lockURL)
                }
            }

            if errno == EEXIST && attempt == 0 {
                if let raw = try? String(contentsOf: lockURL, encoding: .utf8),
                   let holderPID = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                   holderPID > 0 {
                    if kill(holderPID, 0) != 0 && errno == ESRCH {
                        // Lock belongs to a dead process; reclaim it.
                        try? fm.removeItem(at: lockURL)
                        continue
                    }
                }
            }

            throw AppUpdaterError.installFailed(
                "Another OS Drop installation is already in progress (\(lockURL.lastPathComponent))."
            )
        }

        throw AppUpdaterError.installFailed("Could not acquire installation lock at \(lockURL.path).")
    }

    internal static func atomicSwapApp(
        extractedApp: URL,
        destination: URL,
        verifySignature: Bool = true
    ) throws {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        let name = destination.lastPathComponent
        let lockURL = parent.appendingPathComponent(".\(name).install.lock")
        let staged = parent.appendingPathComponent(".\(name).updating-\(UUID().uuidString)")

        let releaseLock = try acquireInstallLock(at: lockURL)
        defer {
            releaseLock()
            if fm.fileExists(atPath: staged.path) {
                try? fm.removeItem(at: staged)
            }
        }

        let copy = try runProcess("/usr/bin/ditto", arguments: [extractedApp.path, staged.path])
        guard copy.status == 0 else {
            throw AppUpdaterError.installFailed(
                "Could not write to \(parent.path) — download the DMG to update manually."
            )
        }

        if verifySignature {
            let verifyStaged = try runProcess("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", staged.path])
            guard verifyStaged.status == 0 else {
                throw AppUpdaterError.signatureInvalid("Staged update failed code signature verification.")
            }
        }

        if fm.fileExists(atPath: destination.path) {
            do {
                _ = try fm.replaceItemAt(
                    destination,
                    withItemAt: staged,
                    backupItemName: nil,
                    options: [.usingNewMetadataOnly]
                )
            } catch {
                throw AppUpdaterError.installFailed(
                    "Could not replace \(destination.path): \(error.localizedDescription)"
                )
            }
        } else {
            do {
                try fm.moveItem(at: staged, to: destination)
            } catch {
                throw AppUpdaterError.installFailed(
                    "Could not install \(destination.path): \(error.localizedDescription)"
                )
            }
        }

        _ = try? runProcess("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", destination.path])
    }

    private static func spawnRelaunch(appBundle: URL) throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        OLD_PID="$1"
        APP_PATH="$2"
        i=0
        while kill -0 "$OLD_PID" 2>/dev/null && [ "$i" -lt 100 ]; do
          sleep 0.1
          i=$((i + 1))
        done
        /usr/bin/open -n "$APP_PATH"
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", script, "_", String(pid), appBundle.path]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            throw AppUpdaterError.relaunchFailed(
                "Update installed, but could not relaunch automatically: \(error.localizedDescription)"
            )
        }
    }
}
