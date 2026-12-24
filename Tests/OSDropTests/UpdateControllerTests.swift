import CryptoKit
import Foundation
import XCTest
@testable import OSDrop
@testable import OSDropCore

/// Serves each test's own files, selected by host, without opening a connection.
private final class UpdateStubProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var hosts: [String: [String: Data]] = [:]

    /// A missing file fails like an offline connection.
    static func serve(_ files: [String: Data]?, host: String) { lock.withLock { hosts[host] = files } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        guard let body = Self.lock.withLock({ Self.hosts[url.host!]?[url.path] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Length": "\(body.count)"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
private final class HeldRelaunch: UpdateRelaunching {
    private(set) var launched = false
    private(set) var quits = 0
    private var release: CheckedContinuation<Void, Error>?

    func launch(_ bundle: URL) async throws {
        launched = true
        try await withCheckedThrowingContinuation { release = $0 }
    }

    func quit() { quits += 1 }

    func finish(_ result: Result<Void, Error> = .success(())) {
        release?.resume(with: result)
        release = nil
    }
}

final class UpdateControllerTests: XCTestCase {
    private var root: URL!
    private var host: String!
    private var installed: URL { root.appendingPathComponent("Applications/Dropmunk.app") }

    override func setUp() async throws {
        host = "\(UUID().uuidString.lowercased()).example.com"
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("osdrop controller \(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        UpdateStubProtocol.serve(nil, host: host)
        try FileManager.default.removeItem(at: root)
    }

    @MainActor private func serve(version: String, archive: Data = Data()) throws {
        let manifest = UpdateManifest(
            version: version, notes: "Notes for \(version)", url: "https://\(host!)/update.tar.gz",
            sha256: SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        )
        UpdateStubProtocol.serve([
            "/latest.json": try JSONEncoder().encode(manifest), "/update.tar.gz": archive
        ], host: host)
    }

    @MainActor private func goOffline() { UpdateStubProtocol.serve(nil, host: host) }

    @MainActor private func controller(relaunch: HeldRelaunch? = nil) throws -> SettingsController {
        let relaunch = relaunch ?? HeldRelaunch()
        let suite = "OSDrop.updates.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UpdateStubProtocol.self]
        var environment = AppUpdater.Environment()
        environment.temporaryDirectory = root
        environment.codesign = { arguments in
            .init(status: 0, stdout: "", stderr: arguments.first == "-dvv" ? "TeamIdentifier=FIXTURE123\n" : "", truncated: false)
        }
        let executable = installed.appendingPathComponent("Contents/MacOS/OSDrop")
        let manifest = "https://\(host!)/latest.json"
        let updater = AppUpdater(
            currentVersionProvider: { "1.0.0" },
            currentExecutableProvider: { executable },
            manifestURLProvider: { (manifest, false) },
            configuration: config,
            environment: environment
        )
        return SettingsController(
            preferences: DropPreferences(defaults: defaults, keychain: InMemorySecretStore()),
            uploader: DropUploader(configuration: config), updater: updater, makeRelaunch: { relaunch }
        )
    }

    @MainActor private func wait(_ message: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Timed out waiting for \(message)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor private func check(_ controller: SettingsController, automatic: Bool) async throws {
        controller.checkForUpdates(automatic: automatic)
        try await wait("the update check") { !controller.checkingForUpdates }
    }

    // MARK: - Checks

    @MainActor func testFailedChecksKeepAKnownUpdateInstallable() async throws {
        try serve(version: "9.0.0")
        let controller = try controller()
        try await check(controller, automatic: true)
        let found = try XCTUnwrap(controller.updateInfo)
        XCTAssertEqual(found.newVersion, "9.0.0")

        goOffline()
        try await check(controller, automatic: true)
        XCTAssertEqual(controller.updateInfo, found, "A background failure should change nothing")

        try await check(controller, automatic: false)
        XCTAssertEqual(controller.updateInfo?.available, true)
        XCTAssertEqual(controller.updateInfo?.newVersion, "9.0.0")
        XCTAssertNotNil(controller.updateInfo?.error, "A requested check should report its failure")

        try serve(version: "1.0.0")
        try await check(controller, automatic: true)
        XCTAssertEqual(controller.updateInfo?.available, false)
        XCTAssertNil(controller.updateInfo?.newVersion)
        XCTAssertNil(controller.updateInfo?.error)
    }

    @MainActor func testBackgroundFailureIsShownWhenNoUpdateIsKnown() async throws {
        let controller = try controller()
        try await check(controller, automatic: true)
        XCTAssertNotNil(controller.updateInfo?.error)

        try serve(version: "1.0.0")
        try await check(controller, automatic: true)
        XCTAssertNil(controller.updateInfo?.error)
        goOffline()
        try await check(controller, automatic: true)
        XCTAssertNotNil(controller.updateInfo?.error)
        XCTAssertEqual(controller.updateInfo?.releaseNotes, "Notes for 1.0.0")
    }

    // MARK: - Quit during install

    @MainActor private func writeApp(_ app: URL, version: String) throws {
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = ["CFBundleIdentifier": AppUpdater.expectedBundleID, "CFBundleShortVersionString": version]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
    }

    @MainActor private func installedVersion() throws -> String? {
        let data = try Data(contentsOf: installed.appendingPathComponent("Contents/Info.plist"))
        return (try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])?["CFBundleShortVersionString"]
    }

    /// Runs a real install up to the point where the new app is starting.
    @MainActor private func startInstall(_ relaunch: HeldRelaunch) async throws -> SettingsController {
        try writeApp(installed, version: "1.0.0")
        let source = root.appendingPathComponent("source")
        try writeApp(source.appendingPathComponent("OS Drop.app"), version: "2.0.0")
        let archive = root.appendingPathComponent("update.tar.gz")
        let tar = try AppUpdater.runProcess("/usr/bin/tar", arguments: [
            "--no-mac-metadata", "-czf", archive.path, "-C", source.path, "OS Drop.app"
        ])
        XCTAssertEqual(tar.status, 0, tar.stderr)
        try serve(version: "2.0.0", archive: Data(contentsOf: archive))
        let controller = try controller(relaunch: relaunch)
        try await check(controller, automatic: false)
        controller.installAvailableUpdate()
        try await wait("the relaunch") { relaunch.launched || controller.updateInstallError != nil }
        XCTAssertNil(controller.updateInstallError)
        XCTAssertEqual(controller.updateProgress.value?.percent, 100)
        XCTAssertEqual(controller.installingVersion, "2.0.0")
        XCTAssertTrue(controller.installingUpdate)
        return controller
    }

    @MainActor func testQuitAfterDownloadFinishesTheUpdateAndLeavesNothingRunning() async throws {
        let relaunch = HeldRelaunch()
        let controller = try await startInstall(relaunch)
        var replies: [Bool] = []
        XCTAssertFalse(controller.quittingAfterUpdate)
        XCTAssertTrue(controller.deferQuitDuringInstall { replies.append($0) })
        XCTAssertTrue(controller.quittingAfterUpdate)
        XCTAssertEqual(replies, [])
        XCTAssertEqual(relaunch.quits, 0, "The new app must be confirmed before it is asked to quit")

        relaunch.finish()
        try await wait("the quit reply") { !replies.isEmpty }
        XCTAssertEqual(replies, [true])
        XCTAssertEqual(relaunch.quits, 1)
        XCTAssertNil(controller.installingVersion)
        XCTAssertFalse(controller.installingUpdate)
        XCTAssertFalse(controller.quittingAfterUpdate)
        XCTAssertEqual(try installedVersion(), "2.0.0")
    }

    @MainActor func testFailedRelaunchCancelsQuitAndShowsTheError() async throws {
        let relaunch = HeldRelaunch()
        let controller = try await startInstall(relaunch)
        var replies: [Bool] = []
        XCTAssertTrue(controller.deferQuitDuringInstall { replies.append($0) })
        relaunch.finish(.failure(AppUpdaterError.relaunchFailed("fixture")))
        try await wait("the quit reply") { !replies.isEmpty }
        XCTAssertEqual(replies, [false])
        XCTAssertEqual(relaunch.quits, 0)
        XCTAssertNil(controller.installingVersion)
        XCTAssertFalse(controller.installingUpdate)
        XCTAssertEqual(controller.updateInstallError?.contains("previous app was restored"), true)
        XCTAssertEqual(try installedVersion(), "1.0.0")
    }
}
