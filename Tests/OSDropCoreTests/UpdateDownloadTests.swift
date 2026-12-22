import Foundation
import XCTest
@testable import OSDropCore

final class UpdateDownloadTests: XCTestCase {
    private var fixture: UpdateFixture!

    override func setUpWithError() throws { fixture = try UpdateFixture() }
    override func tearDown() { fixture.remove() }

    private final class ProgressLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Double] = []
        func append(_ value: Double) { lock.withLock { values.append(value) } }
        var percents: [Double] { lock.withLock { values } }
    }

    /// Every failure must leave the installed app and both folders as they were.
    private func assertFails(
        _ updater: AppUpdater, file: StaticString = #filePath, line: UInt = #line,
        matching expected: (AppUpdaterError) -> Bool
    ) async throws {
        let progress = ProgressLog()
        do {
            _ = try await updater.downloadAndInstall(launch: { _ in XCTFail("Unexpected launch", file: file, line: line) }) {
                progress.append($0.percent)
            }
            XCTFail("Expected the update to fail", file: file, line: line)
        } catch let error as AppUpdaterError {
            XCTAssertTrue(expected(error), "Unexpected error: \(error)", file: file, line: line)
        }
        XCTAssertFalse(progress.percents.contains(100), file: file, line: line)
        XCTAssertEqual(try fixture.installedVersion(), "1.0.0", file: file, line: line)
        XCTAssertEqual(try fixture.leftovers(), [], file: file, line: line)
    }

    private func split(_ data: Data, into count: Int) -> [Data] {
        let size = max(1, data.count / count)
        return stride(from: 0, to: data.count, by: size).map { Data(data[$0..<min($0 + size, data.count)]) }
    }

    func testVerifiedDownloadInstallsAndReportsCompletionOnce() async throws {
        let progress = ProgressLog()
        let launched = ProgressLog()
        let app = try await fixture.updater().downloadAndInstall(expectedVersion: "2.0.0", launch: { _ in launched.append(1) }) {
            progress.append($0.percent)
        }
        XCTAssertEqual(app.path, fixture.installed.path)
        XCTAssertEqual(launched.percents, [1])
        XCTAssertEqual(progress.percents.filter { $0 == 100 }, [100])
        XCTAssertEqual(progress.percents.last, 100)
        XCTAssertEqual(try fixture.installedVersion(), "2.0.0")
        XCTAssertEqual(try fixture.leftovers(), [])
    }

    func testWrongChecksumIsRejected() async throws {
        fixture.serveArchive(.init(chunks: [fixture.archive]), sha256: String(repeating: "0", count: 64))
        try await assertFails(fixture.updater()) { $0 == .checksumMismatch }
    }

    func testDeclaredAndStreamedSizeLimits() async throws {
        let small = Int64(fixture.archive.count - 1)
        let declared = fixture.updater(configure: { $0.maxArchiveBytes = small })
        try await assertFails(declared) { $0 == .archiveTooLarge }

        // Chunked responses declare no length, so only the byte count can stop them.
        var body = Data(String(fixture.archive.count, radix: 16).utf8) + Data("\r\n".utf8)
        body += fixture.archive + Data("\r\n0\r\n\r\n".utf8)
        fixture.serveArchive(.init(headers: ["Transfer-Encoding": "chunked"], chunks: [body]))
        let streamed = fixture.updater(configure: { $0.maxArchiveBytes = small })
        try await assertFails(streamed) { $0 == .archiveTooLarge }
    }

    func testChunkedFixtureDoesNotDeclareContentLength() async throws {
        fixture.server.route("/chunked", .init(
            headers: ["transfer-encoding": "chunked"], chunks: [Data("4\r\ntest\r\n0\r\n\r\n".utf8)]
        ))
        let url = try XCTUnwrap(URL(string: fixture.server.url("/chunked")))
        let (data, response) = try await URLSession.shared.data(from: url)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertNil(http.value(forHTTPHeaderField: "Content-Length"))
        XCTAssertEqual(data, Data("test".utf8))
    }

    func testTruncatedDownloadIsRejected() async throws {
        let half = Data(fixture.archive.prefix(fixture.archive.count / 2))
        fixture.serveArchive(.init(chunks: [half], contentLength: fixture.archive.count))
        try await assertFails(fixture.updater()) {
            if case .networkError(let message) = $0 { return message.contains("download update archive") }
            return false
        }
    }

    func testHTTPErrorIsReported() async throws {
        fixture.serveArchive(.init(status: 503))
        try await assertFails(fixture.updater()) { $0 == .httpError(503) }
    }

    func testRedirectsFollowTheSameURLRules() async throws {
        fixture.server.route("/asset", .init(chunks: [fixture.archive]))
        fixture.serveArchive(.init(status: 302, headers: ["Location": "http://updates.invalid/asset"]))
        try await assertFails(fixture.updater()) { $0 == .httpError(302) }
        XCTAssertFalse(fixture.server.requests.contains("/asset"))

        fixture.serveArchive(.init(status: 302, headers: ["Location": fixture.server.url("/asset")]))
        _ = try await fixture.updater().downloadAndInstall(launch: { _ in })
        XCTAssertTrue(fixture.server.requests.contains("/asset"))
        XCTAssertEqual(try fixture.installedVersion(), "2.0.0")
    }

    func testFullDiskIsReported() async throws {
        let updater = fixture.updater(configure: { $0.writeArchive = { _, _ in throw POSIXError(.ENOSPC) } })
        try await assertFails(updater) {
            guard case .installFailed(let message) = $0 else { return false }
            return message.contains("Could not save the update archive")
        }
    }

    func testCancellationStopsTheDownload() async throws {
        fixture.serveArchive(.init(chunks: [Data(fixture.archive.prefix(64))], contentLength: fixture.archive.count, stalls: true))
        let updater = fixture.updater()
        let task = Task { try await updater.downloadAndInstall(launch: { _ in XCTFail("Unexpected launch") }) }
        while !fixture.server.requests.contains("/update.tar.gz") { try await Task.sleep(for: .milliseconds(10)) }
        let start = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertLessThan(start.duration(to: .now), .seconds(5))
        XCTAssertEqual(try fixture.installedVersion(), "1.0.0")
        XCTAssertEqual(try fixture.leftovers(), [])
    }

    /// The transfer outlasts the idle timeout several times over but never goes quiet that long.
    func testSlowSteadyDownloadOutlastsTheIdleTimeout() async throws {
        fixture.serveArchive(.init(chunks: split(fixture.archive, into: 12), interval: 0.25))
        let updater = fixture.updater(configure: { $0.idleTimeout = 1 })
        let start = ContinuousClock.now
        _ = try await updater.downloadAndInstall(launch: { _ in })
        XCTAssertGreaterThan(start.duration(to: .now), .seconds(2))
        XCTAssertEqual(try fixture.installedVersion(), "2.0.0")
    }

    func testStalledDownloadHitsTheIdleTimeout() async throws {
        fixture.serveArchive(.init(chunks: [Data(fixture.archive.prefix(64))], contentLength: fixture.archive.count, stalls: true))
        let start = ContinuousClock.now
        try await assertFails(fixture.updater(configure: { $0.idleTimeout = 1 })) {
            if case .networkError = $0 { return true }
            return false
        }
        XCTAssertLessThan(start.duration(to: .now), .seconds(15))
    }

    func testMaximumArchiveFitsTheTotalLimitOnASlowConnection() {
        let environment = AppUpdater.Environment()
        let oneMegabit = 1_000_000.0 / 8
        XCTAssertGreaterThan(environment.downloadTimeout, Double(environment.maxArchiveBytes) / oneMegabit)
        XCTAssertEqual(environment.idleTimeout, 30)
    }

    func testFailedCheckKeepsTheLastSuccessfulResultCached() async throws {
        let updater = fixture.updater()
        let found = await updater.checkNow()
        XCTAssertEqual(found.newVersion, "2.0.0")
        fixture.server.route("/latest.json", .init(status: 500))
        let failed = await updater.checkNow()
        XCTAssertNotNil(failed.error)
        XCTAssertFalse(failed.available)
        let cached = await updater.latestCached()
        XCTAssertEqual(cached, found)
    }
}
