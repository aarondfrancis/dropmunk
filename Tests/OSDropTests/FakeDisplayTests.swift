import AppKit
import XCTest
@testable import OSDrop
import OSDropCore

/// The real-hardware versions live in MultiDisplayTests. These also run with one display.
final class FakeDisplayTests: XCTestCase {
    @MainActor private let left = FakeScreen(id: 900_001, frame: CGRect(x: -1440, y: -300, width: 1440, height: 900), scale: 1)
    @MainActor private let right = FakeScreen(id: 900_002, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117), scale: 2)

    @MainActor
    func testWellsKeepTheirIdentityAndPositionAcrossReorderRemovalAndReconnect() throws {
        let fixture = try AppFixture(self)
        defer { fixture.close() }
        let app = fixture.app
        app.reconcileDisplays([left, right, left])
        XCTAssertEqual(app.wells.map(\.displayID), [900_001, 900_002], "A mirrored entry must not add a second well")
        let first = try XCTUnwrap(app.wells.first)
        let second = try XCTUnwrap(app.wells.last)
        for well in app.wells {
            XCTAssertEqual(well.panel.frame, DropCorner.topRight.windowFrame(size: 116, inset: 0, in: well.screen.visibleFrame))
        }

        let unchanged = second.panel.frame
        app.mercuryViewDidBeginDragMove(first.view)
        app.mercuryView(first.view, didMoveTo: right.center)
        XCTAssertTrue(left.visibleFrame.contains(first.panel.frame), "A well can't cross to another display")
        let point = CGPoint(x: -1400, y: -260)
        app.mercuryView(first.view, didMoveTo: point)
        app.mercuryViewDidEndDragMove(first.view)

        app.reconcileDisplays([right, left])
        XCTAssertTrue(app.wells.first === second)
        XCTAssertTrue(app.wells.last === first)
        XCTAssertEqual(first.panel.frame.origin, point)
        XCTAssertEqual(second.panel.frame, unchanged)

        app.reconcileDisplays([right])
        XCTAssertEqual(app.wells.count, 1)
        XCTAssertFalse(first.panel.isVisible)
        XCTAssertNil(first.view.interactionDelegate)

        // The same display returns at a different place. Its offset follows it.
        let moved = FakeScreen(id: 900_001, frame: CGRect(x: 1728, y: 200, width: 1440, height: 900), scale: 1)
        app.reconcileDisplays([right, moved])
        XCTAssertEqual(app.wells.last?.panel.frame.origin, CGPoint(x: 1768, y: 240))

        let small = FakeScreen(id: 900_001, frame: CGRect(x: 1728, y: 0, width: 120, height: 180))
        app.reconcileDisplays([right, small])
        XCTAssertTrue(small.visibleFrame.contains(try XCTUnwrap(app.wells.last).panel.frame))
    }

    @MainActor
    func testFileDragCrossesDisplaysAndSurvivesRemovalOfTheActiveOne() throws {
        let fixture = try AppFixture(self)
        defer { fixture.close() }
        let app = fixture.app
        app.reconcileDisplays([left, right])
        app.wells.forEach { $0.isVisible = true }
        for active in [left, right] {
            app.trackFileDrag(at: active.center)
            for well in app.wells {
                XCTAssertEqual(well.hud.current?.text, well.screen === active ? "Drop to Files" : nil)
                XCTAssertEqual(well.panel.level, .floating)
            }
        }
        // The hint is clamped to its own display, not to whichever real screen is nearby.
        let hud = try XCTUnwrap(app.wells.last).hud
        let pad = WhisperHUDPanel.shadowInset
        XCTAssertTrue(right.visibleFrame.contains(hud.frame.insetBy(dx: pad, dy: pad)))

        let removed = try XCTUnwrap(app.wells.last)
        app.mercuryViewDragEntered(removed.view)
        app.reconcileDisplays([left])
        XCTAssertNil(removed.hud.current)
        let survivor = try XCTUnwrap(app.wells.first)
        survivor.isVisible = true
        app.trackFileDrag(at: left.center)
        XCTAssertEqual(survivor.hud.current?.text, "Drop to Files")
        app.checkForMissedRelease(pressedMouseButtons: 0)
        XCTAssertNil(survivor.hud.current)
        XCTAssertLessThan(survivor.panel.level.rawValue, NSWindow.Level.normal.rawValue)
        XCTAssertTrue(fixture.prefs.recentDrops.isEmpty)
    }

    @MainActor
    func testRemovingTheUploadingDisplayMovesProgressWithoutSendingTwice() async throws {
        let fixture = try AppFixture(self, holding: true)
        defer { fixture.close() }
        let app = fixture.app
        app.reconcileDisplays([left, right])
        let source = try XCTUnwrap(app.wells.first)
        let other = try XCTUnwrap(app.wells.last)
        XCTAssertTrue(app.mercuryView(source.view, didReceive: [.png(Data([1]))]))
        try await fixture.wait("The upload should start") { fixture.receiver.paths.count == 1 }
        app.reconcileDisplays([right])
        XCTAssertEqual((other.view.accessibilityValue() as? String)?.hasPrefix("Uploading"), true)
        app.reconcileDisplays([right, left])
        fixture.receiver.release()
        try await fixture.wait("The upload should finish") { other.hud.current?.kind == .success }
        XCTAssertEqual(fixture.prefs.recentDrops.map(\.status), [.delivered])
        XCTAssertEqual(fixture.receiver.paths, ["/drops"])
        XCTAssertEqual(fixture.announcements.count, 1)
    }

    @MainActor
    func testSleepEndsTheFileDragButTheUploadFinishesOnce() async throws {
        let fixture = try AppFixture(self, holding: true)
        defer { fixture.close() }
        let app = fixture.app
        app.setupWorkspaceObservers()
        app.reconcileDisplays([left])
        let well = try XCTUnwrap(app.wells.first)
        XCTAssertTrue(app.mercuryView(well.view, didReceive: [.png(Data([1]))]))
        try await fixture.wait("The upload should start") { fixture.receiver.paths.count == 1 }
        app.trackFileDrag(at: left.center)
        XCTAssertEqual(well.panel.level, .floating)

        let center = NSWorkspace.shared.notificationCenter
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertLessThan(well.panel.level.rawValue, NSWindow.Level.normal.rawValue)
        XCTAssertFalse(well.isVisible)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.declareTypes([.png], owner: nil)
        app.fileDragBoard = { board }
        app.globalDragMoved(choosingDestination: false, timestamp: 1)
        XCTAssertLessThan(well.panel.level.rawValue, NSWindow.Level.normal.rawValue, "Ignore drags while asleep")

        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        XCTAssertEqual(fixture.prefs.recentDrops.map(\.status), [.uploading])
        fixture.receiver.release()
        try await fixture.wait("The upload should finish") { well.hud.current?.kind == .success }
        XCTAssertEqual(fixture.prefs.recentDrops.map(\.status), [.delivered])
        XCTAssertEqual(fixture.receiver.paths.count, 1)
        app.globalDragMoved(choosingDestination: false, timestamp: 2)
        XCTAssertEqual(well.panel.level, .floating, "Drags work again after waking")
    }

    @MainActor
    func testUnrelatedDragsReadThePasteboardAtABoundedRate() throws {
        let fixture = try AppFixture(self)
        defer { fixture.close() }
        let app = fixture.app
        app.reconcileDisplays([left])
        let well = try XCTUnwrap(app.wells.first)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.declareTypes([.string], owner: nil)
        var reads = 0
        app.fileDragBoard = { reads += 1; return board }
        // About eight seconds of movement at 120 events per second.
        for event in 0..<1000 {
            app.globalDragMoved(choosingDestination: false, timestamp: Double(event) / 120)
        }
        XCTAssertGreaterThan(reads, 1)
        XCTAssertLessThanOrEqual(reads, 170)
        XCTAssertTrue(well.view.isPaused)
        XCTAssertNil(well.hud.current)

        board.declareTypes([.png], owner: nil)
        app.globalDragMoved(choosingDestination: false, timestamp: 9)
        XCTAssertEqual(well.panel.level, .floating, "A file drag must still be noticed")
        app.checkForMissedRelease(pressedMouseButtons: 0)
    }

    @MainActor
    func testSpaceTransitionShortensItsWaitAndSettlesOnce() throws {
        var waits: [TimeInterval] = []
        var scheduled: [Int: @MainActor @Sendable () -> Void] = [:]
        let transition = SpaceTransition { interval, action in
            waits.append(interval)
            let id = waits.count
            scheduled[id] = action
            return { scheduled[id] = nil }
        }
        var events: [String] = []
        transition.onBegin = { events.append("begin") }
        transition.onSettle = { events.append("settle") }
        transition.updateTouches(count: 3, center: CGPoint(x: 0.2, y: 0.4))
        transition.updateTouches(count: 3, center: CGPoint(x: 0.3, y: 0.4))
        transition.spaceChanged()
        XCTAssertEqual(waits, [0.8, 0.12])
        XCTAssertEqual(scheduled.count, 1, "The swipe's longer wait must be replaced")
        XCTAssertEqual(events, ["begin"])
        try XCTUnwrap(scheduled.values.first)()
        XCTAssertEqual(events, ["begin", "settle"])
        XCTAssertFalse(transition.isActive)
        transition.spaceChanged()
        transition.cancel()
        XCTAssertTrue(scheduled.isEmpty)
        XCTAssertEqual(events, ["begin", "settle", "begin"])
    }
}
