import AppKit
import Metal
import XCTest
@testable import OSDrop
import OSDropCore

private actor DeferredScreenshot: ScreenshotCapturing {
    private var pending: CheckedContinuation<CGImage?, Never>?
    private(set) var requests: [CGRect] = []
    func invalidate() {}

    func capture(displayID: CGDirectDisplayID?, captureRect: CGRect, backingScale: CGFloat, wallpaperOnly: Bool) async -> CGImage? {
        requests.append(captureRect)
        if requests.count == 1 {
            return await withCheckedContinuation { pending = $0 }
        }
        return image()
    }

    private func image() -> CGImage? {
        CGContext(
            data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage()
    }

    func completeFirstRequest(success: Bool = false) {
        pending?.resume(returning: success ? image() : nil)
        pending = nil
    }
}

final class CaptureTests: XCTestCase {
    @MainActor
    func testSpaceChangeClearsBothTexturesAndDiscardsLateDesktopCapture() async throws {
        guard let device = MTLCreateSystemDefaultDevice(), let screen = NSScreen.screens.first else {
            throw XCTSkip("Requires a display and a Metal device")
        }
        let rect = CGRect(x: 0, y: 0, width: 148, height: 148)
        let well = MercuryWellView(frame: rect)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        let first = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let second = try XCTUnwrap(device.makeTexture(descriptor: desc))
        for texture in [first, second] {
            well.applyBackdropFrame(BackdropFrame(
                texture: texture, captureRect: rect, displayID: screen.displayID, luma: 0.5, crossfade: true
            ))
        }
        XCTAssertTrue(well.isTextureInUse(first))
        XCTAssertTrue(well.isTextureInUse(second))

        let source = DeferredScreenshot()
        let service = BackdropCaptureService(device: device, screenshotSession: source, checkPermission: { true })
        var frames: [BackdropFrame?] = []
        service.onBackdropUpdated = { frame in
            frames.append(frame)
            well.applyBackdropFrame(frame)
        }
        let transition = SpaceTransition()
        transition.onBegin = { service.clearForSpaceChange() }
        transition.onSettle = { service.scheduleRefresh(for: screen, windowFrame: rect, mode: .snapshotAll) }
        service.requestLiveUpdate(for: screen, windowFrame: rect, mode: .snapshotAll)
        let deadline = ContinuousClock.now + .seconds(3)
        while await source.requests.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        transition.spaceChanged()
        XCTAssertTrue(transition.isActive)
        XCTAssertFalse(well.isTextureInUse(first))
        XCTAssertFalse(well.isTextureInUse(second))
        XCTAssertEqual(frames.count, 1)
        XCTAssertNil(frames.first ?? nil)
        await source.completeFirstRequest(success: true)
        transition.spaceChanged()
        while frames.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(transition.isActive)
        XCTAssertEqual(frames.count, 2)
        let fresh = try XCTUnwrap(frames.last ?? nil)
        XCTAssertTrue(well.isTextureInUse(fresh.texture))
        XCTAssertFalse(well.isTextureInUse(second))
        let requests = await source.requests
        XCTAssertEqual(requests.count, 2)
    }

    @MainActor
    func testOlderFailedCaptureCannotClearNewerFrameAndMissingWallpaperClearsIt() async throws {
        guard let device = MTLCreateSystemDefaultDevice(), let screen = NSScreen.screens.first else {
            throw XCTSkip("Requires a display and a Metal device")
        }
        let source = DeferredScreenshot()
        let service = BackdropCaptureService(
            device: device, screenshotSession: source, checkPermission: { true }, wallpaperURL: { _ in nil }
        )
        var frames: [BackdropFrame?] = []
        service.onBackdropUpdated = { frames.append($0) }
        let start = CGRect(x: screen.frame.minX + 80, y: screen.frame.minY + 80, width: 120, height: 120)
        service.scheduleRefresh(for: screen, windowFrame: start, mode: .snapshotAll)
        let deadline = ContinuousClock.now + .seconds(3)
        while await source.requests.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        let target = start.offsetBy(dx: 125, dy: 40)
        service.scheduleRefresh(for: screen, windowFrame: target, mode: .snapshotAll)
        while frames.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        await source.completeFirstRequest()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(service.status, .snapshotBehindWindow)
        let frame = try XCTUnwrap(frames.first ?? nil)
        let expected = DropCorner.displayTopLeftRect(windowFrame: target, screenFrame: screen.frame)
            .insetBy(dx: -56, dy: -56).intersection(CGRect(origin: .zero, size: screen.frame.size))
        XCTAssertEqual(frame.captureRect, expected)

        service.scheduleRefresh(for: screen, windowFrame: target, mode: .directWallpaper)
        while frames.count < 2, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(frames.count, 2)
        XCTAssertNil(frames.last ?? nil)
        XCTAssertEqual(service.status, .unavailable)
        service.cancelPendingCaptures()
    }

    @MainActor
    func testDeniedPermissionDoesNotStartLiveOrScheduledScreenshots() async throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let source = DeferredScreenshot()
        let service = BackdropCaptureService(device: nil, screenshotSession: source, checkPermission: { false })
        service.scheduleRefresh(for: screen, windowFrame: screen.frame, mode: .snapshotAll)
        service.requestLiveUpdate(for: screen, windowFrame: screen.frame, mode: .snapshotAll)
        let deadline = ContinuousClock.now + .seconds(1)
        while service.status != .permissionNeeded, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(service.status, .permissionNeeded)
        let requests = await source.requests
        XCTAssertTrue(requests.isEmpty)
        await source.completeFirstRequest()
    }
}
