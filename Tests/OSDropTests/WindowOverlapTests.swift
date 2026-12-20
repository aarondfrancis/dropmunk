import AppKit
import XCTest
@testable import OSDrop

private actor WindowListFixture {
    private(set) var reads = 0
    private var gate: CheckedContinuation<Void, Never>?

    func read(_ rect: CGRect) async -> [WindowOverlapWatcher.Window] {
        reads += 1
        let id = reads
        if id == 1 || id == 4 {
            await withCheckedContinuation { gate = $0 }
        }
        // A repeated result on the third read should not trigger a screenshot.
        return [.init(id: id == 3 ? 2 : id, bounds: rect)]
    }

    func resume() {
        gate?.resume()
        gate = nil
    }

    func waitForReads(_ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while reads < count, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(reads, count)
    }
}

final class WindowOverlapTests: XCTestCase {
    @MainActor
    func testBurstUsesSinglePendingScanAndIgnoresLateAndUnchangedWindows() async throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let source = WindowListFixture()
        let watcher = WindowOverlapWatcher { await source.read($0) }
        defer { watcher.watch(nil) }
        var changes = 0
        watcher.onChange = { changes += 1 }
        watcher.watch(screen.frame)
        try await source.waitForReads(1)
        for _ in 0..<200 { watcher.scan() }
        await source.resume()
        try await source.waitForReads(2)
        let deadline = ContinuousClock.now + .seconds(2)
        while changes == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(changes, 1)
        watcher.scan()
        try await source.waitForReads(3)
        watcher.scan()
        try await source.waitForReads(4)
        watcher.watch(nil)
        await source.resume()
        watcher.scan()
        try await Task.sleep(for: .milliseconds(35))
        let reads = await source.reads
        XCTAssertEqual(reads, 4)
        XCTAssertEqual(changes, 1)
    }
}
