import AppKit
import MetalKit
import XCTest
@testable import OSDrop
import OSDropCore

final class PresentationTests: XCTestCase {
    @MainActor
    func testClearingDesktopDrawsGlassWithoutWaitingForIdleFrame() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires a Metal device") }
        let well = MercuryWellView(frame: CGRect(x: 0, y: 0, width: 148, height: 148))
        let probe = DrawProbe()
        well.delegate = probe
        well.setPresentation(visible: true, reduceMotion: false)
        defer { well.setPresentation(visible: false, reduceMotion: false) }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        let texture = try XCTUnwrap(device.makeTexture(descriptor: desc))
        well.applyBackdropFrame(BackdropFrame(
            texture: texture, captureRect: well.bounds, displayID: nil, luma: 0.5, crossfade: true
        ))
        let before = probe.frames
        well.applyBackdropFrame(nil)
        XCTAssertEqual(probe.frames, before + 1)
        XCTAssertFalse(well.isPaused)
        XCTAssertFalse(well.isTextureInUse(texture))
        well.applyBackdropFrame(nil)
        XCTAssertEqual(probe.frames, before + 1)
    }

    @MainActor
    func testHorizontalSpaceSwipeClearsOnceAndRecoversWhenCancelled() async throws {
        let transition = SpaceTransition()
        var events: [String] = []
        transition.onBegin = { events.append("glass") }
        transition.onSettle = { events.append("refresh") }
        transition.updateTouches(count: 2, center: CGPoint(x: 0.1, y: 0.4))
        transition.updateTouches(count: 2, center: CGPoint(x: 0.5, y: 0.4))
        transition.updateTouches(count: 3, center: CGPoint(x: 0.6, y: 0.4))
        transition.updateTouches(count: 3, center: CGPoint(x: 0.62, y: 0.6))
        transition.updateTouches(count: 4, center: CGPoint(x: 0.2, y: 0.4))
        XCTAssertTrue(events.isEmpty, "Scrolling, vertical gestures and finger count changes should not blank the well")

        transition.updateTouches(count: 4, center: CGPoint(x: 0.24, y: 0.4))
        XCTAssertEqual(events, ["glass"])
        transition.updateTouches(count: 4, center: CGPoint(x: 0.21, y: 0.4))
        transition.updateTouches(count: 0, center: .zero)
        XCTAssertTrue(transition.isActive)
        let deadline = ContinuousClock.now + .seconds(2)
        while transition.isActive, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(events, ["glass", "refresh"])

        transition.updateTouches(count: 3, center: CGPoint(x: 0.5, y: 0.4))
        transition.updateTouches(count: 3, center: CGPoint(x: 0.42, y: 0.4))
        XCTAssertTrue(transition.isActive)
        transition.cancel()
        XCTAssertFalse(transition.isActive)
        XCTAssertEqual(events, ["glass", "refresh", "glass"])
    }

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

private final class DrawProbe: NSObject, MTKViewDelegate {
    private(set) var frames = 0
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) { frames += 1 }
}
