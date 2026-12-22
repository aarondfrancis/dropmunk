import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import OSDropCore

/// Drives `DropUploader` over real TCP connections to loopback servers on random ports.
final class UploadTransportTests: XCTestCase {
    private static let megabyte = 1 << 20
    /// Larger than the kernel's socket buffers, so the receiver's reads control the pace of the upload.
    private static let largeBody = 32 * megabyte

    // MARK: Timeouts

    func testDefaultTimeoutsLimitIdleTimeButAllowLongTransfers() {
        let config = URLSessionConfiguration.ephemeral
        _ = DropUploader(configuration: config)
        XCTAssertEqual(config.timeoutIntervalForRequest, 120)
        XCTAssertEqual(config.timeoutIntervalForResource, 604_800)
    }

    func testSlowSteadyUploadOutlastsIdleTimeoutAndScaledOldLimit() async throws {
        let server = try slowReceiver(duration: 3)
        let file = try makeFile(size: Self.largeBody)
        let started = ContinuousClock.now
        let response = try await makeUploader(idle: 1.5, resource: 60).uploadFile(
            at: file, endpointRaw: server.url, auth: .hmacSecret("test"), routeHeader: nil, onProgress: { _ in }
        )
        let elapsed = ContinuousClock.now - started
        XCTAssertEqual(response.statusCode, 201)
        XCTAssertGreaterThan(elapsed, .seconds(2.5), "Must outlast both the idle timeout and the limit in the next test")
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(request.bodyCount, Self.largeBody)
        XCTAssertEqual(request.bodySHA256, response.sha256Hex)
        XCTAssertEqual(request.headers["x-drop-sha256"], response.sha256Hex)
    }

    /// Shows that the receiver above really is slow enough to hit a total limit like the old 30 minutes.
    func testSameSlowUploadFailsWhenTotalTimeIsCapped() async throws {
        let server = try slowReceiver(duration: 3)
        let file = try makeFile(size: Self.largeBody)
        await assertTransportFailure {
            try await self.makeUploader(idle: 30, resource: 1).uploadFile(
                at: file, endpointRaw: server.url, auth: .hmacSecret("test"), routeHeader: nil, onProgress: { _ in }
            )
        }
        XCTAssertTrue(server.requests.isEmpty, "The receiver must not get a complete body")
    }

    func testStalledReceiverHitsIdleTimeout() async throws {
        let stalled = Flag()
        let server = try LoopbackHTTPServer { connection, server in
            var request = try connection.readHead()
            try connection.readBody(of: &request, upTo: 64 * 1024)
            stalled.set()
            // Keep the connection open, so only the client's own timeout can end the upload.
            server.waitUntilStopped()
        }
        addTeardownBlock { server.stop() }
        let file = try makeFile(size: Self.largeBody)
        let started = ContinuousClock.now
        await assertTransportFailure {
            try await self.makeUploader(idle: 1, resource: 60).uploadFile(
                at: file, endpointRaw: server.url, auth: .hmacSecret("test"), routeHeader: nil, onProgress: { _ in }
            )
        }
        let elapsed = ContinuousClock.now - started
        XCTAssertTrue(stalled.isSet, "The upload must fail after its body started")
        XCTAssertGreaterThan(elapsed, .seconds(0.8))
        XCTAssertLessThan(elapsed, .seconds(15))
        XCTAssertEqual(server.connectionCount, 1, "A timed-out upload must not be resent automatically")
        XCTAssertEqual(try stagedCopies(of: file), [])
    }

    // MARK: Redirects

    func testRedirectsAreRefusedWithoutContactingTheOtherServer() async throws {
        let file = try makeFile(size: 200_000)
        for status in [301, 307, 308] {
            for auth in [UploadAuth.bearer("private-token"), .hmacSecret("private-key")] {
                let other = try acceptingReceiver()
                let origin = try LoopbackHTTPServer { connection, server in
                    server.record(try connection.readRequest())
                    try connection.respond(status, headers: ["Location": other.url])
                }
                addTeardownBlock { origin.stop() }
                do {
                    _ = try await makeUploader().uploadFile(
                        at: file, endpointRaw: origin.url, auth: auth, routeHeader: "private-route", onProgress: { _ in }
                    )
                    XCTFail("HTTP \(status) was treated as delivered")
                } catch let DropUploadError.httpFailure(code, _) {
                    XCTAssertEqual(code, status)
                }
                XCTAssertEqual(origin.requests.map(\.bodyCount), [200_000])
                XCTAssertEqual(origin.connectionCount, 1)
                // Any followed request would have connected before uploadFile returned.
                XCTAssertEqual(other.connectionCount, 0, "HTTP \(status) reached the other server")
            }
        }
        XCTAssertEqual(try stagedCopies(of: file), [])
    }

    // MARK: Cancellation

