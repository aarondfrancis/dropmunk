import AppKit
import Metal
import XCTest
@testable import OSDrop
import OSDropCore

final class PresentationTests: XCTestCase {
    @MainActor
    func testWellPausesWhenHiddenAndDrawsOnDemandForReducedMotion() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Requires a Metal device") }
        let well = MercuryWellView(frame: CGRect(x: 0, y: 0, width: 148, height: 148))
        XCTAssertTrue(well.isPaused)
        well.setPresentation(visible: true, reduceMotion: false)
        XCTAssertFalse(well.isPaused)
        XCTAssertEqual(well.preferredFramesPerSecond, 15)
        well.setUploading(true, progress: 0.25)
        XCTAssertEqual(well.preferredFramesPerSecond, 120)
        well.setPresentation(visible: false, reduceMotion: false)
        XCTAssertTrue(well.isPaused)
        XCTAssertFalse(well.enableSetNeedsDisplay)
        well.setPresentation(visible: true, reduceMotion: true)
        well.setUploading(false, progress: 0)
        XCTAssertTrue(well.isPaused)
        XCTAssertTrue(well.enableSetNeedsDisplay)
    }

    func testTextureRetiresOnlyAfterAllSubmittedFramesComplete() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires a Metal device") }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        let a = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let b = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let tracker = TextureInFlightTracker()
        let first = tracker.retain([a])
        let second = tracker.retain([a, b])
        tracker.release(second)
        XCTAssertTrue(tracker.isInFlight(a))
        XCTAssertFalse(tracker.isInFlight(b))
        tracker.release(first)
        XCTAssertFalse(tracker.isInFlight(a))
    }
}
