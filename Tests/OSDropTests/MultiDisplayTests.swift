import AppKit
import os
import XCTest
@testable import OSDrop
import OSDropCore

private final class DisplayUploadFixture: URLProtocol, @unchecked Sendable {
    private static let received = OSAllocatedUnfairLock(initialState: [URLRequest]())

    static func takeSizes() -> [Int] {
        takeRequests().map { Int($0.value(forHTTPHeaderField: "X-Drop-Size") ?? "") ?? 0 }
    }

    static func takeRequests() -> [URLRequest] {
        received.withLock { requests in
            defer { requests.removeAll() }
            return requests
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.received.withLock { $0.append(request) }
        let url = request.url!
        let status = url.path == "/denied" ? 401 : (url.path == "/restricted" ? 403 : 200)
        let headers = status == 403 ? ["WWW-Authenticate": "Bearer error=\"insufficient_scope\""] : nil
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class MultiDisplayTests: XCTestCase {
    @MainActor
    private func fixture(pasteboard: NSPasteboard = .general) throws -> (AppDelegate, DropPreferences) {
        _ = NSApplication.shared
        let suite = "OSDrop.displays.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let prefs = DropPreferences(defaults: defaults, keychain: InMemorySecretStore(), historyDirectory: dir)
        prefs.widgetSize = 116
        prefs.cornerInset = 0
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DisplayUploadFixture.self]
        let app = AppDelegate(
            preferences: prefs, uploader: DropUploader(configuration: config), pasteboard: pasteboard
        ) { id, screen in
            let well = DisplayWell(displayID: id, screen: screen, preferences: prefs, wallpaperSource: { _ in
                XCTFail("Glass must never query the desktop image")
                return nil
            })
            // Exercise real AppKit layout without showing any controls.
            well.panel.alphaValue = 0
            well.hud.alphaValue = 0
            well.panel.ignoresMouseEvents = true
            return well
        }
        return (app, prefs)
    }

    @MainActor
    func testReconnectRestoresDraggedWellWithoutDuplicatingWindows() throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let (app, _) = try fixture()
        defer { app.reconcileDisplays([]) }
        app.reconcileDisplays([screen, screen])
        XCTAssertEqual(app.wells.count, 1)
        let original = try XCTUnwrap(app.wells.first)
        let point = CGPoint(x: screen.visibleFrame.minX + 32, y: screen.visibleFrame.minY + 64)
        app.mercuryViewDidBeginDragMove(original.view)
        app.mercuryView(original.view, didMoveTo: point)
        app.mercuryViewDidEndDragMove(original.view)
        app.reconcileDisplays([screen])
        XCTAssertTrue(app.wells.first === original)
        XCTAssertEqual(original.panel.frame.origin, point)
        app.reconcileDisplays([])
        XCTAssertTrue(app.wells.isEmpty)
        XCTAssertFalse(original.panel.isVisible)
        XCTAssertNil(original.view.interactionDelegate)
        XCTAssertNil(original.view.wallpaper)
        XCTAssertTrue(original.view.isPaused)
        app.reconcileDisplays([screen])
        let restored = try XCTUnwrap(app.wells.first)
        XCTAssertFalse(original === restored)
        XCTAssertEqual(restored.panel.frame.origin, point)
    }

    @MainActor
    func testTwoDisplaysHaveIndependentWellsAndKeepTheirIdentityWhenReordered() throws {
        let screens = Array(NSScreen.screens.prefix(2))
        guard screens.count == 2 else { throw XCTSkip("Requires two displays") }
        let (app, _) = try fixture()
        defer { app.reconcileDisplays([]) }
        app.reconcileDisplays(screens)
        XCTAssertEqual(app.wells.count, 2)
        let first = try XCTUnwrap(app.wells.first)
        let second = try XCTUnwrap(app.wells.last)
        XCTAssertFalse(first.view === second.view)
        for well in app.wells {
            XCTAssertEqual(well.panel.screen?.displayID, well.displayID)
            XCTAssertEqual(well.panel.frame, DropCorner.topRight.windowFrame(size: 116, inset: 0, in: well.screen.visibleFrame))
            XCTAssertTrue(well.view.isPaused)
        }

        let unchanged = first.panel.frame
        app.mercuryViewDidBeginDragMove(second.view)
        app.mercuryView(second.view, didMoveTo: first.screen.frame.origin)
        XCTAssertTrue(second.screen.visibleFrame.contains(second.panel.frame))
        let point = CGPoint(x: second.screen.visibleFrame.minX + 32, y: second.screen.visibleFrame.minY + 64)
        app.mercuryView(second.view, didMoveTo: point)
        app.mercuryViewDidEndDragMove(second.view)
        app.reconcileDisplays(screens.reversed())
        XCTAssertTrue(app.wells.first === second)
        XCTAssertTrue(app.wells.last === first)
        XCTAssertEqual(first.panel.frame, unchanged)
        XCTAssertEqual(second.panel.frame.origin, point)
        app.reconcileDisplays([first.screen])
        XCTAssertEqual(app.wells.count, 1)
        XCTAssertTrue(app.wells.first === first)
        XCTAssertFalse(second.panel.isVisible)
        app.reconcileDisplays(screens)
        XCTAssertTrue(app.wells.first === first)
        XCTAssertEqual(app.wells.last?.panel.frame.origin, point)
    }

    @MainActor
    func testFileWatchingFollowsTheDragBetweenDisplaysAndStopsOnCancellation() throws {
        let screens = Array(NSScreen.screens.prefix(2))
        guard screens.count == 2 else { throw XCTSkip("Requires two displays") }
        let (app, prefs) = try fixture()
        defer { app.reconcileDisplays([]) }
        _ = try configureDestinations(prefs)
        app.reconcileDisplays(screens)
        let first = try XCTUnwrap(app.wells.first)
        let second = try XCTUnwrap(app.wells.last)
        guard first.view.device != nil else { throw XCTSkip("Requires Metal") }
        for well in app.wells {
            well.isVisible = true
            well.view.setPresentation(visible: true, reduceMotion: false)
        }
        for active in [first, second] {
            app.trackFileDrag(at: CGPoint(x: active.screen.frame.midX, y: active.screen.frame.midY))
            for well in app.wells {
                for _ in 0..<7 { well.view.advanceAnimation(by: 0.1) }
                XCTAssertEqual(well.view.animationState.watching, active === well ? 1 : 0, accuracy: 0.001)
                XCTAssertEqual(well.hud.current?.kind, active === well ? .watching(showsShortcut: true) : nil)
            }
        }
        app.mercuryViewDragEnded(second.view)
        for well in app.wells {
            for _ in 0..<7 { well.view.advanceAnimation(by: 0.1) }
            XCTAssertEqual(well.view.animationState.watching, 0, accuracy: 0.001)
            XCTAssertTrue(well.view.isPaused)
            XCTAssertNil(well.hud.current)
        }
    }

    @MainActor
    func testFileDragShowsHoverPillsBeforeEntryAndTracksOptionOverTheWell() throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let (app, prefs) = try fixture()
        let drag = DropDrag()
        defer {
            drag.draggingPasteboard.releaseGlobally()
            app.reconcileDisplays([])
        }
        _ = try configureDestinations(prefs)
        app.reconcileDisplays([screen])
        let well = try XCTUnwrap(app.wells.first)
        well.isVisible = true
        let away = CGPoint(x: screen.frame.midX, y: screen.frame.midY)
        app.mercuryView(well.view, hoverChanged: true)
        let hoverFrame = well.hud.frame
        app.trackFileDrag(at: away)
        app.mercuryView(well.view, hoverChanged: false)
        XCTAssertEqual(well.hud.current?.text, "Drop to Inbox")
        XCTAssertEqual(well.hud.current?.meta, "")
        XCTAssertEqual(well.hud.current?.kind, .watching(showsShortcut: true))
        XCTAssertEqual(well.hud.frame, hoverFrame)
        XCTAssertTrue(well.hud.ignoresMouseEvents)
        app.trackFileDrag(at: away, choosingDestination: true)
        XCTAssertEqual(well.hud.current?.text, "Drop to choose a destination")
        XCTAssertEqual(well.hud.current?.kind, .watching(showsShortcut: false))
        XCTAssertLessThan(well.hud.frame.height, hoverFrame.height - 20)
        app.trackFileDrag(at: away)
        XCTAssertEqual(well.hud.frame, hoverFrame)

        drag.draggingPasteboard.declareTypes([.fileURL], owner: nil)
        XCTAssertTrue(drag.draggingPasteboard.setString("file:///tmp/test.png", forType: .fileURL))
        well.view.dropModifiers = { [] }
        XCTAssertEqual(well.view.draggingEntered(drag), .copy)
        XCTAssertEqual(well.hud.current?.text, "Release to drop")
        XCTAssertEqual(well.hud.current?.meta, "Inbox")
        XCTAssertEqual(well.hud.current?.kind, .drag(allowed: true, showsShortcut: true))
        XCTAssertEqual(well.hud.frame.height, hoverFrame.height)

        well.view.dropModifiers = { .option }
        XCTAssertEqual(well.view.draggingUpdated(drag), .copy)
        // A late global movement must not overwrite AppKit's more precise release cue.
        app.trackFileDrag(at: CGPoint(x: well.panel.frame.midX, y: well.panel.frame.midY))
        XCTAssertEqual(well.hud.current?.text, "Release to choose a destination")
        XCTAssertLessThan(well.hud.frame.height, hoverFrame.height - 20)
        well.view.dropModifiers = { [] }
        XCTAssertEqual(well.view.draggingUpdated(drag), .copy)
        XCTAssertEqual(well.hud.current?.kind, .drag(allowed: true, showsShortcut: true))
        well.view.draggingExited(drag)
        app.trackFileDrag(at: away)
        XCTAssertEqual(well.hud.current?.text, "Drop to Inbox")
        XCTAssertEqual(well.hud.frame, hoverFrame)
        well.view.draggingEnded(drag)
        XCTAssertNil(well.hud.current)
        XCTAssertTrue(prefs.recentDrops.isEmpty)
    }