    func testCancellingMidTransferClosesConnectionCleansUpAndAllowsNextUpload() async throws {
        let half = Self.largeBody / 2
        let halfRead = Flag(), cancelled = Flag(), closedEarly = Flag()
        let server = try LoopbackHTTPServer { connection, server in
            var request = try connection.readHead()
            guard request.contentLength == Self.largeBody else {
                try connection.readBody(of: &request)
                server.record(request)
                return try connection.respond(201)
            }
            try connection.readBody(of: &request, upTo: half)
            halfRead.set()
            // Reading on before the cancellation would let the upload finish.
            guard cancelled.wait(timeout: 10) else { return }
            // Bytes already in flight arrive before the close does.
            do {
                try connection.readBody(of: &request)
            } catch let error as POSIXError where error.code == .ECONNRESET {
                closedEarly.set()
            }
        }
        addTeardownBlock { server.stop() }
        let uploader = makeUploader()
        let file = try makeFile(size: Self.largeBody)
        let upload = Task {
            try await uploader.uploadFile(
                at: file, endpointRaw: server.url, auth: .bearer("test"), routeHeader: nil, onProgress: { _ in }
            )
        }
        defer { upload.cancel() }
        try await waitFor("half of the body") { halfRead.isSet }
        XCTAssertEqual(try stagedCopies(of: file).count, 1, "The staged copy should exist during the transfer")

        upload.cancel()
        do {
            _ = try await upload.value
            XCTFail("Cancelled upload was reported as delivered")
        } catch DropUploadError.cancelled {}
        XCTAssertEqual(try stagedCopies(of: file), [], "Cleanup must finish before the upload returns")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "The original must be kept")
        cancelled.set()
        try await waitFor("the connection to close") { closedEarly.isSet }
        XCTAssertTrue(server.requests.isEmpty)

