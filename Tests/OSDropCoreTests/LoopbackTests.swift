import Foundation
import Network
import XCTest
@testable import OSDropCore

// Test callbacks should go directly to the ephemeral listener. The shared
// session can stall on system networking configuration before connecting.
func loadLoopbackCallback(_ url: URL) async throws -> (Data, URLResponse) {
    guard url.scheme == "http", url.host == "127.0.0.1" else { throw URLError(.badURL) }
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [:]
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    let browser = URLSession(configuration: config)
    defer { browser.invalidateAndCancel() }
    return try await browser.data(from: url)
}

final class LoopbackTests: XCTestCase {
    func testCancellationBeforeStartAndBeforeWait() async throws {
        let server = LoopbackCallbackServer()
        defer { server.stop() }
        let start = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await server.start(timeoutSeconds: 1)
        }
        do {
            _ = try await start.value
            XCTFail("Started while cancelled")
        } catch is CancellationError {}
        server.stop()
        do {
            _ = try await server.waitForCallback(timeoutSeconds: 1)
            XCTFail("Returned a callback after stop")
        } catch OAuthClientError.cancelled {}
    }

    func testCancelWhileWaiting() async throws {
        let server = LoopbackCallbackServer()
        _ = try await server.start(timeoutSeconds: 2)
        defer { server.stop() }
        let pending = Task { try await server.waitForCallback(timeoutSeconds: 2) }
        await Task.yield()
        pending.cancel()
        do {
            _ = try await pending.value
            XCTFail("Returned a callback after cancellation")
        } catch OAuthClientError.cancelled {}
    }

    func testSplitRequestLineAndDenialWhileWaiting() async throws {
        let server = LoopbackCallbackServer(expectedState: "example")
        let port = try await server.start(timeoutSeconds: 2)
        defer { server.stop() }
        let pending = Task { try await server.waitForCallback(timeoutSeconds: 3) }
        let connection = NWConnection(host: "127.0.0.1", port: .init(rawValue: port)!, using: .tcp)
        connection.start(queue: DispatchQueue(label: "osdrop.test-callback"))
        defer { connection.cancel() }
        for part in ["GET /callback?error=access_denied&sta", "te=example HTTP/1.1\r", "\nHost: localhost\r\n\r\n"] {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                connection.send(content: Data(part.utf8), completion: .contentProcessed { error in
                    if let error { cont.resume(throwing: error) }
                    else { cont.resume() }
                })
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let result = try await pending.value
        XCTAssertEqual(result.error, "access_denied")
        XCTAssertEqual(result.state, "example")
    }

    func testSecondStartDoesNotReplaceOriginalListener() async throws {
        let server = LoopbackCallbackServer()
        let port = try await server.start(timeoutSeconds: 2)
        defer { server.stop() }
        do {
            _ = try await server.start(timeoutSeconds: 2)
            XCTFail("A server instance should only start once")
        } catch OAuthClientError.loopbackFailed {}
        let url = URL(string: "http://127.0.0.1:\(port)/callback?code=example")!
        _ = try await loadLoopbackCallback(url)
        let result = try await server.waitForCallback(timeoutSeconds: 2)
        XCTAssertEqual(result.code, "example")
    }
}