    @MainActor
    func testSpaceChangeRestoresOnlyAnOngoingDrag() async throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let (app, prefs) = try fixture()
        defer { app.reconcileDisplays([]) }
        _ = try configureDestinations(prefs)
        app.reconcileDisplays([screen])
        let well = try XCTUnwrap(app.wells.first)
        well.isVisible = true
        let point = CGPoint(x: screen.frame.midX, y: screen.frame.midY)
        app.trackFileDrag(at: point)
        app.checkForMissedRelease(pressedMouseButtons: 1)
        XCTAssertEqual(well.hud.current?.kind, .watching(showsShortcut: true))
        XCTAssertEqual(well.panel.level, .floating)
        app.handleSpaceChange()
        XCTAssertNil(well.hud.current)
        app.trackFileDrag(at: point, choosingDestination: true)
        XCTAssertNil(well.hud.current)
        let deadline = ContinuousClock.now + .seconds(1)
        while well.hud.current == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(well.hud.current?.text, "Drop to choose a destination")
        app.handleSpaceChange()
        app.checkForMissedRelease(pressedMouseButtons: 0)
        XCTAssertLessThan(well.panel.level.rawValue, NSWindow.Level.normal.rawValue)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(well.hud.current)
    }

    @MainActor
    func testHoverOffersOptionOnlyWhenItAddsAChoice() throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let (app, prefs) = try fixture()
        defer { app.reconcileDisplays([]) }
        prefs.widgetSize = 60
        app.reconcileDisplays([screen])
        let well = try XCTUnwrap(app.wells.first)
        well.isVisible = true
        app.mercuryView(well.view, hoverChanged: true)
        XCTAssertEqual(well.hud.current?.kind, .hover(showsShortcut: false))

        try prefs.saveWebhook(name: "Inbox", endpoint: "https://home.example.com/drop", signingKey: "")
        app.mercuryView(well.view, hoverChanged: true)
        XCTAssertEqual(well.hud.current?.kind, .hover(showsShortcut: false))
        let singleHeight = well.hud.frame.height
        let second = try prefs.saveWebhook(name: "Files", endpoint: "https://files.example.com/drop", signingKey: "")
        for corner in DropCorner.allCases {
            well.panel.setFrame(corner.windowFrame(size: 60, inset: 0, in: screen.visibleFrame), display: false)
            app.mercuryView(well.view, hoverChanged: true)
            XCTAssertEqual(well.hud.current?.kind, .hover(showsShortcut: true))
            XCTAssertEqual(well.hud.current?.text, "Drop to Inbox")
            XCTAssertEqual(well.hud.current?.meta, "")
            XCTAssertGreaterThan(well.hud.frame.height, singleHeight + 20)
            let pad = WhisperHUDPanel.shadowInset
            let pills = well.hud.frame.insetBy(dx: pad, dy: pad)
            XCTAssertTrue(screen.visibleFrame.contains(pills))
            XCTAssertFalse(well.panel.frame.intersects(pills))
            XCTAssertTrue(well.hud.ignoresMouseEvents)
        }
        app.mercuryViewDragEntered(well.view, choosingDestination: true)
        XCTAssertEqual(well.hud.current?.text, "Release to choose a destination")
        XCTAssertEqual(well.hud.frame.height, singleHeight)
        app.mercuryViewDragEnded(well.view)
        well.isVisible = true
        app.mercuryView(well.view, hoverChanged: true)
        try prefs.removeWebhook(second)
        app.mercuryView(well.view, hoverChanged: true)
        XCTAssertEqual(well.hud.current?.kind, .hover(showsShortcut: false))
        XCTAssertEqual(well.hud.frame.height, singleHeight)
    }

    @MainActor
    func testHoverAndDragDoNotAdvertiseAnAlternativeThatLostPermission() async throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let (app, prefs) = try fixture()
        defer {
            app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            _ = DisplayUploadFixture.takeRequests()
        }
        let receipt = try configureDestinations(prefs, receiptPath: "/restricted")
        try prefs.removeWebhook(XCTUnwrap(prefs.webhookConnections.first?.id))
        app.reconcileDisplays([screen])
        let well = try XCTUnwrap(app.wells.first)
        app.chooseDestination = { _ in receipt }
        XCTAssertTrue(app.mercuryView(well.view, didReceive: [.png(Data([1]))], choosingDestination: true))
        // History shows failure before the journal write finishes and the well accepts hints again.
        let deadline = ContinuousClock.now + .seconds(6)
        while well.hud.current?.kind != .error, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(well.hud.current?.kind, .error)
        XCTAssertEqual(prefs.recentDrops.first?.status, .failed)
        well.hud.hide(immediate: true)
        well.isVisible = true
        app.mercuryView(well.view, hoverChanged: true)
        XCTAssertEqual(well.hud.current?.text, "Drop to Inbox")
        XCTAssertEqual(well.hud.current?.kind, .hover(showsShortcut: false))
        app.trackFileDrag(at: CGPoint(x: screen.frame.midX, y: screen.frame.midY))
        XCTAssertEqual(well.hud.current?.text, "Drop to Inbox")
        XCTAssertEqual(well.hud.current?.kind, .watching(showsShortcut: false))
        app.mercuryViewDragEntered(well.view)
        XCTAssertEqual(well.hud.current?.kind, .drag(allowed: true, showsShortcut: false))
        app.mercuryViewDragEnded(well.view)
    }

    @MainActor
    func testDragHintWithOneDestinationOrNoDefault() throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let (app, prefs) = try fixture()
        defer { app.reconcileDisplays([]) }
        let hook = try prefs.saveWebhook(name: "Files", endpoint: "https://files.example.com/drop", signingKey: "")
        app.reconcileDisplays([screen])
        let well = try XCTUnwrap(app.wells.first)
        well.isVisible = true
        let point = CGPoint(x: screen.frame.midX, y: screen.frame.midY)
        app.trackFileDrag(at: point)
        XCTAssertEqual(well.hud.current?.text, "Drop to Files")
        XCTAssertEqual(well.hud.current?.meta, "")
        XCTAssertEqual(well.hud.current?.kind, .watching(showsShortcut: false))
        app.mercuryViewDragEnded(well.view)

        _ = try configureDestinations(prefs)
        try prefs.removeWebhook(hook)
        XCTAssertNil(prefs.defaultDestination)
        app.trackFileDrag(at: point)
        XCTAssertEqual(well.hud.current?.text, "Drop to choose a destination")
        XCTAssertEqual(well.hud.current?.kind, .watching(showsShortcut: false))
        app.mercuryViewDragEnded(well.view)
        XCTAssertNil(well.hud.current)
    }

    @MainActor
    func testHoverExpiresWithoutMouseExitAndQuickExitCannotLeaveBubbleBehind() async throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let (app, prefs) = try fixture()
        defer { app.reconcileDisplays([]) }
        let receipts = try configureDestinations(prefs)
        let hook = try XCTUnwrap(prefs.webhookConnections.first)
        try prefs.setDefaultDestination(hook.destinationID)
        try prefs.removeWebhook(hook.id)
        app.reconcileDisplays([screen])
        let well = try XCTUnwrap(app.wells.first)
        // Simulate a visible well while keeping the test windows transparent.
        well.isVisible = true
        app.mercuryView(well.view, hoverChanged: true)
        // With no default, dropping already opens the chooser without Option.
        XCTAssertEqual(well.hud.current?.kind, .hover(showsShortcut: false))
        XCTAssertEqual(well.hud.current?.text, "Drop to choose a destination")
        try prefs.setDefaultDestination(receipts)
        app.mercuryView(well.view, hoverChanged: true)
        XCTAssertEqual(well.hud.current?.kind, .hover(showsShortcut: true))
        app.mercuryView(well.view, hoverChanged: false)
        try await waitForDismissal(well.hud, timeout: .seconds(1))

        app.mercuryView(well.view, hoverChanged: true)
        XCTAssertTrue(well.hud.isVisible)
        XCTAssertEqual(well.hud.current?.kind, .hover(showsShortcut: true))
        // A lost exit used to leave the floating hint onscreen forever.
        try await waitForDismissal(well.hud, timeout: .seconds(4))
    }

    @MainActor
    func testStaleHintTimeoutAndExitEventsCannotClearProgressOrFailure() async throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let (app, prefs) = try fixture()
        defer { app.reconcileDisplays([]) }
        try prefs.saveWebhook(name: "Files", endpoint: "https://files.example.com/drop", signingKey: "")
        app.reconcileDisplays([screen])
        let well = try XCTUnwrap(app.wells.first)
        well.isVisible = true
        app.mercuryView(well.view, hoverChanged: true)
        XCTAssertEqual(well.hud.current?.kind, .hover(showsShortcut: false))
        well.showHUD("file.png", meta: "21%", kind: .uploading)
        app.mercuryView(well.view, hoverChanged: false)
        app.trackFileDrag(at: CGPoint(x: screen.frame.midX, y: screen.frame.midY))
        XCTAssertEqual(well.hud.current?.kind, .uploading)
        app.mercuryViewDragEntered(well.view)
        app.mercuryViewDragEnded(well.view)
        try await Task.sleep(for: .milliseconds(2600))
        XCTAssertEqual(well.hud.current?.kind, .uploading)
        XCTAssertTrue(well.hud.isVisible)
        well.showHUD("Upload failed", kind: .error)
        app.mercuryView(well.view, hoverChanged: true)
        app.mercuryViewDragExited(well.view)
        app.mercuryView(well.view, hoverChanged: false)
        XCTAssertEqual(well.hud.current?.kind, .error)
    }

    @MainActor
    func testSingleS3DropOffersLinksForDefaultAndChosenDestination() async throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let board = NSPasteboard.withUniqueName()
        let (app, prefs) = try fixture(pasteboard: board)
        defer {
            app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            board.releaseGlobally()
            _ = DisplayUploadFixture.takeRequests()
        }
        var settings = S3Settings()
        settings.bucket = "photos"
        settings.accessKey = "test"
        settings.secretKey = "example"
        let id = try prefs.saveS3(name: "Private", settings: settings)
        settings.afterUpload = .publicLink
        settings.publicBase = "https://cdn.example.com"
        let publicID = try prefs.saveS3(name: "Public", settings: settings)
        app.reconcileDisplays([screen])
        let well = try XCTUnwrap(app.wells.first)
        well.isVisible = true
        let durations: [S3QuickLink] = [.temporary(.quarterHour), .temporary(.sixHours), .temporary(.day)]

        func drop(choose: Bool) async throws -> S3QuickActionsPanel {
            XCTAssertTrue(app.mercuryView(well.view, didReceive: [.png(Data([1]))], choosingDestination: choose))
            let deadline = ContinuousClock.now + .seconds(4)
            while well.hud.quickActions == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let panel = try XCTUnwrap(well.hud.quickActions)
            XCTAssertTrue(panel.isVisible)
            XCTAssertFalse(panel.canBecomeKey)
            XCTAssertFalse(panel.ignoresMouseEvents)
            XCTAssertTrue(well.hud.ignoresMouseEvents)
            XCTAssertTrue(screen.visibleFrame.contains(panel.frame))
            XCTAssertGreaterThan(panel.frame.width, 150)
            let pad = WhisperHUDPanel.shadowInset
            XCTAssertFalse(well.hud.frame.insetBy(dx: pad, dy: pad).intersects(panel.frame))
            return panel
        }

        XCTAssertTrue(board.setString("unchanged", forType: .string))
        let single = try await drop(choose: false)
        XCTAssertEqual(single.links, durations)
        XCTAssertEqual(board.string(forType: .string), "unchanged")
        single.select(.temporary(.sixHours))
        let signed = try XCTUnwrap(board.string(forType: .string))
        XCTAssertTrue(signed.contains("X-Amz-Expires=21600&"))
        XCTAssertTrue(signed.contains("X-Amz-Signature="))
        XCTAssertEqual(well.hud.current?.meta, "Expires in 6 hours")
        XCTAssertNil(well.hud.quickActions)
        XCTAssertFalse(single.isVisible)

        app.chooseDestination = { picker in picker.choices.first { $0.id.connectionID == publicID }?.id }
        let chosen = try await drop(choose: true)
        XCTAssertEqual(chosen.links, [.publicLink] + durations)
        XCTAssertEqual(prefs.defaultDestinationID?.connectionID, id)
        let key = try XCTUnwrap(prefs.recentDrops.first?.objectKey)
        let expected = "https://cdn.example.com/" + key
        XCTAssertEqual(board.string(forType: .string), expected)
        board.clearContents()
        chosen.select(.publicLink)
        XCTAssertEqual(board.string(forType: .string), expected)
        XCTAssertNil(well.hud.quickActions)

        let interrupted = try await drop(choose: false)
        app.trackFileDrag(at: NSEvent.mouseLocation)
        XCTAssertNil(well.hud.quickActions)
        interrupted.select(.temporary(.day))
        XCTAssertEqual(board.string(forType: .string), expected)
        app.mercuryViewDragEnded(well.view)

        let stale = try await drop(choose: true)
        let clipboardVersion = board.changeCount
        try prefs.removeS3(publicID)
        stale.select(.temporary(.quarterHour))
        XCTAssertEqual(well.hud.current?.kind, .error)
        XCTAssertNil(well.hud.quickActions)
        XCTAssertEqual(board.changeCount, clipboardVersion)
    }

    @MainActor
    func testS3DropCopiesSignedLinksOnceAndSavesObjectKeys() async throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let (app, prefs) = try fixture(pasteboard: board)
        defer {
            app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            _ = DisplayUploadFixture.takeRequests()
        }
        var settings = S3Settings()
        settings.bucket = "photos"
        settings.accessKey = "test"
        settings.secretKey = "example"
        settings.afterUpload = .temporary
        try prefs.saveS3(name: "Share", settings: settings)
        app.reconcileDisplays([screen])
        let well = try XCTUnwrap(app.wells.first)
        well.isVisible = true
        let items: [DroppedFileItem] = [.png(Data([1])), .png(Data([2]))]
        XCTAssertTrue(app.mercuryView(well.view, didReceive: items))
        let deadline = ContinuousClock.now + .seconds(4)
        while well.hud.current?.kind != .success, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(well.hud.quickActions)
        XCTAssertEqual(well.hud.current?.text, "2 links copied")
        XCTAssertEqual(well.hud.current?.meta, "Expires in 24 hours")
        let links = try XCTUnwrap(board.string(forType: .string)).components(separatedBy: "\n")
        XCTAssertEqual(links.count, 2)
        XCTAssertTrue(links.allSatisfy { $0.contains("X-Amz-Signature=") })
        XCTAssertEqual(links.compactMap { URL(string: $0)?.lastPathComponent },
                       prefs.recentDrops.reversed().compactMap(\.objectKey))
        XCTAssertTrue(prefs.recentDrops.allSatisfy { prefs.storageForDeliveredDrop($0) == settings })
    }

    @MainActor
    func testDeliveredDropKeepsSuccessDespiteLatePointerAndDragEvents() async throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let (app, prefs) = try fixture()
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        prefs.authMode = .customWebhook
        prefs.endpointURL = "https://example.com/drops"
        app.reconcileDisplays([screen])
        let well = try XCTUnwrap(app.wells.first)
        well.isVisible = true
        app.mercuryView(well.view, hoverChanged: true)
        app.mercuryViewDragEntered(well.view)
        app.mercuryView(well.view, hoverChanged: false)
        XCTAssertEqual(well.hud.current?.kind, .drag(allowed: true))
        app.mercuryViewDragExited(well.view)
        app.mercuryViewDragEnded(well.view)
        XCTAssertTrue(app.mercuryView(well.view, didReceive: [.png(Data([1]))]))

        let deadline = ContinuousClock.now + .seconds(4)
        while well.hud.current?.kind != .success, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(prefs.recentDrops.first?.status, .delivered)
        XCTAssertNil(well.hud.quickActions)
        XCTAssertEqual(well.hud.current?.text, "Upload successful")
        XCTAssertEqual(well.hud.current?.meta, "example.com")
        app.mercuryView(well.view, hoverChanged: true)
        app.mercuryView(well.view, hoverChanged: false)
        app.mercuryViewDragExited(well.view)
        app.mercuryViewDragEnded(well.view)
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertEqual(well.hud.current?.kind, .success)
        XCTAssertTrue(well.hud.isVisible)
        XCTAssertEqual(well.hud.contentView?.alphaValue, 1)
        let point = CGPoint(x: screen.frame.midX, y: screen.frame.midY)
        app.trackFileDrag(at: point)
        XCTAssertEqual(well.hud.current?.kind, .success)
        try await waitForDismissal(well.hud, timeout: .seconds(4))
        app.trackFileDrag(at: point)
        XCTAssertEqual(well.hud.current?.kind, .watching(showsShortcut: false))
        app.mercuryViewDragEnded(well.view)
    }

    @MainActor
    private func waitForDismissal(_ hud: WhisperHUDPanel, timeout: Duration) async throws {
        let deadline = ContinuousClock.now + timeout
        while hud.isVisible, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(hud.current)
        XCTAssertFalse(hud.isVisible)
    }

    @MainActor
    func testPendingDropsStayInOrderWhenTheirDisplaysDisconnect() async throws {
        let statuses = try await dropAcrossDisplays(path: "/drops")
        XCTAssertEqual(DisplayUploadFixture.takeSizes(), [1, 2, 3])
        XCTAssertEqual(statuses, [.delivered, .delivered, .delivered])
    }

    @MainActor
    func testRejectedCredentialsHaltTheQueueAcrossDisplays() async throws {
        let statuses = try await dropAcrossDisplays(path: "/denied")
        XCTAssertEqual(DisplayUploadFixture.takeSizes(), [1])
        XCTAssertEqual(statuses, [.failed, .failed, .failed])
    }

    @MainActor
    private func waitForUploads(_ prefs: DropPreferences) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while prefs.recentDrops.contains(where: { $0.status == .uploading }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(prefs.recentDrops.contains { $0.status == .uploading })
    }

    @MainActor
    private func configureDestinations(_ prefs: DropPreferences, receiptPath: String = "/receipts") throws -> DropDestinationID {
        let id = try prefs.saveOAuthConnection(OAuthSignInResult(
            baseURL: "https://home.example.com", accessToken: "oauth-test-token", revocationEndpoint: "",
            account: OSAccountSnapshot(
                userName: "Alex", userEmail: "alex@example.com", workspaceName: "HomeOS",
                destinations: [
                    .init(id: "receipts", name: "Receipts", endpoint: "https://home.example.com" + receiptPath, maxBytes: 4),
                    .init(id: "inbox", name: "Inbox", endpoint: "https://home.example.com/drops")
                ], defaultDestinationID: "inbox"
            )
        ))
        try prefs.saveWebhook(name: "Photos", endpoint: "https://images.example.com/photos", signingKey: "test-secret")
        return DropDestinationID(connectionID: id, destinationID: "receipts")
    }

    @MainActor
    func testClickOnSourceWellDismissesPillsAndRestoresAutoFloatWithoutUploading() throws {
        guard let screen = NSScreen.screens.last else { throw XCTSkip("Requires a display") }
        let (app, prefs) = try fixture()
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        _ = try configureDestinations(prefs)
        prefs.windowLayer = .autoFloat
        app.reconcileDisplays(NSScreen.screens)
        let well = try XCTUnwrap(app.wells.last)
        let original = prefs.defaultDestinationID
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: CGPoint(x: 58, y: 58), modifierFlags: [], timestamp: 0,
            windowNumber: well.panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        var presented = false
        app.chooseDestination = { picker in
            presented = true
            XCTAssertTrue(screen.visibleFrame.contains(CGPoint(x: picker.frame.midX, y: picker.frame.midY)))
            XCTAssertEqual(well.panel.level, .floating)
            picker.alphaValue = 0
            picker.ignoresMouseEvents = true
            // Only post to this test process, never move the system pointer.
            let number = picker.windowNumber
            let timeout = Timer(timeInterval: 2, repeats: false) { _ in
                MainActor.assumeIsolated {
                    XCTFail("The outside click did not end tracking")
                    (NSApp.window(withWindowNumber: number) as? DestinationPicker)?.cancel()
                }
            }
            RunLoop.current.add(timeout, forMode: .eventTracking)
            defer { timeout.invalidate() }
            NSApp.postEvent(click, atStart: true)
            let result = picker.choose()
            XCTAssertFalse(picker.isVisible)
            return result
        }
        XCTAssertFalse(app.mercuryView(well.view, didReceive: [.png(Data([1]))], choosingDestination: true))
        XCTAssertTrue(presented)
        XCTAssertEqual(prefs.defaultDestinationID, original)
        XCTAssertTrue(prefs.recentDrops.isEmpty)
        XCTAssertLessThan(well.panel.level.rawValue, NSWindow.Level.normal.rawValue)
    }

    @MainActor
    func testOptionPillsCancelCleanlyAndSendOneBatchToExactlyOneDestination() async throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let (app, prefs) = try fixture()
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        let receipt = try configureDestinations(prefs)
        let inbox = prefs.defaultDestinationID
        let hook = try XCTUnwrap(prefs.webhookConnections.first?.destinationID)
        app.reconcileDisplays([screen])
        let well = try XCTUnwrap(app.wells.first)
        _ = DisplayUploadFixture.takeRequests()
        app.chooseDestination = { _ in nil }
        XCTAssertFalse(app.mercuryView(well.view, didReceive: [.png(Data([0]))], choosingDestination: true))
        XCTAssertTrue(prefs.recentDrops.isEmpty)
        app.chooseDestination = { picker in
            let choices = picker.choices
            let pad = DestinationStackLayout.inset
            XCTAssertTrue(screen.visibleFrame.contains(picker.frame.insetBy(dx: pad, dy: pad)))
            XCTAssertEqual(choices.first(where: \.isDefault)?.id, inbox)
            XCTAssertEqual(choices.first(where: { $0.id == receipt })?.title, "Receipts · HomeOS")
            return receipt
        }
        XCTAssertTrue(app.mercuryView(well.view, didReceive: [.png(Data([1])), .png(Data([2]))], choosingDestination: true))
        XCTAssertTrue(app.mercuryView(well.view, didReceive: [.png(Data([3]))]))
        XCTAssertEqual(prefs.defaultDestinationID, inbox)
        try prefs.setDefaultDestination(hook)
        XCTAssertTrue(app.mercuryView(well.view, didReceive: [.png(Data([4]))]))
        try await waitForUploads(prefs)
        XCTAssertEqual(prefs.recentDrops.map(\.routeLabel), ["Photos", "Inbox", "Receipts", "Receipts"])
        XCTAssertTrue(prefs.recentDrops.allSatisfy { $0.status == .delivered })
        let requests = DisplayUploadFixture.takeRequests()
        XCTAssertEqual(requests.map { $0.url?.path }, ["/receipts", "/receipts", "/drops", "/photos"])
        for request in requests.prefix(3) {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer oauth-test-token")
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Drop-Route"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Webhook-Signature"))
        }
        let webhook = try XCTUnwrap(requests.last)
        XCTAssertEqual(webhook.url?.host, "images.example.com")
        XCTAssertNil(webhook.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNotNil(webhook.value(forHTTPHeaderField: "Webhook-Signature"))
    }

    @MainActor
    func testChangedDestinationDuringPickerAndOversizedReceiptNeverReachTransport() async throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let (app, prefs) = try fixture()
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        let receipt = try configureDestinations(prefs)
        let hook = try XCTUnwrap(prefs.webhookConnections.first)
        app.reconcileDisplays([screen])
        let well = try XCTUnwrap(app.wells.first)
        _ = DisplayUploadFixture.takeRequests()
        app.chooseDestination = { _ in
            do { try prefs.removeWebhook(hook.id) } catch { XCTFail(error.localizedDescription) }
            return hook.destinationID
        }
        XCTAssertFalse(app.mercuryView(well.view, didReceive: [.png(Data([1]))], choosingDestination: true))
        XCTAssertTrue(prefs.recentDrops.isEmpty)
        try prefs.setDefaultDestination(receipt)
        XCTAssertTrue(app.mercuryView(well.view, didReceive: [.png(Data(repeating: 1, count: 5))]))
        try await waitForUploads(prefs)
        XCTAssertEqual(prefs.recentDrops.first?.status, .failed)
        XCTAssertTrue(prefs.recentDrops.first?.statusDetail?.contains("Receipts") == true)
        XCTAssertTrue(DisplayUploadFixture.takeRequests().isEmpty)
    }

    @MainActor
    func testUnauthorizedConnectionAndDeniedDestinationHaveDifferentQueueBoundaries() async throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        for path in ["/denied", "/restricted"] {
            let (app, prefs) = try fixture()
            defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
            let receipt = try configureDestinations(prefs, receiptPath: path)
            app.reconcileDisplays([screen])
            let well = try XCTUnwrap(app.wells.first)
            app.chooseDestination = { _ in receipt }
            _ = DisplayUploadFixture.takeRequests()
            XCTAssertTrue(app.mercuryView(well.view, didReceive: [.png(Data([1]))], choosingDestination: true))
            XCTAssertTrue(app.mercuryView(well.view, didReceive: [.png(Data([2]))]))
            XCTAssertTrue(app.mercuryView(well.view, didReceive: [.png(Data([3]))], choosingDestination: true))
            try prefs.setDefaultDestination(XCTUnwrap(prefs.webhookConnections.first?.destinationID))
            XCTAssertTrue(app.mercuryView(well.view, didReceive: [.png(Data([4]))]))
            try await waitForUploads(prefs)
            let paths = DisplayUploadFixture.takeRequests().compactMap { $0.url?.path }
            XCTAssertEqual(paths, path == "/denied" ? [path, "/photos"] : [path, "/drops", "/photos"])
            XCTAssertEqual(prefs.recentDrops.map(\.status), [.delivered, .failed, path == "/denied" ? .failed : .delivered, .failed])
        }
    }

    @MainActor
    private func dropAcrossDisplays(path: String) async throws -> [DropRecord.Status] {
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("Requires a display") }
        let (app, prefs) = try fixture()
        prefs.authMode = .customWebhook
        prefs.endpointURL = "https://example.com" + path
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        app.reconcileDisplays(NSScreen.screens)
        let first = try XCTUnwrap(app.wells.first)
        let last = try XCTUnwrap(app.wells.last)
        _ = DisplayUploadFixture.takeSizes()
        XCTAssertTrue(app.mercuryView(first.view, didReceive: [.png(Data([1]))]))
        XCTAssertTrue(app.mercuryView(last.view, didReceive: [.png(Data([1, 2]))]))
        XCTAssertTrue(app.mercuryView(first.view, didReceive: [.png(Data([1, 2, 3]))]))
        app.reconcileDisplays([])
        let deadline = ContinuousClock.now + .seconds(5)
        while prefs.recentDrops.contains(where: { $0.status == .uploading }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        return prefs.recentDrops.map(\.status)
    }
}