        let next = try makeFile(size: 1000)
        let response = try await uploader.uploadFile(
            at: next, endpointRaw: server.url, auth: .bearer("test"), routeHeader: nil, onProgress: { _ in }
        )
        XCTAssertEqual(response.statusCode, 201)
        XCTAssertEqual(server.requests.map(\.bodySHA256), [response.sha256Hex])
    }

    // MARK: Lost responses and stable IDs

    func testWebhookRetryAfterLostResponseKeepsIDAndSignsAgain() async throws {
        let secret = "retry-key"
        let dropID = UUID()
        let (server, file) = try await uploadLosingFirstResponse(auth: .hmacSecret(secret), dropID: dropID)
        let first = try XCTUnwrap(server.requests.first)
        let firstTimestamp = try XCTUnwrap(first.headers["webhook-timestamp"].flatMap(Int64.init))
        // Timestamps have one-second precision.
        try await waitFor("the next second") { Int64(Date().timeIntervalSince1970) > firstTimestamp }

        // A new uploader stands in for the app after a restart.
        let response = try await makeUploader().uploadFile(
            at: file, endpointRaw: server.url, auth: .hmacSecret(secret), routeHeader: nil,
            dropID: dropID, onProgress: { _ in }
        )
        XCTAssertEqual(response.statusCode, 201)
        XCTAssertEqual(server.requests.count, 2)
        let retry = try XCTUnwrap(server.requests.last)
        let id = try XCTUnwrap(first.headers["webhook-id"])
        XCTAssertEqual(UUID(uuidString: id), dropID)
        XCTAssertEqual(retry.headers["webhook-id"], id)
        XCTAssertEqual(response.webhookID, id)
        XCTAssertEqual(retry.bodySHA256, first.bodySHA256)
        XCTAssertGreaterThan(try XCTUnwrap(retry.headers["webhook-timestamp"].flatMap(Int64.init)), firstTimestamp)
        XCTAssertNotEqual(retry.headers["webhook-signature"], first.headers["webhook-signature"])
        let body = try Data(contentsOf: file)
        for request in [first, retry] {
            XCTAssertTrue(WebhookSigner.verify(
                data: body, secret: secret, webhookID: id,
                timestamp: try XCTUnwrap(request.headers["webhook-timestamp"]),
                signatureHeader: try XCTUnwrap(request.headers["webhook-signature"])
            ))
        }
    }

    func testBearerRetryAfterLostResponseKeepsIdempotencyKey() async throws {
        let dropID = UUID()
        let (server, file) = try await uploadLosingFirstResponse(auth: .bearer("test"), dropID: dropID)
        let uploader = makeUploader()
        for id in [dropID, UUID()] {
            _ = try await uploader.uploadFile(
                at: file, endpointRaw: server.url, auth: .bearer("test"), routeHeader: nil,
                dropID: id, onProgress: { _ in }
            )
        }
        let keys = server.requests.map { $0.headers["idempotency-key"] }
        XCTAssertEqual(keys.count, 3)
        XCTAssertEqual(UUID(uuidString: try XCTUnwrap(keys[0])), dropID)
        XCTAssertEqual(keys[1], keys[0], "A retry must keep its key")
        XCTAssertNotEqual(keys[2], keys[0], "The same file dropped again is a new drop")
        XCTAssertEqual(server.requests.map { $0.headers["authorization"] }, Array(repeating: "Bearer test", count: 3))
    }

    // MARK: Helpers

    private func makeUploader(idle: TimeInterval = 10, resource: TimeInterval = 60) -> DropUploader {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.urlCredentialStorage = nil
        return DropUploader(configuration: config, idleTimeout: idle, resourceTimeout: resource)
    }

    /// The name is unique so staged copies can be told apart from those of other test processes.
    private func makeFile(size: Int) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("transport-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("\(UUID().uuidString).bin")
        let pattern = Data((0..<251).map { UInt8($0) })
        var data = Data(capacity: size + pattern.count)
        while data.count < size { data.append(pattern) }
        try data.prefix(size).write(to: file)
        return file
    }

    private func stagedCopies(of file: URL) throws -> [String] {
        let fm = FileManager.default
        return try fm.contentsOfDirectory(atPath: fm.temporaryDirectory.path).filter { name in
            name.hasPrefix("osdrop-stage-") && fm.fileExists(
                atPath: fm.temporaryDirectory.appendingPathComponent(name)
                    .appendingPathComponent(file.lastPathComponent).path
            )
        }
    }

    private func acceptingReceiver() throws -> LoopbackHTTPServer {
        let server = try LoopbackHTTPServer { connection, server in
            server.record(try connection.readRequest())
            try connection.respond(201)
        }
        addTeardownBlock { server.stop() }
        return server
    }

    /// Reads equal parts of the body on a fixed schedule, so it is never idle for long.
    private func slowReceiver(duration: Double) throws -> LoopbackHTTPServer {
        let server = try LoopbackHTTPServer { connection, server in
            var request = try connection.readHead()
            let steps = 60
            let started = ContinuousClock.now
            for step in 1...steps {
                try connection.readBody(of: &request, upTo: request.contentLength * step / steps)
                let due = started + .seconds(duration * Double(step) / Double(steps))
                let wait = (due - ContinuousClock.now) / .seconds(1)
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            }
            server.record(request)
            try connection.respond(201)
        }
        addTeardownBlock { server.stop() }
        return server
    }

    /// The server stores the first complete upload, then disconnects without answering it.
    private func uploadLosingFirstResponse(
        auth: UploadAuth, dropID: UUID
    ) async throws -> (LoopbackHTTPServer, URL) {
        let server = try LoopbackHTTPServer { connection, server in
            if server.record(try connection.readRequest()) > 1 { try connection.respond(201) }
        }
        addTeardownBlock { server.stop() }
        let file = try makeFile(size: 200_000)
        await assertTransportFailure {
            try await self.makeUploader().uploadFile(
                at: file, endpointRaw: server.url, auth: auth, routeHeader: nil, dropID: dropID, onProgress: { _ in }
            )
        }
        XCTAssertEqual(server.requests.map(\.bodyCount), [200_000], "Only the user may resend a drop")
        XCTAssertEqual(server.connectionCount, 1)
        XCTAssertEqual(try stagedCopies(of: file), [])
        return (server, file)
    }

    private func assertTransportFailure(
        file: StaticString = #filePath, line: UInt = #line, _ upload: () async throws -> UploadResponse
    ) async {
        do {
            let response = try await upload()
            XCTFail("Upload returned HTTP \(response.statusCode)", file: file, line: line)
        } catch DropUploadError.transportFailure(let message) {
            XCTAssertFalse(message.isEmpty, file: file, line: line)
        } catch {
            XCTFail("Expected a transport failure, got \(error)", file: file, line: line)
        }
    }

    private func waitFor(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw TimedOut(what: what) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private struct TimedOut: Error { let what: String }
}

private final class Flag: @unchecked Sendable {
    private let state = NSCondition()
    private var value = false
    var isSet: Bool { state.withLock { value } }

    func set() {
        state.withLock {
            value = true
            state.broadcast()
        }
    }

    /// Blocks the calling thread, so use this only from a server handler.
    func wait(timeout: TimeInterval) -> Bool {
        state.withLock {
            let deadline = Date(timeIntervalSinceNow: timeout)
            while !value && state.wait(until: deadline) {}
            return value
        }
    }
}

private struct ReceivedRequest {
    /// Names are lowercased.
    let headers: [String: String]
    var bodyCount = 0
    var hash = SHA256()
    var contentLength: Int { headers["content-length"].flatMap { Int($0) } ?? 0 }
    var bodySHA256: String { hash.finalize().map { String(format: "%02x", $0) }.joined() }
}

