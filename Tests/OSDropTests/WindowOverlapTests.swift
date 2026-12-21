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
    func testDisplaysShareOneScanAndIgnoreLateAndUnchangedWindows() async throws {
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        let right = CGRect(x: 400, y: primaryTop - 116, width: 116, height: 116)
        let left = CGRect(x: -116, y: primaryTop + 492, width: 116, height: 116)
        let source = WindowListFixture()
        let watcher = WindowOverlapWatcher {
            // A portrait monitor extends above and to the left of the main screen in Quartz coordinates.
            await source.read(CGRect(x: -100, y: -600, width: 64, height: 64))
        }
        defer { watcher.watch([:]) }
        var changes: [CGDirectDisplayID] = []
        watcher.onChange = { changes.append($0) }
        watcher.watch([1: right, 2: left])
        try await source.waitForReads(1)
        for _ in 0..<200 { watcher.scan() }
        await source.resume()
        try await source.waitForReads(2)
        let deadline = ContinuousClock.now + .seconds(2)
        while changes.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(changes, [2])
        watcher.scan()
        try await source.waitForReads(3)
        watcher.scan()
        try await source.waitForReads(4)
        watcher.watch([:])
        await source.resume()
        watcher.scan()
        try await Task.sleep(for: .milliseconds(35))
        let reads = await source.reads
        XCTAssertEqual(reads, 4)
        XCTAssertEqual(changes, [2])
    }
}
