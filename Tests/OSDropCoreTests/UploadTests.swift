import Foundation
import XCTest
@testable import OSDropCore

private final class ChunkedResponse: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        if request.url?.scheme == "http" {
            client?.urlProtocol(self, didFailWithError: URLError(.appTransportSecurityRequiresSecureConnection))
            return
        }
        let code = request.value(forHTTPHeaderField: "X-Drop-Ping") == nil ? 201 : 400
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("prefix".utf8))
        for _ in 0..<16 {
            client?.urlProtocol(self, didLoad: Data(repeating: 65, count: 65536))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class UploadTests: XCTestCase {
    private func makeFile() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("hello world.txt")
        try Data("first".utf8).write(to: file)
        return file
    }

    func testLocalHostnamesGiveAnActionableErrorWhenATSRequiresHTTPS() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChunkedResponse.self]
        let uploader = DropUploader(configuration: config)
        let file = try makeFile()
        for suffix in ["internal", "test"] {
            let endpoint = "http://files.\(suffix)/upload"
            let result = await uploader.testHandshake(endpointRaw: endpoint, auth: .hmacSecret(""))
            XCTAssertFalse(result.ok)
            XCTAssertTrue(result.message.contains("HTTPS"))
            do {
                _ = try await uploader.uploadFile(at: file, endpointRaw: endpoint, auth: .hmacSecret(""),
                                                  routeHeader: nil, onProgress: { _ in })
                XCTFail("Unexpected success")
            } catch let DropUploadError.transportFailure(message) {
                XCTAssertEqual(message, result.message)
            }
        }
    }

    func testBoundedResponseForArchiveAndPing() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChunkedResponse.self]
        let client = DropUploader(configuration: config)
        let folder = try makeFile().deletingLastPathComponent()
        let endpoint = "https://os.example.com/drops"
        let result = try await client.uploadFile(
            at: folder, displayFilenameOverride: "Pictures", endpointRaw: endpoint,
            auth: .hmacSecret("test"), routeHeader: nil, onProgress: { _ in }
        )
        XCTAssertEqual(result.statusCode, 201)
        XCTAssertEqual(result.displayFilename, "Pictures.zip")
        XCTAssertGreaterThan(result.byteCount, 5)
        XCTAssertEqual(result.responseSnippet, "prefix" + String(repeating: "A", count: 234))
        let ping = await client.testHandshake(endpointRaw: endpoint, auth: .bearer("test"))
        XCTAssertFalse(ping.ok)
        XCTAssertEqual(ping.message, "HTTP 400: prefix" + String(repeating: "A", count: 114))
    }

    func testDestinationCanWithdrawApprovalAfterFolderPreparation() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChunkedResponse.self]
        let client = DropUploader(configuration: configuration)
        let folder = try makeFile().deletingLastPathComponent()
        do {
            _ = try await client.uploadFile(
                at: folder, displayFilenameOverride: "Pictures.zip", endpointRaw: "https://os.example.com/drops",
                auth: .bearer("test"), routeHeader: nil,
                onPrepared: { filename, size in
                    XCTAssertEqual(filename, "Pictures.zip")
                    XCTAssertGreaterThan(size, 5)
                    throw DropUploadError.transportFailure("Account changed")
                }, onProgress: { _ in XCTFail("Transfer started after sign-out") }
            )
            XCTFail("Sent a prepared upload without approval")
        } catch let DropUploadError.transportFailure(message) {
            XCTAssertEqual(message, "Account changed")
        }
    }

    func testStagedLinkKeepsSameFileBytesWhenSourceChanges() async throws {
        let file = try makeFile()
        let link = file.deletingLastPathComponent().appendingPathComponent("source.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let staged = try await DropUploader().prepareImmutablePayload(for: link, displayFilenameOverride: nil)
        defer { try? FileManager.default.removeItem(at: staged.stagingDir) }
        try Data("second".utf8).write(to: file, options: .atomic)
        XCTAssertEqual(try Data(contentsOf: staged.payloadURL), Data("first".utf8))
        XCTAssertEqual(staged.displayName, "source.txt")
    }

    func testAlreadyCancelledFolderTaskStopsBeforeArchiving() async throws {
        let folder = try makeFile().deletingLastPathComponent()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await DropUploader().prepareImmutablePayload(for: folder, displayFilenameOverride: nil)
        }
        do {
            let staged = try await task.value
            try? FileManager.default.removeItem(at: staged.stagingDir)
            XCTFail("Cancelled folder job created an archive")
        } catch is CancellationError {}
    }

    @MainActor
    func testUnavailableKeyCannotSilentlyBecomeUnsignedOrLoseItsError() throws {
        struct UnavailableStore: SecretStore {
            func readSecret(account: String) throws -> String? {
                if account == "webhook-signing-key" { throw KeychainError.unexpectedStatus(-25308) }
                return nil
            }
            func saveSecret(_ secret: String, account: String) throws {
                if account == "webhook-signing-key" { throw KeychainError.unexpectedStatus(-25308) }
            }
            func deleteSecret(account: String) throws { throw KeychainError.unexpectedStatus(-25308) }
        }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = DropPreferences(defaults: defaults, keychain: UnavailableStore())
        prefs.endpointURL = "https://os.example.com"
        prefs.authMode = .customWebhook
        XCTAssertFalse(prefs.isConfigured)
        XCTAssertFalse(prefs.updateSigningKey("unsaved"))
        XCTAssertTrue(prefs.signingKey.isEmpty)
        XCTAssertTrue(prefs.applyOAuthSignIn(OAuthSignInResult(
            baseURL: prefs.endpointURL, accessToken: "test", revocationEndpoint: prefs.endpointURL,
            account: OSAccountSnapshot(userName: "", userEmail: "", workspaceName: "", dropsEndpoint: prefs.endpointURL)
        )))
        XCTAssertNil(prefs.lastKeychainError)
        XCTAssertFalse(prefs.clearOAuthSession())
        XCTAssertNotNil(prefs.lastKeychainError)
        prefs.authMode = .customWebhook
        XCTAssertNotNil(prefs.lastKeychainError)
        XCTAssertThrowsError(try prefs.acceptDrops([.file(try makeFile())]))
    }
}
