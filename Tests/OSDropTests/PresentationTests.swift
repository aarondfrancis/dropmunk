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
        XCTAssertTrue(well.isPaused)
        XCTAssertTrue(well.enableSetNeedsDisplay)
        XCTAssertFalse(well.isTextureInUse(texture))
        well.applyBackdropFrame(nil)
        XCTAssertEqual(probe.frames, before + 1)

        well.setUploading(true, progress: 0.5)
        well.applyBackdropFrame(BackdropFrame(
            texture: texture, captureRect: well.bounds, displayID: nil, luma: 0.5, crossfade: false
        ))
        well.applyBackdropFrame(nil)
        XCTAssertEqual(probe.frames, before + 2)
        XCTAssertFalse(well.isPaused, "Clearing the desktop must not interrupt an upload")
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

    // MetalKit delivers on-demand draw callbacks when the view belongs to a window.
    // Keep the panel offscreen throughout the test.
    @MainActor
    private func makePanel() throws -> DropPanel {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Requires a Metal device") }
        _ = NSApplication.shared
        return DropPanel(frame: CGRect(x: 0, y: 0, width: 148, height: 148))
    }

    @MainActor
    func testWellDrawsOnDemandWhenIdleOrMotionIsReducedAndStopsWhenHidden() async throws {
        let panel = try makePanel()
        defer { panel.contentView = nil }
        let well = panel.mercuryView
        let probe = DrawProbe()
        well.delegate = probe
        XCTAssertTrue(well.isPaused)
        try await probe.expectDraw { well.setPresentation(visible: true, reduceMotion: false) }
        XCTAssertTrue(well.isPaused)
        XCTAssertTrue(well.enableSetNeedsDisplay)
        let idleCount = probe.frames
        well.advanceAnimation(by: 0.1)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(probe.frames, idleCount, "An idle frame must not schedule another frame")
        try await probe.expectDraw { well.gravity = 0.5 }
        well.setUploading(true, progress: 0.25)
        XCTAssertFalse(well.isPaused)
        XCTAssertFalse(well.enableSetNeedsDisplay)
        XCTAssertEqual(well.preferredFramesPerSecond, 120)
        well.setPresentation(visible: false, reduceMotion: false)
        XCTAssertTrue(well.isPaused)
        XCTAssertFalse(well.enableSetNeedsDisplay)
        try await probe.expectDraw { well.setPresentation(visible: true, reduceMotion: true) }
        try await probe.expectDraw { well.setUploading(true, progress: 0.75) }
        well.setUploading(false, progress: 0)
        XCTAssertTrue(well.isPaused)
        XCTAssertTrue(well.enableSetNeedsDisplay)
    }

    @MainActor
    func testHoverSleepsUntilPointerMovesOrLeaves() throws {
        let panel = try makePanel()
        defer { panel.contentView = nil }
        let well = panel.mercuryView
        well.setPresentation(visible: true, reduceMotion: false)
        defer { well.setPresentation(visible: false, reduceMotion: false) }
        func crossing(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.enterExitEvent(
                with: type, location: CGPoint(x: 74, y: 74), modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 1, trackingNumber: 1, userData: nil
            ))
        }
        well.mouseEntered(with: try crossing(.mouseEntered))
        XCTAssertFalse(well.isPaused)
        for _ in 0..<6 { well.advanceAnimation(by: 0.1) }
        XCTAssertTrue(well.isPaused)

        let movement = try XCTUnwrap(NSEvent.mouseEvent(
            with: .mouseMoved, location: CGPoint(x: 40, y: 80), modifierFlags: [], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, eventNumber: 2, clickCount: 0, pressure: 0
        ))
        well.mouseMoved(with: movement)
        XCTAssertFalse(well.isPaused)
        for _ in 0..<6 { well.advanceAnimation(by: 0.1) }
        XCTAssertTrue(well.isPaused)
        well.mouseExited(with: try crossing(.mouseExited))
        XCTAssertFalse(well.isPaused)
        for _ in 0..<6 { well.advanceAnimation(by: 0.1) }
        XCTAssertTrue(well.isPaused)
    }

    @MainActor
    func testUploadAndFeedbackReturnToIdleAfterSettling() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Requires a Metal device") }
        let well = MercuryWellView(frame: CGRect(x: 0, y: 0, width: 148, height: 148))
        well.setPresentation(visible: true, reduceMotion: false)
        defer { well.setPresentation(visible: false, reduceMotion: false) }
        well.setUploading(true, progress: 0.25)
        for _ in 0..<6 { well.advanceAnimation(by: 0.1) }
        XCTAssertFalse(well.isPaused)
        XCTAssertEqual(well.preferredFramesPerSecond, 30)
        well.setUploading(true, progress: 1)
        XCTAssertEqual(well.preferredFramesPerSecond, 120)
        well.triggerSuccessPulse()
        for _ in 0..<6 { well.advanceAnimation(by: 0.1) }
        XCTAssertFalse(well.isPaused)
        for _ in 0..<5 { well.advanceAnimation(by: 0.1) }
        XCTAssertTrue(well.isPaused)

        well.triggerErrorFlash()
        XCTAssertFalse(well.isPaused)
        for _ in 0..<20 { well.advanceAnimation(by: 0.1) }
        XCTAssertFalse(well.isPaused)
        for _ in 0..<8 { well.advanceAnimation(by: 0.1) }
        XCTAssertTrue(well.isPaused)
    }

    @MainActor
    func testLiveSnapshotsDrawOnDemandAndCrossfadesStopAfterBlending() async throws {
        let panel = try makePanel()
        let device = try XCTUnwrap(panel.mercuryView.device)
        defer { panel.contentView = nil }
        let well = panel.mercuryView
        let probe = DrawProbe()
        well.delegate = probe
        try await probe.expectDraw { well.setPresentation(visible: true, reduceMotion: false) }
        defer { well.setPresentation(visible: false, reduceMotion: false) }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        let first = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let second = try XCTUnwrap(device.makeTexture(descriptor: desc))
        try await probe.expectDraw {
            well.applyBackdropFrame(BackdropFrame(
                texture: first, captureRect: well.bounds, displayID: nil, luma: 0.2, crossfade: false
            ))
        }
        XCTAssertTrue(well.isPaused)
        well.applyBackdropFrame(BackdropFrame(
            texture: second, captureRect: well.bounds, displayID: nil, luma: 0.8, crossfade: true
        ))
        XCTAssertFalse(well.isPaused)
        well.advanceAnimation(by: 0.1)
        XCTAssertTrue(well.isTextureInUse(first))
        for _ in 0..<5 { well.advanceAnimation(by: 0.1) }
        XCTAssertFalse(well.isTextureInUse(first))
        XCTAssertTrue(well.isPaused)
        try await probe.expectDraw {
            well.applyBackdropFrame(BackdropFrame(
                texture: first, captureRect: well.bounds, displayID: nil, luma: 0.3, crossfade: false
            ))
        }
        XCTAssertTrue(well.isPaused)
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

    @MainActor
    func expectDraw(_ change: () -> Void, file: StaticString = #filePath, line: UInt = #line) async throws {
        let before = frames
        change()
        let deadline = ContinuousClock.now + .seconds(2)
        while frames == before, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(frames, before, file: file, line: line)
    }
}
