import AppKit
import os
import XCTest
@testable import OSDrop
import OSDropCore

private final class DisplayUploadFixture: URLProtocol, @unchecked Sendable {
    private static let received = OSAllocatedUnfairLock(initialState: [Int]())

    static func takeSizes() -> [Int] {
        received.withLock { sizes in
            defer { sizes.removeAll() }
            return sizes
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let size = Int(request.value(forHTTPHeaderField: "X-Drop-Size") ?? "") ?? 0
        Self.received.withLock { $0.append(size) }
        let url = request.url!
        let status = url.path == "/denied" ? 401 : 200
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class MultiDisplayTests: XCTestCase {
    @MainActor
    private func fixture() throws -> (AppDelegate, DropPreferences) {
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
        let app = AppDelegate(preferences: prefs, uploader: DropUploader(configuration: config)) { id, screen in
            let well = DisplayWell(
                displayID: id, screen: screen, preferences: prefs,
                backdrop: BackdropCaptureService(device: nil, checkPermission: { false })
            )
            // Exercise real AppKit layout without showing controls or capturing the user's desktop.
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
        XCTAssertNil(original.backdrop.onBackdropUpdated)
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
        XCTAssertFalse(first.backdrop === second.backdrop)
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
    func testHoverExpiresWithoutMouseExitAndQuickExitCannotLeaveBubbleBehind() async throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let (app, _) = try fixture()
        defer { app.reconcileDisplays([]) }
        app.reconcileDisplays([screen])
        let well = try XCTUnwrap(app.wells.first)
        // Simulate a visible well while keeping the test windows transparent.
        well.isVisible = true
        app.mercuryView(well.view, hoverChanged: true)
        XCTAssertEqual(well.hud.current?.kind, .hover)
        app.mercuryView(well.view, hoverChanged: false)
        try await waitForDismissal(well.hud, timeout: .seconds(1))

        app.mercuryView(well.view, hoverChanged: true)
        XCTAssertTrue(well.hud.isVisible)
        XCTAssertEqual(well.hud.current?.kind, .hover)
        // A lost exit used to leave the floating hint onscreen forever.
        try await waitForDismissal(well.hud, timeout: .seconds(4))
    }

    @MainActor
    func testStaleHintTimeoutAndExitEventsCannotClearProgressOrFailure() async throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let (app, _) = try fixture()
        defer { app.reconcileDisplays([]) }
        app.reconcileDisplays([screen])
        let well = try XCTUnwrap(app.wells.first)
        well.isVisible = true
        app.mercuryView(well.view, hoverChanged: true)
        XCTAssertEqual(well.hud.current?.kind, .hover)
        well.showHUD("file.png", meta: "21%", kind: .uploading)
        app.mercuryView(well.view, hoverChanged: false)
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
        try await waitForDismissal(well.hud, timeout: .seconds(4))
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
