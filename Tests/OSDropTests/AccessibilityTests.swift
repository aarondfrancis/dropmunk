import AppKit
import ServiceManagement
import SwiftUI
import XCTest
@testable import OSDrop
import OSDropCore

final class AccessibilityTests: XCTestCase {
    @MainActor private let screen = FakeScreen(id: 900_010, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))

    // MARK: - Well

    @MainActor
    func testWellIsALabelledButtonWhoseValueFollowsTheUpload() throws {
        let well = MercuryWellView(frame: CGRect(x: 0, y: 0, width: 116, height: 116))
        XCTAssertTrue(well.isAccessibilityElement())
        XCTAssertEqual(well.accessibilityRole(), .button)
        XCTAssertEqual(well.accessibilityLabel(), "Dropmunk")
        XCTAssertEqual(well.accessibilityValue() as? String, "Ready")
        well.setUploading(true, progress: 0.42)
        XCTAssertEqual(well.accessibilityValue() as? String, "Uploading, 42%")
        well.triggerErrorFlash()
        XCTAssertEqual(well.accessibilityValue() as? String, "Last drop failed")
        well.setUploading(true, progress: 1)
        well.triggerSuccessPulse()
        XCTAssertEqual(well.accessibilityValue() as? String, "Last drop sent")
        XCTAssertFalse(well.accessibilityPerformPress(), "Report failure when nothing can handle the press")
    }

    /// With keyboard navigation on, macOS focuses a tab as Settings opens and a click leaves it focused.
    @MainActor
    func testFocusRingsShowOnlyWhileUsingTheKeyboard() throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display for a popover") }
        let fixture = try AppFixture(self)
        defer { fixture.close() }
        let app = fixture.app
        app.setupPopover()
        app.popover.animates = false
        app.reconcileDisplays([screen])
        let well = try XCTUnwrap(app.wells.first)
        defer { app.popover.close() }
        func press(_ keyCode: UInt16, in window: NSWindow) throws {
            app.handleInput(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode
            )), global: false)
        }
        let tab: UInt16 = 48, space: UInt16 = 49

        XCTAssertTrue(well.view.accessibilityPerformPress())
        let settings = try XCTUnwrap(app.popover.contentViewController?.view.window)
        XCTAssertFalse(app.settingsController.showsFocusRings)
        try press(space, in: settings)
        try press(tab, in: well.panel)
        XCTAssertFalse(app.settingsController.showsFocusRings)

        try press(tab, in: settings)
        XCTAssertTrue(app.settingsController.showsFocusRings)
        app.handleInput(try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: settings.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        )), global: false)
        XCTAssertTrue(app.popover.isShown)
        XCTAssertFalse(app.settingsController.showsFocusRings)

        try press(tab, in: settings)
        XCTAssertTrue(app.settingsController.showsFocusRings)
        app.popover.close()
        XCTAssertFalse(app.settingsController.showsFocusRings, "Settings must reopen without a ring")
    }

    @MainActor
    func testPressAndReopenAlwaysOpenSettings() throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display for a popover") }
        let fixture = try AppFixture(self)
        defer { fixture.close() }
        let app = fixture.app
        app.setupPopover()
        app.popover.animates = false
        app.reconcileDisplays([screen])
        let well = try XCTUnwrap(app.wells.first)
        defer { app.popover.close() }

        XCTAssertTrue(well.view.accessibilityPerformPress())
        XCTAssertTrue(app.popover.isShown)
        XCTAssertTrue(well.view.accessibilityPerformPress())
        XCTAssertTrue(app.popover.isShown, "A second press must not close Settings")
        app.popover.close()

        let action = try XCTUnwrap(well.view.accessibilityCustomActions()?.first { $0.name == "Open Settings" })
        XCTAssertEqual(action.handler?(), true)
        XCTAssertTrue(app.popover.isShown)
        app.popover.close()

        for visible in [false, true] {
            XCTAssertFalse(app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: visible))
            XCTAssertTrue(app.popover.isShown)
            app.popover.close()
        }
    }

    @MainActor
    func testHeIsInFrontWithHisFaceOnWhileSettingsIsOpen() throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display for a popover") }
        let fixture = try AppFixture(self)
        defer { fixture.close() }
        let app = fixture.app
        app.setupPopover()
        app.popover.animates = false
        app.reconcileDisplays([screen])
        let well = try XCTUnwrap(app.wells.first)
        defer { app.popover.close() }
        func awake() -> Float {
            well.view.setPresentation(visible: true, reduceMotion: true)
            well.view.advanceAnimation(by: 0)
            return well.view.animationState.awake
        }
        let hasMetal = well.view.device != nil
        for mode in WindowLayerMode.allCases {
            fixture.prefs.windowLayer = mode
            app.settingsController.selectedTab = .destination
            app.applyWindowLayers()
            XCTAssertLessThan(well.panel.level.rawValue, NSWindow.Level.normal.rawValue)
            // Launchers such as Raycast reopen the running app.
            XCTAssertFalse(app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
            XCTAssertTrue(app.popover.isShown)
            XCTAssertEqual(well.panel.level, .floating)
            if hasMetal { XCTAssertEqual(awake(), 1) }

            app.settingsController.selectedTab = .appearance
            XCTAssertEqual(well.panel.level, .floating)
            if hasMetal { XCTAssertEqual(awake(), 0, "Appearance previews his resting look") }
            app.settingsController.selectedTab = .updates
            if hasMetal { XCTAssertEqual(awake(), 1) }

            app.reconcileDisplays([screen])
            XCTAssertTrue(app.popover.isShown)
            XCTAssertEqual(well.panel.level, .floating, "Moving Settings shouldn't drop him")

            app.popover.close()
            XCTAssertLessThan(well.panel.level.rawValue, NSWindow.Level.normal.rawValue)
            if hasMetal { XCTAssertEqual(awake(), 0) }
        }
    }

    @MainActor
    func testReopenBeforeADisplayIsAvailableIsHarmless() throws {
        let fixture = try AppFixture(self)
        defer { fixture.close() }
        XCTAssertFalse(fixture.app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
        XCTAssertNil(fixture.app.popover)
    }

    @MainActor
    func testChooseFilesActionSendsThroughTheNormalQueue() async throws {
        let fixture = try AppFixture(self)
        defer { fixture.close() }
        let app = fixture.app
        app.reconcileDisplays([screen])
        let well = try XCTUnwrap(app.wells.first)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("access-\(UUID()).txt")
        try Data("hello".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var finish: (@MainActor ([URL]) -> Void)?
        var requests = 0
        app.chooseFiles = { requests += 1; finish = $0 }
        let action = try XCTUnwrap(well.view.accessibilityCustomActions()?.first { $0.name == "Choose Files…" })
        XCTAssertEqual(action.handler?(), true)
        _ = action.handler?()
        XCTAssertEqual(requests, 1, "Only one file panel can be open")
        try XCTUnwrap(finish)([])
        XCTAssertTrue(fixture.prefs.recentDrops.isEmpty)

        _ = action.handler?()
        XCTAssertEqual(requests, 2)
        try XCTUnwrap(finish)([file])
        try await fixture.wait("The file should arrive") { well.hud.current?.kind == .success }
        XCTAssertEqual(fixture.prefs.recentDrops.map(\.filename), [file.lastPathComponent])
        XCTAssertEqual(fixture.receiver.paths, ["/drops"])
    }

    // MARK: - Results

    @MainActor
    func testEachResultIsAnnouncedOnceWithoutHintsOrProgress() async throws {
        for (path, prefix) in [("/drops", "Upload successful. "), ("/fail", "")] {
            let fixture = try AppFixture(self, path: path)
            defer { fixture.close() }
            let app = fixture.app
            app.reconcileDisplays([screen])
            let well = try XCTUnwrap(app.wells.first)
            well.isVisible = true
            app.mercuryView(well.view, hoverChanged: true)
            app.mercuryViewDragEntered(well.view)
            app.mercuryViewDragEnded(well.view)
            XCTAssertTrue(app.mercuryView(well.view, didReceive: [.png(Data([1]))]))
            let kind: WhisperKind = path == "/fail" ? .error : .success
            try await fixture.wait("The result should appear") { well.hud.current?.kind == kind }
            XCTAssertEqual(fixture.announcements.count, 1)
            let shown = try XCTUnwrap(well.hud.current)
            XCTAssertEqual(fixture.announcements.first, "\(shown.text). \(shown.meta)")
            XCTAssertTrue(fixture.announcements.first?.hasPrefix(prefix) == true)
        }
    }

    @MainActor
    func testReducedMotionHoldsAStaticErrorThenClearsIt() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Requires a Metal device") }
        let well = MercuryWellView(frame: CGRect(x: 0, y: 0, width: 116, height: 116))
        well.setPresentation(visible: true, reduceMotion: true)
        defer { well.setPresentation(visible: false, reduceMotion: true) }
        well.triggerErrorFlash()
        for _ in 0..<5 { well.advanceAnimation(by: 0.1) }
        XCTAssertEqual(well.animationState.error, 1, accuracy: 0.001)
        XCTAssertTrue(well.isPaused, "The error must not animate")
        well.setUploading(true, progress: 0.5)
        XCTAssertEqual(well.animationState.error, 0)

        well.errorHold = .milliseconds(20)
        well.triggerErrorFlash()
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            try await Task.sleep(for: .milliseconds(5))
            well.advanceAnimation(by: 0.1)
        } while well.animationState.error > 0 && ContinuousClock.now < deadline
        XCTAssertEqual(well.animationState.error, 0)
        XCTAssertTrue(well.isPaused)
    }

    // MARK: - Metal fallback

    @MainActor
    private func pixels(_ view: NSView) throws -> Data {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let bytes = try XCTUnwrap(bitmap.bitmapData)
        return Data(bytes: bytes, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    }

    @MainActor
    func testFallbackIsVisibleShowsEachStateAndAcceptsDrops() async throws {
        // No GPU at all, then a GPU whose shaders fail to load.
        let makers: [@MainActor (CGRect) -> MercuryWellView] = [
            { MercuryWellView(frame: $0, metalDevice: nil) },
            { MercuryWellView(frame: $0, makePipeline: { _ in nil }) }
        ]
        for makeView in makers {
            let fixture = try AppFixture(self, makeView: makeView)
            defer { fixture.close() }
            let app = fixture.app
            app.reconcileDisplays([screen])
            let well = try XCTUnwrap(app.wells.first)
            let fallback = try XCTUnwrap(well.view.fallback)
            XCTAssertTrue(well.panel.isVisible)
            let idle = try pixels(fallback)
            XCTAssertTrue(idle.contains { $0 != 0 }, "The fallback must draw something")
            let middle = NSPoint(x: well.view.bounds.midX, y: well.view.bounds.midY)
            XCTAssertTrue(well.view.hitTest(middle) === well.view, "The fallback must not intercept input")

            well.view.setUploading(true, progress: 0.5)
            XCTAssertEqual(fallback.state.progress, 0.5)
            let uploading = try pixels(fallback)
            XCTAssertNotEqual(uploading, idle)
            well.view.triggerErrorFlash()
            XCTAssertTrue(fallback.state.failed)
            XCTAssertNil(fallback.state.progress)
            XCTAssertNotEqual(try pixels(fallback), idle)
            well.view.triggerSuccessPulse()
            XCTAssertEqual(fallback.state, .init())

            let drag = DropDrag()
            defer { drag.draggingPasteboard.releaseGlobally() }
            drag.draggingPasteboard.declareTypes([.png], owner: nil)
            XCTAssertTrue(drag.draggingPasteboard.setData(Data([1]), forType: .png))
            well.view.dropModifiers = { [] }
            XCTAssertEqual(well.view.draggingEntered(drag), .copy)
            XCTAssertTrue(fallback.state.active)
            XCTAssertTrue(well.view.performDragOperation(drag))
            XCTAssertFalse(fallback.state.active)
            try await fixture.wait("The drop should be sent") { well.hud.current?.kind == .success }
            XCTAssertEqual(fixture.prefs.recentDrops.map(\.status), [.delivered])
        }
    }

    // MARK: - Destination picker

    @MainActor
    func testPickerSpeaksTheChoiceReachedWithTheKeyboard() throws {
        _ = NSApplication.shared
        let account = UUID()
        let choices = ["Inbox", "Receipts"].enumerated().map { index, name in
            DestinationChoice(id: .init(connectionID: account, destinationID: name), name: name, source: "HomeOS", isDefault: index == 0)
        }
        let picker = DestinationPicker(choices: choices, anchor: CGRect(x: 600, y: 600, width: 116, height: 116),
                                       visibleFrame: screen.visibleFrame)
        var spoken: [String] = []
        picker.announce = { spoken.append($0) }
        for _ in 0..<2 {
            picker.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: picker.windowNumber,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 125
            )))
        }
        XCTAssertEqual(spoken, ["Inbox · HomeOS, default, 1 of 2", "Receipts · HomeOS, 2 of 2"])
        XCTAssertNil(picker.selection)
    }

    // MARK: - Settings controls

    /// SwiftUI's nodes implement the Objective-C accessibility methods without
    /// adopting the full protocol, so read them the way AppKit does.
    @MainActor
    private struct Element {
        let object: NSObject
        var label: String? { object.value(forKey: "accessibilityLabel") as? String }
        var role: String? { object.value(forKey: "accessibilityRole") as? String }
        var valueDescription: String? { object.value(forKey: "accessibilityValueDescription") as? String }
        var isSelected: Bool { object.value(forKey: "accessibilitySelected") as? Bool ?? false }
        func perform(_ action: String) { _ = object.perform(NSSelectorFromString(action)) }
    }

    @MainActor
    private func elements(in root: NSObject) -> [Element] {
        let children = root.value(forKey: "accessibilityChildren") as? [NSObject] ?? []
        return [Element(object: root)] + children.flatMap { elements(in: $0) }
    }

    /// SwiftUI builds its tree only while an assistive app is present. This affects the test process alone.
    @MainActor
    private func setAssistiveAppPresent(_ present: Bool) {
        let set = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApplication.shared.perform(set, with: present, with: "AXEnhancedUserInterface")
    }

    @MainActor
    private func host(_ view: some View) -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 356, height: 700), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        setAssistiveAppPresent(true)
        hosting.layoutSubtreeIfNeeded()
        return (window, hosting)
    }

    @MainActor
    func testAppearanceControlsExposeLabelsValuesAndSelection() throws {
        let fixture = try AppFixture(self)
        defer { fixture.close() }
        fixture.prefs.widgetSize = 100
        fixture.prefs.backdropMode = .glass
        let controller = SettingsController(preferences: fixture.prefs, uploader: DropUploader(), loginItem: LoginItem(status: { .notRegistered }, setEnabled: { _ in }))
        controller.selectedTab = .appearance
        var layouts = 0
        controller.onLayoutChanged = { layouts += 1 }
        let well = DisplayWell(displayID: 900_010, screen: screen, preferences: fixture.prefs)
        defer { well.remove() }
        let (window, root) = host(SettingsPopoverView(controller: controller, well: well))
        defer {
            setAssistiveAppPresent(false)
            window.contentView = nil
        }
        let all = elements(in: root)
        func find(_ label: String, file: StaticString = #filePath, line: UInt = #line) throws -> Element {
            try XCTUnwrap(all.first { $0.label == label }, "Missing \(label) in \(all.compactMap(\.label))", file: file, line: line)
        }

        let size = try find("Size")
        XCTAssertEqual(size.role, NSAccessibility.Role.slider.rawValue)
        XCTAssertEqual(size.valueDescription, "100 pt")
        size.perform("accessibilityPerformIncrement")
        XCTAssertEqual(fixture.prefs.widgetSize, 104)
        size.perform("accessibilityPerformDecrement")
        XCTAssertEqual(fixture.prefs.widgetSize, 100)
        XCTAssertEqual(layouts, 2)
        _ = try find("Corner inset")
        _ = try find("Depth")
        for name in ["Float when dragging", "Chewing Sounds", "Show Menu Bar Icon", "Launch at Login"] {
            XCTAssertEqual(try find(name).role, NSAccessibility.Role.checkBox.rawValue)
        }
        _ = try find("Move to \(DropCorner.bottomLeft.sentenceLabel)")
        XCTAssertTrue(try find("Appearance").isSelected)
        XCTAssertFalse(try find("Updates").isSelected)
        XCTAssertTrue(try find(BackdropMode.glass.title).isSelected)
        XCTAssertFalse(try find(BackdropMode.wallpaper.title).isSelected)
    }

    @MainActor
    func testSliderStepsStayInRangeAndSnapACustomPosition() {
        var value = 0.95
        var changes = 0
        func slider(applied: Bool = true) -> MacSlider {
            MacSlider(title: "Depth", formatted: "", value: Binding(get: { value }, set: { value = $0 }),
                      range: 0...1, step: 0.05, isApplied: applied) { changes += 1 }
        }
        slider().move(by: 1)
        XCTAssertEqual(value, 1, accuracy: 1e-9)
        slider().move(by: 1)
        XCTAssertEqual(value, 1, accuracy: 1e-9)
        XCTAssertEqual(changes, 1, "Nothing changes at the end of the range")
        slider(applied: false).move(by: 1)
        XCTAssertEqual(changes, 2, "An unapplied value still snaps the well")
        slider().move(by: -1)
        XCTAssertEqual(value, 0.95, accuracy: 1e-9)
    }

    @MainActor
    func testDeliveredS3LinksCanBePressedInDropsWithoutAPointer() throws {
        let fixture = try AppFixture(self)
        defer { fixture.close() }
        var settings = S3Settings()
        settings.bucket = "photos"
        settings.accessKey = "test"
        settings.secretKey = "example"
        let id = try fixture.prefs.saveS3(name: "Share", settings: settings)
        try fixture.prefs.setDefaultDestination(XCTUnwrap(fixture.prefs.destinations.first { $0.id.connectionID == id }?.id))
        _ = try fixture.prefs.acceptDrops([.png(Data([1]))], to: XCTUnwrap(fixture.prefs.defaultDestinationID))
        var record = try XCTUnwrap(fixture.prefs.recentDrops.first)
        record.status = .delivered
        record.objectKey = "photo.png"
        fixture.prefs.addOrUpdateDrop(record)
        let controller = SettingsController(preferences: fixture.prefs, uploader: DropUploader(), loginItem: LoginItem(status: { .notRegistered }, setEnabled: { _ in }))
        controller.selectedTab = .recent
        controller.selectedDropID = record.id
        let well = DisplayWell(displayID: 900_010, screen: screen, preferences: fixture.prefs)
        defer { well.remove() }
        let (window, root) = host(SettingsPopoverView(controller: controller, well: well))
        defer {
            setAssistiveAppPresent(false)
            window.contentView = nil
        }
        let buttons = elements(in: root).filter { $0.role == NSAccessibility.Role.button.rawValue }.compactMap(\.label)
        for expiry in S3Expiry.allCases {
            XCTAssertTrue(buttons.contains("Copy link that expires in \(expiry.label)"), "Found \(buttons)")
        }
    }

    // MARK: - Login item

    @MainActor
    func testLoginItemStatesMatchTheSwitchAndMessage() throws {
        struct Denied: LocalizedError { var errorDescription: String? { "Not permitted" } }
        let fixture = try AppFixture(self)
        defer { fixture.close() }
        var status = SMAppService.Status.notRegistered
        var result: SMAppService.Status? = .enabled
        var requests: [Bool] = []
        let controller = SettingsController(preferences: fixture.prefs, uploader: DropUploader(), loginItem: LoginItem(
            status: { status },
            setEnabled: { enabled in
                requests.append(enabled)
                guard let result else { throw Denied() }
                status = result
            }
        ))
        XCTAssertFalse(controller.launchAtLogin)
        XCTAssertNil(controller.launchAtLoginNotice)

        controller.setLaunchAtLogin(true)
        XCTAssertTrue(controller.launchAtLogin)
        XCTAssertNil(controller.launchAtLoginNotice)

        result = nil
        controller.setLaunchAtLogin(false)
        XCTAssertTrue(controller.launchAtLogin, "A failed change must show the real state")
        XCTAssertEqual(controller.launchAtLoginNotice, "Could not update Login Items: Not permitted")

        status = .requiresApproval
        controller.setLaunchAtLogin(true)
        XCTAssertFalse(controller.launchAtLogin)
        XCTAssertTrue(controller.launchAtLoginNotice?.hasPrefix("Approve Dropmunk") == true)

        result = .notFound
        controller.setLaunchAtLogin(true)
        XCTAssertFalse(controller.launchAtLogin)
        XCTAssertEqual(controller.launchAtLoginNotice, "Could not update Login Items: macOS did not add Dropmunk.")

        result = .notRegistered
        controller.setLaunchAtLogin(false)
        XCTAssertFalse(controller.launchAtLogin)
        XCTAssertNil(controller.launchAtLoginNotice)
        XCTAssertEqual(requests, [true, false, true, true, false])

        // The user can approve or remove the item in System Settings.
        status = .enabled
        controller.refreshSystemStatuses()
        XCTAssertTrue(controller.launchAtLogin)
    }
}
