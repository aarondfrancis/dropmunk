import Foundation
import XCTest
@testable import OSDropCore

final class DestinationReceiverTests: XCTestCase {
    /// Exercise real HTTP, the ephemeral callback and the exact server fixture in the spec.
    /// The browser step follows the demo's automatic approval without opening a window.
    @MainActor
    func testSignInSendToBothEndpointsAndRevoke() async throws {
        let suite = "dropmunk.demo.\(UUID())"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let log = dir.appendingPathComponent("demo.log")
        try Data().write(to: log)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let demo = Process()
        demo.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        demo.arguments = ["node", root.appendingPathComponent("scripts/test-destinations.mjs").path]
        demo.environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin", "PORT": "0"]
        demo.standardOutput = output
        try demo.run()
        defer {
            if demo.isRunning { demo.terminate() }
            demo.waitUntilExit()
        }
        let deadline = ContinuousClock.now + .seconds(5)
        var origin = ""
        while origin.isEmpty && demo.isRunning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
            origin = try String(contentsOf: log, encoding: .utf8).components(separatedBy: "\n")[0]
        }
        let base = try XCTUnwrap(URL(string: origin))
        guard base.host == "127.0.0.1", base.port != nil else { return XCTFail("Demo failed to start") }
        let client = OAuthClient()
        let signIn = try await client.signIn(rawBaseURL: origin, clientName: "Dropmunk integration test") { url in
            guard url.host == "127.0.0.1", url.port == base.port else { return false }
            let response = try? await loadLoopbackCallback(url).1
            return (response as? HTTPURLResponse)?.statusCode == 200 && response?.url?.path == "/callback"
        }
        XCTAssertEqual(signIn.dropScope, .destinations)
        XCTAssertEqual(signIn.account.destinations.map(\.id), ["inbox", "receipts"])
        let prefs = DropPreferences(defaults: defaults, keychain: InMemorySecretStore(), historyDirectory: dir)
        try prefs.saveOAuthConnection(signIn)
        XCTAssertEqual(prefs.activeDestinationLabel, "Inbox")
        let uploader = DropUploader()
        for target in prefs.destinations {
            let file = dir.appendingPathComponent("Test \(target.name).txt")
            let data = Data(target.name.utf8)
            try data.write(to: file)
            let job = try XCTUnwrap(prefs.acceptDrops([.file(file)], to: target.id).first)
            let ping = await uploader.testHandshake(endpointRaw: job.endpointURL, auth: job.auth)
            XCTAssertTrue(ping.ok)
            let response = try await uploader.uploadFile(
                at: file, endpointRaw: job.endpointURL, auth: job.auth, routeHeader: job.routeHeader,
                onPrepared: { @MainActor _, size in try prefs.validatePreparedUpload(job, byteCount: size) },
                onProgress: { _ in }
            )
            XCTAssertEqual(response.statusCode, 200)
            XCTAssertEqual(response.byteCount, Int64(data.count))
            let snippet = try XCTUnwrap(response.responseSnippet)
            XCTAssertTrue(snippet.contains("\"destination\":\"\(target.id.destinationID)\""))
        }
        let lines = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(lines.contains("Inbox received 5 bytes (discarded)"))
        XCTAssertTrue(lines.contains("Receipts received 8 bytes (discarded)"))
        XCTAssertFalse(lines.contains(signIn.accessToken))
        let revoked = await client.revoke(
            revocationEndpoint: signIn.revocationEndpoint, token: signIn.accessToken,
            baseURL: base, clientID: signIn.clientID
        )
        XCTAssertTrue(revoked)
        let denied = await uploader.testHandshake(endpointRaw: prefs.activeEndpointURL, auth: .bearer(signIn.accessToken))
        XCTAssertEqual(denied.statusCode, 401)
    }
}