/// A minimal HTTP/1.1 server. Plain sockets let a test decide exactly when bytes are read,
/// and when a connection closes. Each connection serves one request on its own thread.
private final class LoopbackHTTPServer: @unchecked Sendable {
    typealias Handler = @Sendable (LoopbackConnection, LoopbackHTTPServer) throws -> Void

    let url: String
    private let listener: Int32
    private let handler: Handler
    private let state = NSCondition()
    private var stopped = false
    private var open: Set<Int32> = []
    private var accepted = 0
    private var received: [ReceivedRequest] = []

    var requests: [ReceivedRequest] { state.withLock { received } }
    var connectionCount: Int { state.withLock { accepted } }

    init(handler: @escaping Handler) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.posixError() }
        // Accepted sockets inherit this. A small window keeps the sender in step with our reads.
        var window: Int32 = 128 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &window, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ready = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && listen(fd, 8) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard ready else {
            let error = Self.posixError()
            close(fd)
            throw error
        }
        listener = fd
        url = "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/drops"
        self.handler = handler
        Thread.detachNewThread { self.acceptConnections() }
    }

    /// Returns the number of requests recorded so far.
    @discardableResult
    func record(_ request: ReceivedRequest) -> Int {
        state.withLock {
            received.append(request)
            return received.count
        }
    }

    func waitUntilStopped() {
        state.withLock {
            let deadline = Date(timeIntervalSinceNow: 30)
            while !stopped && state.wait(until: deadline) {}
        }
    }

    func stop() {
        state.withLock {
            stopped = true
            for fd in open { shutdown(fd, SHUT_RDWR) }
            state.broadcast()
        }
    }

    private func acceptConnections() {
        defer { close(listener) }
        while !state.withLock({ stopped }) {
            var event = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&event, 1, 50) > 0 else { continue }
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { continue }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var limit = timeval(tv_sec: 10, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
            state.withLock {
                accepted += 1
                open.insert(fd)
            }
            Thread.detachNewThread {
                // Errors here mean the client went away. Tests assert on what was recorded.
                try? self.handler(LoopbackConnection(fd: fd), self)
                self.state.withLock {
                    self.open.remove(fd)
                    close(fd)
                }
            }
        }
    }

    fileprivate static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

/// Used only by the thread that handles the connection.
private final class LoopbackConnection {
    private let fd: Int32
    private var buffered = Data()

    init(fd: Int32) { self.fd = fd }

    func readRequest() throws -> ReceivedRequest {
        var request = try readHead()
        try readBody(of: &request)
        return request
    }

    func readHead() throws -> ReceivedRequest {
        let end = Data("\r\n\r\n".utf8)
        while true {
            if let range = buffered.range(of: end) {
                let lines = String(decoding: buffered[..<range.lowerBound], as: UTF8.self)
                    .components(separatedBy: "\r\n").dropFirst()
                buffered = Data(buffered[range.upperBound...])
                var headers: [String: String] = [:]
                for line in lines {
                    guard let colon = line.firstIndex(of: ":") else { throw POSIXError(.EBADMSG) }
                    headers[line[..<colon].lowercased()] = line[line.index(after: colon)...]
                        .trimmingCharacters(in: .whitespaces)
                }
                return ReceivedRequest(headers: headers)
            }
            guard buffered.count < 64 * 1024 else { throw POSIXError(.EMSGSIZE) }
            buffered.append(try receive(4096))
        }
    }

    /// Reads until `limit` body bytes in total have arrived, or the whole body when omitted.
    func readBody(of request: inout ReceivedRequest, upTo limit: Int? = nil) throws {
        let target = min(limit ?? .max, request.contentLength)
        while request.bodyCount < target {
            let wanted = min(target - request.bodyCount, 256 * 1024)
            let chunk: Data
            if buffered.isEmpty {
                chunk = try receive(wanted)
            } else {
                chunk = Data(buffered.prefix(wanted))
                buffered = Data(buffered.dropFirst(wanted))
            }
            request.hash.update(data: chunk)
            request.bodyCount += chunk.count
        }
    }

    func respond(_ status: Int, headers: [String: String] = [:]) throws {
        var text = "HTTP/1.1 \(status) Test\r\nContent-Length: 0\r\nConnection: close\r\n"
        for (name, value) in headers { text += "\(name): \(value)\r\n" }
        var data = Data((text + "\r\n").utf8)
        while !data.isEmpty {
            let sent = data.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
            guard sent > 0 else { throw LoopbackHTTPServer.posixError() }
            data = Data(data.dropFirst(sent))
        }
    }

    private func receive(_ count: Int) throws -> Data {
        var chunk = Data(count: count)
        let read = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
        guard read >= 0 else { throw LoopbackHTTPServer.posixError() }
        guard read > 0 else { throw POSIXError(.ECONNRESET) }
        return chunk.prefix(read)
    }
}
