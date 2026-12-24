import AppKit
import MetalKit
import XCTest
@testable import OSDrop
import OSDropCore

final class PresentationTests: XCTestCase {
    @MainActor
    func testQuitAlertThroughAppKitCanCancelAndContinueTheQueue() async throws {
        let f = try AppFixture(self, holding: true)
        defer { f.close() }
        let screen = FakeScreen(id: 501, frame: CGRect(x: 0, y: 0, width: 1400, height: 900))
        f.app.reconcileDisplays([screen])
        let well = try XCTUnwrap(f.app.wells.first)
        XCTAssertTrue(f.app.mercuryView(well.view, didReceive: [.png(Data([1])), .png(Data([2]))]))
        try await f.wait("First upload started") { f.receiver.paths.count == 1 }
        var presented = false
        f.app.presentQuitAlert = { alert in
            presented = true
            XCTAssertEqual(alert.buttons.map(\.title), ["Finish Uploads and Quit", "Cancel", "Stop and Quit"])
            alert.window.alphaValue = 0
            // End this specific modal session as soon as AppKit enters it.
            let timer = Timer(timeInterval: 0.01, repeats: false) { _ in
                MainActor.assumeIsolated { NSApp.stopModal(withCode: .alertSecondButtonReturn) }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            defer { timer.invalidate() }
            return alert.runModal()
        }
        XCTAssertEqual(f.app.applicationShouldTerminate(NSApp), .terminateCancel)
        XCTAssertTrue(presented)
        f.receiver.release()
        try await f.wait("Cancelled quit left the queue running") { well.hud.current?.kind == .success }
        XCTAssertEqual(f.receiver.paths.count, 2)
        XCTAssertEqual(f.app.applicationShouldTerminate(NSApp), .terminateNow)
    }

    @MainActor
    func testQuickLinksPauseExpiryAndDismissOnOutsidePress() throws {
        let f = try AppFixture(self)
        defer { f.close() }
        let screen = FakeScreen(id: 502, frame: CGRect(x: 0, y: 0, width: 1400, height: 900))
        f.app.reconcileDisplays([screen])
        let well = try XCTUnwrap(f.app.wells.first)
        let hud = well.hud
        hud.show(text: "Sent", kind: .success, anchoredTo: well.panel.frame, corner: .topRight)
        hud.offerLinks(publicLink: true, visibleFrame: screen.visibleFrame) { _ in XCTFail("Unexpected selection") }
        let panel = try XCTUnwrap(hud.quickActions)
        let expiration = try XCTUnwrap(hud.dismissal)
        hud.updateLinkHover(true)
        XCTAssertTrue(expiration.isCancelled)
        XCTAssertNil(hud.dismissal)
        hud.updateLinkHover(false)
        XCTAssertNotNil(hud.dismissal)
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        f.app.handleInput(click, global: false)
        XCTAssertTrue(hud.quickActions === panel)
        f.app.handleInput(click, global: true)
        XCTAssertNil(hud.quickActions)
        XCTAssertFalse(panel.isVisible)
        hud.updateLinkHover(false)
        XCTAssertNil(hud.dismissal)
    }

    @MainActor
    func testEditMenuRoutesCommandVToPaste() throws {
        _ = NSApplication.shared
        let menu = AppDelegate.makeMainMenu()
        let edit = try XCTUnwrap(menu.item(withTitle: "Edit")?.submenu)
        let paste = try XCTUnwrap(edit.item(withTitle: "Paste"))
        XCTAssertNil(paste.target, "AppKit must use the focused field's responder chain")
        XCTAssertEqual(paste.action, #selector(NSText.paste(_:)))
        XCTAssertEqual(paste.keyEquivalentModifierMask, .command)

        // Exercise key matching without reading or replacing the user's clipboard.
        let editor = PasteProbe()
        paste.target = editor
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: 0, context: nil, characters: "v", charactersIgnoringModifiers: "v",
            isARepeat: false, keyCode: 9
        ))
        XCTAssertTrue(menu.performKeyEquivalent(with: event))
        XCTAssertTrue(editor.didPaste)
    }

