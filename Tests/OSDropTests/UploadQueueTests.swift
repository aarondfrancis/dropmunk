import AppKit
import os
import XCTest
import OSDropCore
@testable import OSDrop

/// Separate host and response sequence for each test. Hold the first request
/// until an edit, disconnect or termination decision has happened.
private final class QueueServer: Sendable {
    struct State {
        var requests: [URLRequest] = []
        var holding = false
        var stopped = false
        var replies: [Int] = []
    }

    let state = OSAllocatedUnfairLock(initialState: State())
    let host = UUID().uuidString.lowercased() + ".example.org"
    var endpoint: String { "https://" + host }
    var requests: [URLRequest] { state.withLock { $0.requests } }

    init() { QueueProtocol.servers.withLock { $0[host] = self } }
    func remove() { QueueProtocol.servers.withLock { $0[host] = nil } }
    func release() { state.withLock { $0.holding = false } }
}

private final class QueueProtocol: URLProtocol, @unchecked Sendable {
    static let servers = OSAllocatedUnfairLock(initialState: [String: QueueServer]())
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    private var server: QueueServer? { Self.servers.withLock { $0[request.url?.host ?? ""] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func stopLoading() {
        stopped.withLock { $0 = true }
        server?.state.withLock { $0.stopped = true }
    }

    override func startLoading() {
        guard let server, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let status = server.state.withLock { state in
            state.requests.append(request)
            return state.replies.isEmpty ? 200 : state.replies.removeFirst()
        }
        Task {
            while server.state.withLock({ $0.holding }) && !stopped.withLock({ $0 }) {
                try? await Task.sleep(for: .milliseconds(5))
            }
            guard !stopped.withLock({ $0 }) else { return }
            if status == 0 {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let text = status == 404 ? "No route /private-marker" : #"{"message":"No route /private-marker"}"#
            client?.urlProtocol(self, didLoad: Data(text.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

@MainActor
private final class QueueFixture {
    let server = QueueServer()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let secrets = InMemorySecretStore()
    let defaults: UserDefaults
    let prefs: DropPreferences
    let queue: UploadQueue
    var results: [UploadQueue.Result] = []
    var settings = S3Settings()
    let id: UUID
    let board = NSPasteboard.withUniqueName()

    init(s3: Bool = true) throws {
        defaults = UserDefaults(suiteName: directory.lastPathComponent)!
        prefs = DropPreferences(defaults: defaults, keychain: secrets, historyDirectory: directory)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QueueProtocol.self]
        queue = UploadQueue(preferences: prefs, uploader: DropUploader(configuration: config))
        if s3 {
            settings.provider = .custom
            settings.bucket = "files"
            settings.accessKey = "fixture"
            settings.secretKey = "fixture"
            settings.endpoint = server.endpoint
            settings.afterUpload = .temporary
            settings.filename = .timestamped
            id = try prefs.saveS3(name: "Storage", settings: settings)
        } else {
            id = try prefs.saveWebhook(name: "Files", endpoint: server.endpoint + "/private-marker", signingKey: "fixture")
        }
        queue.completed = { [weak self] in self?.results.append($0) }
    }

    func close() {
        queue.stop()
        server.release()
        server.remove()
        board.releaseGlobally()
        defaults.removePersistentDomain(forName: directory.lastPathComponent)
        try? FileManager.default.removeItem(at: directory)
    }

    func reopen() -> DropPreferences {
        DropPreferences(defaults: defaults, keychain: secrets, historyDirectory: directory)
    }

    @discardableResult
    func send(_ items: [DroppedFileItem]) throws -> [QueuedDropJob] {
        let jobs = try prefs.acceptDrops(items)
        queue.enqueue(.init(jobs: jobs, displayID: 1, isRetry: false))
        return jobs
    }

    func wait(until condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        _ = try XCTUnwrap(condition() ? true : nil, "Timed out", file: file, line: line)
    }
}

final class UploadQueueTests: XCTestCase {
    private let image = DroppedFileItem.png(Data([1, 2, 3]))

    func testWebhookPingHeadersWithAndWithoutSigningKey() async throws {
        let server = QueueServer()
        defer { server.remove() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QueueProtocol.self]
        let uploader = DropUploader(configuration: config)
        let payload = Data(#"{"ping":true,"client":"os-drop"}"#.utf8)

        for secret in ["fixture", ""] {
            let ping = await uploader.testHandshake(
                endpointRaw: server.endpoint, auth: .hmacSecret(secret), routeHeader: "receipts"
            )
            XCTAssertTrue(ping.ok)
            XCTAssertEqual(ping.message, "200 OK · \(ping.latencyMs)ms")
            let request = try XCTUnwrap(server.requests.last)
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.timeoutInterval, 15)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Drop-Ping"), "1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Drop-Route"), "receipts")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Idempotency-Key"))
            let id = try XCTUnwrap(request.value(forHTTPHeaderField: "Webhook-Id"))
            let timestamp = try XCTUnwrap(request.value(forHTTPHeaderField: "Webhook-Timestamp"))
            let expected = WebhookSigner.sign(
                data: payload, secret: secret, webhookID: id, timestamp: try XCTUnwrap(Int64(timestamp))
            )
            XCTAssertEqual(request.value(forHTTPHeaderField: "Webhook-Signature"), expected.signature)
        }
    }

    @MainActor
    func testSharingEditKeepsQueuedUploadsAndCapturedExpiryButCanDisableAutoCopy() async throws {
        let f = try QueueFixture()
        defer { f.close() }
        f.server.state.withLock { $0.holding = true }
        let jobs = try f.send([image, image])
        try await f.wait { f.server.requests.count == 1 }
        var now = f.settings
        now.filename = .original
        now.expiry = .hour
        try f.prefs.saveS3(id: f.id, name: "Renamed", settings: now)
        f.server.release()
        try await f.wait { !f.queue.busy }
        XCTAssertEqual(f.server.requests.compactMap { $0.url?.lastPathComponent }, jobs.compactMap(\.objectKey))
        let result = try XCTUnwrap(f.results.first)
        XCTAssertEqual(try S3Clipboard.copyBatch(result, settings: f.settings, from: f.prefs, to: f.board), "2 links copied")
        XCTAssertEqual(f.board.string(forType: .string)?.components(separatedBy: "X-Amz-Expires=86400").count, 3)
        now.afterUpload = .none
        try f.prefs.saveS3(id: f.id, name: "Renamed", settings: now)
        let count = f.board.changeCount
        XCTAssertNil(try S3Clipboard.copyBatch(result, settings: f.settings, from: f.prefs, to: f.board))
        XCTAssertEqual(f.board.changeCount, count)
    }

    @MainActor
    func testChangedSecretBlocksSecondRequest() async throws {
        let f = try QueueFixture()
        defer { f.close() }
        f.server.state.withLock { $0.holding = true }
        try f.send([image, image])
        try await f.wait { f.server.requests.count == 1 }
        f.settings.secretKey = "new-secret"
        try f.prefs.saveS3(id: f.id, name: "Storage", settings: f.settings)
        f.server.release()
        try await f.wait { !f.queue.busy }
        XCTAssertEqual(f.server.requests.count, 1)
        XCTAssertEqual(f.prefs.recentDrops.map(\.status), [.failed, .delivered])
    }

    @MainActor
    func testPartialSuccessCopiesTwoOrderedLinks() async throws {
        let f = try QueueFixture()
        defer { f.close() }
        f.server.state.withLock { $0.replies = [200, 500, 200] }
        let jobs = try f.send([image, image, image])
        try await f.wait { !f.queue.busy }
        let result = try XCTUnwrap(f.results.first)
        XCTAssertEqual(try S3Clipboard.copyBatch(result, settings: f.settings, from: f.prefs, to: f.board), "2 of 3 links copied")
        let links = try XCTUnwrap(f.board.string(forType: .string)).components(separatedBy: "\n")
        XCTAssertEqual(links.map { URL(string: $0)?.lastPathComponent }, [jobs[0].objectKey, jobs[2].objectKey])
        XCTAssertEqual(f.prefs.recentDrops.map(\.status), [.delivered, .failed, .delivered])
    }

    @MainActor
    func testStoppedQuitAsksAndRepliesOnceAndKeepsBothRetryable() async throws {
        let f = try QueueFixture()
        defer { f.close() }
        f.server.state.withLock { $0.holding = true }
        let first = try XCTUnwrap(f.send([image]).first)
        try f.send([image])
        try await f.wait { f.server.requests.count == 1 }
        var choices = 0
        var replies: [Bool] = []
        for _ in 1...2 {
            XCTAssertEqual(f.queue.requestQuit(choose: { choices += 1; return .stop }, reply: { replies.append($0) }), .terminateLater)
        }
        try await f.wait { !replies.isEmpty }
        XCTAssertEqual(choices, 1)
        XCTAssertEqual(replies, [true])
        XCTAssertFalse(f.queue.busy)
        XCTAssertTrue(f.server.state.withLock { $0.stopped })
        let reopened = f.reopen()
        XCTAssertEqual(reopened.recentDrops.compactMap { reopened.makeRetryJob(for: $0).job }.count, 2)
        let dirs = try FileManager.default.contentsOfDirectory(at: FileManager.default.temporaryDirectory, includingPropertiesForKeys: nil)
        XCTAssertFalse(dirs.contains { $0.lastPathComponent.hasPrefix("osdrop-stage-") &&
            FileManager.default.fileExists(atPath: $0.appendingPathComponent(first.sourceURL.lastPathComponent).path) })
    }

    @MainActor
    func testCancelQuitThenWaitForBothBatches() async throws {
        let f = try QueueFixture()
        defer { f.close() }
        f.server.state.withLock { $0.holding = true }
        try f.send([image])
        try f.send([image])
        var replies: [Bool] = []
        XCTAssertEqual(f.queue.requestQuit(choose: { .cancel }, reply: { replies.append($0) }), .terminateCancel)
        XCTAssertTrue(replies.isEmpty)
        XCTAssertFalse(f.queue.quitting)
        XCTAssertEqual(f.queue.requestQuit(choose: { .wait }, reply: { replies.append($0) }), .terminateLater)
        f.server.release()
        try await f.wait { replies.count == 1 }
        XCTAssertEqual(replies, [true])
        XCTAssertEqual(f.server.requests.count, 2)
        XCTAssertEqual(f.reopen().recentDrops.map(\.status), [.delivered, .delivered])
    }

    @MainActor
    func testLostReplyAndRetryFromDiskUseSameObjectKey() async throws {
        let f = try QueueFixture()
        defer { f.close() }
        f.server.state.withLock { $0.replies = [0, 200] }
        let first = try XCTUnwrap(f.send([image]).first)
        try await f.wait { !f.queue.busy }
        let prefs = f.reopen()
        let record = try XCTUnwrap(prefs.recentDrops.first)
        XCTAssertTrue(record.statusDetail?.contains("Check delivery") == true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QueueProtocol.self]
        let q = UploadQueue(preferences: prefs, uploader: DropUploader(configuration: config))
        q.enqueue(.init(jobs: [try prefs.acceptRetry(record)], displayID: 1, isRetry: true))
        try await f.wait { !q.busy }
        XCTAssertEqual(f.server.requests.map { $0.url?.lastPathComponent }, [first.objectKey, first.objectKey])
        XCTAssertEqual(f.reopen().recentDrops.first?.status, .delivered)
    }

    @MainActor
    func testPrivatePathsAbsentFromErrorsAndJournal() async throws {
        let f = try QueueFixture(s3: false)
        defer { f.close() }
        f.server.state.withLock { $0.replies = [404, 400] }
        try f.send([image, image])
        try await f.wait { !f.queue.busy }
        XCTAssertEqual(f.prefs.recentDrops.map(\.statusDetail), ["Server returned HTTP 400", "Server returned HTTP 404"])
        XCTAssertFalse(try String(contentsOf: f.directory.appendingPathComponent("drops.json")).contains("private-marker"))
        let reopened = f.reopen()
        for record in reopened.recentDrops {
            XCTAssertEqual(try reopened.acceptRetry(record).id, record.id)
        }
    }

    @MainActor
    func testReplacedOrDeletedSourceFailsWithoutBlockingLaterFile() async throws {
        let f = try QueueFixture(s3: false)
        defer { f.close() }
        let a = f.directory.appendingPathComponent("a.txt")
        let b = f.directory.appendingPathComponent("b.txt")
        try FileManager.default.createDirectory(at: f.directory, withIntermediateDirectories: true)
        for url in [a, b] { try Data("old".utf8).write(to: url) }
        f.server.state.withLock { $0.holding = true }
        try f.send([image, .file(a), .file(b), image])
        try await f.wait { f.server.requests.count == 1 }
        try Data("new".utf8).write(to: a, options: .atomic)
        try FileManager.default.removeItem(at: b)
        f.server.release()
        try await f.wait { !f.queue.busy }
        XCTAssertEqual(f.prefs.recentDrops.map(\.status), [.delivered, .failed, .failed, .delivered])
        XCTAssertTrue(f.prefs.recentDrops[2].statusDetail?.contains("changed") == true)
        XCTAssertEqual(f.server.requests.count, 2)
    }

    @MainActor
    func testUnwritableJournalAfterDeliveryKeepsSuccessAndWarnsWithoutResending() async throws {
        let f = try QueueFixture()
        defer { f.close() }
        f.server.state.withLock { $0.holding = true }
        try f.send([image])
        try await f.wait { f.server.requests.count == 1 }
        let journal = f.directory.appendingPathComponent("drops.json")
        try FileManager.default.removeItem(at: journal)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
        f.server.release()
        try await f.wait { !f.queue.busy }
        XCTAssertEqual(f.prefs.recentDrops.first?.status, .delivered)
        XCTAssertNotNil(f.prefs.historyError)
        XCTAssertEqual(f.results.first?.delivered, 1)
        XCTAssertEqual(f.server.requests.count, 1)
    }

    @MainActor
    func testWaitingTwiceDeliversAndRepliesOnlyToTheFirstRequest() async throws {
        let f = try QueueFixture()
        defer { f.close() }
        f.server.state.withLock { $0.holding = true }
        try f.send([image])
        try await f.wait { f.server.requests.count == 1 }
        var replies: [Bool] = []
        XCTAssertEqual(f.queue.requestQuit(choose: { .wait }, reply: { replies.append($0) }), .terminateLater)
        await Task.yield()
        XCTAssertEqual(f.queue.requestQuit(choose: { .wait }, reply: { _ in XCTFail("Second reply") }), .terminateLater)
        XCTAssertTrue(replies.isEmpty)
        XCTAssertTrue(f.queue.quitting)

        f.server.release()
        try await f.wait { !replies.isEmpty }
        XCTAssertEqual(replies, [true])
        XCTAssertFalse(f.queue.busy)
        XCTAssertEqual(f.reopen().recentDrops.map(\.status), [.delivered])
    }

    @MainActor
    func testWaitCanBeChangedToStopAndRepliesOnlyOnce() async throws {
        let f = try QueueFixture()
        defer { f.close() }
        f.server.state.withLock { $0.holding = true }
        try f.send([image])
        try await f.wait { f.server.requests.count == 1 }
        var replies: [Bool] = []
        XCTAssertEqual(f.queue.requestQuit(choose: { .wait }, reply: { replies.append($0) }), .terminateLater)
        await Task.yield()
        XCTAssertEqual(f.queue.requestQuit(choose: { .stop }, reply: { _ in XCTFail("Duplicate reply") }), .terminateLater)
        try await f.wait { !replies.isEmpty }
        XCTAssertEqual(replies, [true])
        XCTAssertEqual(f.prefs.recentDrops.first?.status, .failed)
    }

    @MainActor
    func testWaitingThenCancellingAnswersFirstRequestAndKeepsSending() async throws {
        let f = try QueueFixture()
        defer { f.close() }
        f.server.state.withLock { $0.holding = true }
        try f.send([image, image])
        try await f.wait { f.server.requests.count == 1 }
        var replies: [Bool] = []
        let initial = f.queue.requestQuit(choose: {
            let nested = f.queue.requestQuit(choose: { XCTFail("Unexpected alert"); return .cancel },
                                             reply: { _ in XCTFail("Unexpected nested reply") })
            XCTAssertEqual(nested, .terminateCancel)
            return .wait
        }, reply: { replies.append($0) })
        XCTAssertEqual(initial, .terminateLater)
        await Task.yield()
        XCTAssertEqual(f.queue.requestQuit(choose: { .cancel }, reply: { _ in XCTFail("Second reply") }), .terminateCancel)
        XCTAssertEqual(replies, [false])
        XCTAssertFalse(f.queue.quitting)
        f.server.release()
        try await f.wait { !f.queue.busy }
        XCTAssertEqual(replies, [false])
        XCTAssertEqual(f.server.requests.count, 2)
        XCTAssertEqual(f.prefs.recentDrops.map(\.status), [.delivered, .delivered])
    }

    @MainActor
    private func useBearer(_ f: QueueFixture, maxBytes: Int64? = nil) throws {
        let id = try f.prefs.saveOAuthConnection(.init(
            baseURL: f.server.endpoint, accessToken: "test", revocationEndpoint: "",
            account: .init(userName: "Test", userEmail: "test@example.com", workspaceName: "Files",
                           destinations: [.init(id: "inbox", name: "Inbox", endpoint: f.server.endpoint + "/drops",
                                                maxBytes: maxBytes)], defaultDestinationID: "inbox")
        ))
        try f.prefs.setDefaultDestination(.init(connectionID: id, destinationID: "inbox"))
    }

    @MainActor
    func testOversizedFolderDoesNotSaveArchiveOrMakeRequest() async throws {
        let f = try QueueFixture()
        defer { f.close() }
        try useBearer(f, maxBytes: 1)
        let folder = f.directory.appendingPathComponent("Folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("file".utf8).write(to: folder.appendingPathComponent("file.txt"))
        try f.send([.file(folder)])
        try await f.wait { !f.queue.busy }
        let failed = try XCTUnwrap(f.reopen().recentDrops.first)
        XCTAssertEqual(failed.status, .failed)
        XCTAssertTrue(failed.statusDetail?.contains("Inbox") == true)
        XCTAssertEqual(failed.sourcePath, folder.path)
        XCTAssertNil(f.prefs.savedRetryPayload(for: failed))
        XCTAssertTrue(f.server.requests.isEmpty)
    }

    @MainActor
    func testWebhookFolderRetry() async throws { try await verifyFolderRetry(.customWebhook) }

    @MainActor
    func testBearerFolderRetry() async throws { try await verifyFolderRetry(.laravelOS) }

    @MainActor
    func testS3FolderRetry() async throws { try await verifyFolderRetry(.s3) }

    @MainActor
    private func verifyFolderRetry(_ mode: AuthMode) async throws {
        let f = try QueueFixture(s3: mode == .s3)
        defer { f.close() }
        if mode == .laravelOS { try useBearer(f) }
        let folder = f.directory.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let nested = folder.appendingPathComponent("file.txt")
        try Data("first".utf8).write(to: nested)
        f.server.state.withLock { $0.replies = [0, 200] }
        try f.send([.file(folder)])
        try Data([1]).write(to: folder.appendingPathComponent(".DS_Store"))
        try await f.wait { !f.queue.busy }
        let prefs = f.reopen()
        let record = try XCTUnwrap(prefs.recentDrops.first)
        let archive = try XCTUnwrap(prefs.savedRetryPayload(for: record))
        XCTAssertEqual(record.filename, "Contents.zip")
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
        try Data("changed".utf8).write(to: nested)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QueueProtocol.self]
        let q = UploadQueue(preferences: prefs, uploader: DropUploader(configuration: config))
        q.enqueue(.init(jobs: [try prefs.acceptRetry(record)], displayID: 1, isRetry: true))
        try await f.wait { !q.busy }
        let requests = f.server.requests
        XCTAssertEqual(requests.count, 2)
        let keys: [String]
        switch mode {
        case .laravelOS: keys = ["X-Drop-Filename", "Idempotency-Key", "X-Drop-SHA256"]
        case .customWebhook: keys = ["X-Drop-Filename", "Webhook-Id", "X-Drop-SHA256"]
        case .s3:
            keys = ["x-amz-content-sha256"]
            XCTAssertEqual(requests.first?.url?.path, requests.last?.url?.path)
            XCTAssertEqual(requests.first?.url?.lastPathComponent, record.objectKey)
        }
        for key in keys {
            let original = try XCTUnwrap(requests.first?.value(forHTTPHeaderField: key))
            XCTAssertEqual(requests.last?.value(forHTTPHeaderField: key), original)
        }
        XCTAssertEqual(prefs.recentDrops.first?.status, .delivered)
        XCTAssertEqual(f.reopen().recentDrops.first?.sourcePath, folder.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertEqual(try Data(contentsOf: nested), Data("changed".utf8))
    }

    @MainActor
    func testFIFOAndRejectionOnlyPauseMatchingBatches() async throws {
        let f = try QueueFixture(s3: false)
        defer { f.close() }
        f.server.state.withLock { $0.holding = true; $0.replies = [401, 200] }
        let first = try f.send([image, image])
        try await f.wait { f.server.requests.count == 1 }
        let second = try f.send([image])
        try f.prefs.saveWebhook(name: "Other", endpoint: f.server.endpoint + "/other", signingKey: "different", makeDefault: true)
        let third = try f.send([image])
        f.server.release()
        try await f.wait { !f.queue.busy }
        XCTAssertEqual(f.server.requests.map { $0.url?.path }, ["/private-marker", "/other"])
        XCTAssertEqual(f.results.map { $0.first.id }, [first[0].id, third[0].id])
        let stored = f.reopen().recentDrops
        XCTAssertEqual(stored.map(\.id), (first + second + third).reversed().map(\.id))
        XCTAssertEqual(stored.map(\.status), [.delivered, .failed, .failed, .failed])
    }

    func testProgressRejectsLateOrInvalidFractions() {
        var progress = UploadQueue.Progress()
        for fraction in [0.3, 0.8, 0.4, .nan, 1.1, 0.1] { _ = progress.advance(to: fraction) }
        XCTAssertEqual(progress.fraction, 0.8)
    }
}
