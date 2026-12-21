import AppKit
import MetalKit
import XCTest
@testable import OSDrop
import OSDropCore

final class PresentationTests: XCTestCase {
    @MainActor
    func testGlassIgnoresBoundPixelsAndDepthChangesItsShading() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires a Metal device") }
        let pipeline = try XCTUnwrap(MercuryWellView.pipeline(device: device, fromSource: true))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let side = 128
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: side, height: side, mipmapped: false
        )
        // A shared buffer also works on Intel Macs without shared textures.
        desc.storageMode = .private
        desc.usage = .renderTarget
        let output = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let byteCount = side * side * 4
        let readback = try XCTUnwrap(device.makeBuffer(length: byteCount, options: .storageModeShared))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store

        func draw(_ input: UInt8, _ uniforms: MercuryUniforms) throws -> Data {
            let image = WallpaperBitmap(bytes: Data([input, 0, 0, 255]), width: 1, height: 1, luma: 0.5)
            let texture = try XCTUnwrap(image.makeTexture(device: device))
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
            encoder.setRenderPipelineState(pipeline)
            var values = uniforms
            encoder.setFragmentBytes(&values, length: MemoryLayout<MercuryUniforms>.stride, index: 0)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            encoder.endEncoding()
            let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
            blit.copy(from: output, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                      sourceSize: MTLSize(width: side, height: side, depth: 1), to: readback,
                      destinationOffset: 0, destinationBytesPerRow: side * 4, destinationBytesPerImage: byteCount)
            blit.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            return Data(bytes: readback.contents(), count: byteCount)
        }

        let centerAlpha = (side / 2 * side + side / 2) * 4 + 3
        let glass = try draw(0, MercuryUniforms())
        XCTAssertLessThan(glass[centerAlpha], 100)
        XCTAssertGreaterThan(glass[centerAlpha], 0)
        for state in [MercuryUniforms(), MercuryUniforms(hover: 1), MercuryUniforms(drag: 1),
                      MercuryUniforms(upload: 1, progress: 0.62), MercuryUniforms(pulse: 0.42), MercuryUniforms(error: 1)] {
            let pixels = try draw(0, state)
            XCTAssertEqual(pixels, try draw(255, state))
            var deeper = state
            deeper.gravity = 1.8
            XCTAssertNotEqual(pixels, try draw(0, deeper))
            XCTAssertTrue(stride(from: 0, to: byteCount, by: 4).allSatisfy { offset in
                max(pixels[offset], pixels[offset + 1], pixels[offset + 2]) <= pixels[offset + 3]
            }, "Glass must be premultiplied for the transparent panel")
        }
        let wallpaper = MercuryUniforms(hasWallpaper: 1)
        XCTAssertNotEqual(try draw(0, wallpaper), try draw(255, wallpaper))
    }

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
        well.applyWallpaper(WallpaperFrame(
            texture: texture, displayID: 1, windowFrame: well.bounds, luma: 0.5
        ))
        let before = probe.frames
        well.applyWallpaper(nil)
        XCTAssertEqual(probe.frames, before + 1)
        XCTAssertTrue(well.isPaused)
        XCTAssertTrue(well.enableSetNeedsDisplay)
        XCTAssertNil(well.wallpaper)
        well.applyWallpaper(nil)
        XCTAssertEqual(probe.frames, before + 1)

        well.setUploading(true, progress: 0.5)
        well.applyWallpaper(WallpaperFrame(
            texture: texture, displayID: 1, windowFrame: well.bounds, luma: 0.5
        ))
        well.applyWallpaper(nil)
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
    func testWallpaperReplacementsDrawOnDemandAndNeverCrossfade() async throws {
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
        for texture in [first, second] {
            try await probe.expectDraw {
                well.applyWallpaper(WallpaperFrame(
                    texture: texture, displayID: 1, windowFrame: panel.frame, luma: 0.5
                ))
            }
            XCTAssertTrue(well.wallpaper?.texture === texture)
            XCTAssertTrue(well.isPaused)
            XCTAssertTrue(well.enableSetNeedsDisplay)
        }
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