    @MainActor
    func testGlassIgnoresBoundPixelsAndDepthChangesItsShading() throws {
        let renderer = try WellSnapshot()
        let draw = renderer.draw
        let side = renderer.side
        let byteCount = side * side * 4
        let centerAlpha = (side / 2 * side + side / 2) * 4 + 3
        let glass = try draw(0, MercuryUniforms())
        XCTAssertLessThan(glass[centerAlpha], 100)
        XCTAssertGreaterThan(glass[centerAlpha], 0)
        for state in [MercuryUniforms(), MercuryUniforms(hover: 1), MercuryUniforms(watching: 1),
                      MercuryUniforms(drag: 1), MercuryUniforms(upload: 1, progress: 0.1, tuck: 0.75),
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
    func testShallowWellFadesAtRestAndKeepsInteractionFeedback() throws {
        let renderer = try WellSnapshot(side: 48)
        func coverage(_ depth: Float) throws -> Int {
            let pixels = try renderer.draw(0, MercuryUniforms(gravity: depth))
            return stride(from: 3, to: pixels.count, by: 4).reduce(0) { $0 + Int(pixels[$1]) }
        }
        let flat = try coverage(0)
        let shallow = try coverage(0.2)
        XCTAssertGreaterThan(flat, 0)
        XCTAssertLessThan(flat, shallow)
        XCTAssertLessThan(shallow, try coverage(0.4))
        let glass = try renderer.draw(0, MercuryUniforms(gravity: 0))
        XCTAssertEqual(glass, try renderer.draw(255, MercuryUniforms(gravity: 0, hasWallpaper: 1)))
        for var state in [MercuryUniforms(hover: 1), MercuryUniforms(watching: 1), MercuryUniforms(drag: 1),
                          MercuryUniforms(upload: 1, progress: 0.5), MercuryUniforms(pulse: 1), MercuryUniforms(error: 1)] {
            state.gravity = 0
            let active = try renderer.draw(0, state)
            XCTAssertNotEqual(active, glass)
            state.gravity = 0.4
            XCTAssertEqual(active, try renderer.draw(0, state))
        }
    }

    @MainActor
    func testSmallestWellHasAUsableCircularHitTarget() throws {
        let panel = try makePanel()
        defer { panel.contentView = nil }
        let size = DropPreferences.widgetSizeRange.lowerBound
        panel.setContentSize(NSSize(width: size, height: size))
        let view = panel.mercuryView
        XCTAssertEqual(view.bounds.width, size)
        let center = NSPoint(x: size / 2, y: size / 2)
        for offset in [-22.0, 0, 22] {
            XCTAssertTrue(view.hitTest(NSPoint(x: center.x + offset, y: center.y)) === view)
            XCTAssertTrue(view.hitTest(NSPoint(x: center.x, y: center.y + offset)) === view)
        }
        XCTAssertNil(view.hitTest(.zero))
    }

    @MainActor
    func testRestingWellUsesTheTransparentMarginWithoutClippingTheDropTarget() throws {
        let panel = try makePanel()
        let view = panel.mercuryView
        defer {
            view.setPresentation(visible: false, reduceMotion: false)
            panel.contentView = nil
        }
        let desktop = CGRect(x: -1365, y: -200, width: 1365, height: 2048)
        view.desktopBounds = desktop
        view.gravity = 0.1
        let renderer = try WellSnapshot(side: 120)
        for corner in DropCorner.allCases {
            let frame = corner.windowFrame(size: 60, inset: 0, in: desktop)
            panel.setFrame(frame, display: false)
            XCTAssertEqual(view.restingFrame(for: frame), corner.windowFrame(size: 42, inset: 0, in: desktop))
            let state = view.animationState
            XCTAssertEqual(state.centerOffset.x, corner.isRight ? 0.3 : -0.3, accuracy: 0.001)
            XCTAssertEqual(state.centerOffset.y, corner.isTop ? 0.3 : -0.3, accuracy: 0.001)
            XCTAssertTrue(desktop.contains(panel.frame))
            let nearEar = NSPoint(x: corner.isRight ? 50 : 10, y: corner.isTop ? 50 : 10)
            XCTAssertTrue(view.hitTest(nearEar) === view)
            let pixels = try renderer.draw(0, state)
            // Measure the drawn silhouette at 2x, leaving room for the soft shadow.
            let ink = stride(from: 3, to: pixels.count, by: 4).filter { pixels[$0] > 20 }
            let xGap = try XCTUnwrap(ink.map { ($0 / 4) % 120 }.map { corner.isRight ? 119 - $0 : $0 }.min())
            let yGap = try XCTUnwrap(ink.map { ($0 / 4) / 120 }.map { corner.isTop ? $0 : 119 - $0 }.min())
            XCTAssertTrue((4...18).contains(xGap), "Horizontal margin was \(xGap) px")
            XCTAssertTrue((4...18).contains(yGap), "Vertical margin was \(yGap) px")
        }
        view.setPresentation(visible: true, reduceMotion: true)
        view.setUploading(true, progress: 0.5)
        view.advanceAnimation(by: 0.1)
        XCTAssertEqual(view.animationState.centerOffset, .zero)
        view.setUploading(false, progress: 1)
        view.advanceAnimation(by: 0.1)
        XCTAssertNotEqual(view.animationState.centerOffset, .zero)
        panel.setFrame(DropCorner.topRight.windowFrame(size: 60, inset: 24, in: desktop), display: false)
        XCTAssertEqual(view.animationState.centerOffset, .zero)
    }

    @MainActor
    func testOpenPopoverTracksTheRestingWellWhenSizeAndInsetChange() throws {
        _ = NSApplication.shared
        guard let desktop = NSScreen.screens.first?.visibleFrame else { throw XCTSkip("Requires a display") }
        let panel = try makePanel()
        let well = panel.mercuryView
        well.desktopBounds = desktop
        let popover = NSPopover()
        popover.animates = false
        let content = HiddenPopoverContent()
        content.view = NSView(frame: CGRect(x: 0, y: 0, width: 356, height: 120))
        popover.contentViewController = content
        let anchor = PopoverAnchorPanel(popover: popover)
        anchor.alphaValue = 0
        let view = try XCTUnwrap(anchor.contentView)
        defer {
            popover.close()
            anchor.orderOut(nil)
            panel.contentView = nil
        }

        for corner in DropCorner.allCases {
            func restingFrame(_ size: CGFloat, _ inset: CGFloat) -> CGRect {
                well.restingFrame(for: corner.windowFrame(size: size, inset: inset, in: desktop))
            }
            anchor.setFrame(restingFrame(60, 0), display: false)
            anchor.orderFrontRegardless()
            popover.show(relativeTo: view.bounds, of: view, preferredEdge: corner.isTop ? .minY : .maxY)
            XCTAssertEqual(popover.positioningRect.width, 42)

            // The opening rectangle would put the tip 16 pt off center at 80/18.
            for frame in [restingFrame(80, 18), restingFrame(80, 24), restingFrame(60, 0)] {
                anchor.setFrame(frame, display: false)
                XCTAssertTrue(popover.isShown)
                XCTAssertEqual(popover.positioningRect, view.bounds)
                XCTAssertEqual(anchor.convertToScreen(view.convert(popover.positioningRect, to: nil)), frame)
            }
            popover.close()
        }
    }

    @MainActor
    func testSettingsDismissesOnOutsidePressAndPreservesMenusAndToggles() throws {
        _ = NSApplication.shared
        let settings = PopoverAnchorPanel()
        let child = PopoverAnchorPanel()
        let status = PopoverAnchorPanel()
        let other = PopoverAnchorPanel()
        let well = try makePanel()
        settings.addChildWindow(child, ordered: .above)
        defer {
            settings.removeChildWindow(child)
            well.contentView = nil
        }
        func dismiss(
            _ type: NSEvent.EventType, in target: NSWindow, global: Bool = false, flags: NSEvent.ModifierFlags = []
        ) throws -> Bool {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: target.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
            return AppDelegate.shouldDismissSettings(on: event, global: global, window: settings, statusWindow: status)
        }

        for button in [NSEvent.EventType.leftMouseDown, .rightMouseDown, .otherMouseDown] {
            XCTAssertTrue(try dismiss(button, in: other, global: true))
            XCTAssertTrue(try dismiss(button, in: other))
            XCTAssertFalse(try dismiss(button, in: settings))
            XCTAssertFalse(try dismiss(button, in: child))
        }
        XCTAssertFalse(try dismiss(.leftMouseUp, in: other, global: true))
        XCTAssertFalse(try dismiss(.leftMouseDown, in: status))
        XCTAssertTrue(try dismiss(.rightMouseDown, in: status))
        XCTAssertFalse(try dismiss(.rightMouseDown, in: well))
        XCTAssertFalse(try dismiss(.leftMouseDown, in: well, flags: .control))
        XCTAssertTrue(try dismiss(.leftMouseDown, in: well))
        other.level = .popUpMenu
        XCTAssertFalse(try dismiss(.leftMouseDown, in: other))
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
        XCTAssertEqual(well.preferredFramesPerSecond, 120, "Still chewing")
        well.advanceAnimation(by: MercuryWellView.chewDuration - 0.6 + 0.01)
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

@MainActor
private final class PasteProbe: NSObject {
    private(set) var didPaste = false
    @objc func paste(_ sender: Any?) { didPaste = true }
}

private final class HiddenPopoverContent: NSViewController {
    override func viewWillAppear() {
        super.viewWillAppear()
        view.window?.alphaValue = 0
        view.window?.ignoresMouseEvents = true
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
