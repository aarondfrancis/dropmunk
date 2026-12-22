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
        guard !raw.isEmpty else {
            throw AppUpdaterError.invalidVersion(raw)
        }

        let buildSplit = raw.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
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
            // Numeric prerelease identifiers are unbounded and have no leading zeros.
            let aNumeric = a.allSatisfy(\.isNumber)
            let bNumeric = b.allSatisfy(\.isNumber)
            if aNumeric != bNumeric { return aNumeric }
            if aNumeric && a.count != b.count { return a.count < b.count }
            return a < b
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
            return "Open the installed copy of Dropmunk to use in-app updates."
        case .alreadyUpToDate(let v):
            return "Dropmunk \(v) is already up to date."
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
    public static let repositoryURL = "https://github.com/aarondfrancis/dropmunk"
    public static let defaultManifestURL = repositoryURL + "/releases/latest/download/latest.json"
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
    private let environment: Environment
    private let manifestSession: URLSession
    private let downloadSession: URLSession

    private var cachedInfo: UpdateInfo?
    private var installing = false

    /// Limits and system access that tests replace with small, isolated versions.
    struct Environment: Sendable {
        var idleTimeout: TimeInterval = 30
        var manifestTimeout: TimeInterval = 300
        /// The idle timeout catches stalled downloads. This only bounds endless ones:
        /// a maximum-size archive still finishes at about 200 kbps.
        var downloadTimeout: TimeInterval = 6 * 60 * 60
        var maxArchiveBytes: Int64 = AppUpdater.maxArchiveBytes
        var temporaryDirectory: URL = FileManager.default.temporaryDirectory
        var writeArchive: @Sendable (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }
        var codesign: Codesign = { try await AppUpdater.runTool("/usr/bin/codesign", arguments: $0) }
    }

    typealias Codesign = @Sendable (_ arguments: [String]) async throws -> ProcessResult

    public init(
        currentVersionProvider: @escaping @Sendable () -> String = { AppUpdater.bundleShortVersion() },
        currentExecutableProvider: @escaping @Sendable () -> URL = { AppUpdater.currentExecutableURL() },
        manifestURLProvider: @escaping @Sendable () -> (url: String, allowLocalhostHTTP: Bool) = { AppUpdater.resolveManifestURL() },
        expectedBundleID: String = AppUpdater.expectedBundleID,
        configuration: URLSessionConfiguration = .ephemeral
    ) {
        self.init(
            currentVersionProvider: currentVersionProvider,
            currentExecutableProvider: currentExecutableProvider,
            manifestURLProvider: manifestURLProvider,
            expectedBundleID: expectedBundleID,
            configuration: configuration,
            environment: Environment()
        )
    }

    init(
        currentVersionProvider: @escaping @Sendable () -> String,
        currentExecutableProvider: @escaping @Sendable () -> URL,
        manifestURLProvider: @escaping @Sendable () -> (url: String, allowLocalhostHTTP: Bool),
        expectedBundleID: String = AppUpdater.expectedBundleID,
        configuration: URLSessionConfiguration = .ephemeral,
        environment: Environment
    ) {
        self.currentVersionProvider = currentVersionProvider
        self.currentExecutableProvider = currentExecutableProvider
        self.manifestURLProvider = manifestURLProvider
        self.expectedBundleID = expectedBundleID

        self.environment = environment

        func session(totalTimeout: TimeInterval) -> URLSession {
            let config = configuration.copy() as! URLSessionConfiguration
            config.timeoutIntervalForRequest = environment.idleTimeout
            config.timeoutIntervalForResource = totalTimeout
            config.waitsForConnectivity = false
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            return URLSession(configuration: config, delegate: UpdateRedirectPolicy(), delegateQueue: nil)
        }
        self.manifestSession = session(totalTimeout: environment.manifestTimeout)
        self.downloadSession = session(totalTimeout: environment.downloadTimeout)
    }

    deinit {
        manifestSession.invalidateAndCancel()
        downloadSession.invalidateAndCancel()
    }

    /// The last successful check. A failed check doesn't replace it.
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
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(),
              url.user == nil, url.password == nil, url.fragment == nil else {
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
            return UpdateInfo(
                available: false,
                currentVersion: current,
                error: error.localizedDescription
            )
        }
        cachedInfo = info
        return info
    }

    /// Downloads, verifies, atomically swaps the `.app` bundle, and waits for a confirmed launch.
    /// Returns the installed app bundle URL so the caller can terminate the running app cleanly.
    public func downloadAndInstall(
        expectedVersion: String? = nil,
        launch: @escaping @Sendable (URL) async throws -> Void,
        onProgress: (@Sendable (UpdateDownloadProgress) async -> Void)? = nil
    ) async throws -> URL {
        try Task.checkCancellation()
        guard !installing else {
            throw AppUpdaterError.alreadyInstalling
        }
        installing = true
        defer { installing = false }

        guard let currentApp = Self.findAppBundleAncestor(of: currentExecutableProvider()) else {
            throw AppUpdaterError.notRunningFromAppBundle
        }

        guard let team = await Self.readTeamIdentifier(at: currentApp, codesign: environment.codesign) else {
            throw AppUpdaterError.installFailed("Could not verify this installation’s Apple Developer team. Use the DMG to update manually.")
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

        let workDir = environment.temporaryDirectory
            .appendingPathComponent("os-drop-update-\(getpid())-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: workDir) }

        let archivePath = workDir.appendingPathComponent("update.app.tar.gz")
        try await downloadAndVerifySHA256(
            urlString: manifest.url,
            destination: archivePath,
            expectedSHA256: expectedSHA256,
            onProgress: onProgress
        )

        let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
        let extractedApp = try await Self.extractArchive(archivePath, to: extractDir)
        let bundleID = expectedBundleID
        let codesign = environment.codesign
        // Published builds are always notarized. A custom update URL serves local test builds.
        let requireNotarization = !manifestURLProvider().allowLocalhostHTTP
        let verify: @Sendable (URL) async throws -> Void = { app in
            try await Self.verifyExtractedApp(
                app, expectedTeamID: team, expectedBundleID: bundleID, expectedVersion: candidate,
                requireNotarization: requireNotarization, codesign: codesign
            )
        }
        try await verify(extractedApp)
        try await Self.atomicSwapApp(
            extractedApp: extractedApp, destination: currentApp, verifyStaged: verify, launch: launch
        )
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
            (bytes, response) = try await manifestSession.bytes(for: req)
        } catch {
            throw AppUpdaterError.networkError("Could not reach GitHub Releases: \(error.localizedDescription)")
        }

        defer { bytes.task.cancel() }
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
        onProgress: (@Sendable (UpdateDownloadProgress) async -> Void)?
    ) async throws {
        guard let url = URL(string: urlString) else {
            throw AppUpdaterError.insecureURL(urlString)
        }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("OS-Drop/\(currentVersionProvider())", forHTTPHeaderField: "User-Agent")

        let download = try UpdateDownload(
            destination: destination, maxBytes: environment.maxArchiveBytes, write: environment.writeArchive
        )
        let task = downloadSession.dataTask(with: req)
        // Redirects aren't handled here, so they still reach the session's UpdateRedirectPolicy.
        task.delegate = download
        defer { task.cancel() }
        task.resume()

        var final: UpdateDownload.Event?
        var lastReportedPercent = -1
        var lastReportedTime: CFTimeInterval = 0
        for try await event in download.events {
            if event.sha256 != nil {
                final = event
                break
            }
            let now = CFAbsoluteTimeGetCurrent()
            let percent = event.total.map { min(99.0, Double(event.downloaded) / Double($0) * 100.0) } ?? 0
            let whole = Int(percent)
            if (whole != lastReportedPercent && now - lastReportedTime >= 0.10)
                || (event.total == nil && now - lastReportedTime >= 0.15) {
                lastReportedPercent = whole
                lastReportedTime = now
                await onProgress?(UpdateDownloadProgress(downloaded: event.downloaded, total: event.total, percent: percent))
            }
        }
        // Cancelling the consumer ends the stream without an error.
        try Task.checkCancellation()
        guard let final, final.sha256 == expectedSHA256 else {
            throw AppUpdaterError.checksumMismatch
        }
        await onProgress?(UpdateDownloadProgress(
            downloaded: final.downloaded, total: final.total ?? final.downloaded, percent: 100.0
        ))
    }

    // MARK: - Local Bundle Verification & Atomic Swap

    internal static func verifyExtractedApp(
        _ extractedApp: URL,
        expectedTeamID: String,
        expectedBundleID: String,
        expectedVersion: SemVer,
        requireNotarization: Bool,
        codesign: Codesign = Environment().codesign
    ) async throws {
        let verify = try await codesign(["--verify", "--deep", "--strict", "-R=anchor apple generic", extractedApp.path])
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
        guard bundledVer.description == expectedVersion.description else {
            throw AppUpdaterError.versionMismatch(expected: expectedVersion.description, actual: bundledVer.description)
        }

        let team = await readTeamIdentifier(at: extractedApp, codesign: codesign)
        guard !expectedTeamID.isEmpty, team == expectedTeamID else {
            throw AppUpdaterError.teamIdentifierMismatch
        }

        if requireNotarization {
            // Releases carry a stapled ticket, so this also works offline.
            let ticket = try await codesign(["--verify", "-R=notarized", extractedApp.path])
            guard ticket.status == 0 else {
                throw AppUpdaterError.signatureInvalid("The update isn’t notarized by Apple.")
            }
        }
    }

    private static func readTeamIdentifier(at appURL: URL, codesign: Codesign) async -> String? {
        guard let res = try? await codesign(["-dvv", appURL.path]),
              res.status == 0, !res.truncated else {
            return nil
        }
        return parseTeamIdentifier(from: res.stderr)
    }

}

/// GitHub Releases redirects through its asset service. Apply the same URL rules at each hop.
private final class UpdateRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let local = task.originalRequest?.url?.scheme == "http" && response.url?.scheme == "http"
        guard let url = request.url, AppUpdater.isAllowedURL(url.absoluteString, allowLocalhostHTTP: local) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
