import AppKit
import Metal
import XCTest
@testable import OSDrop
import OSDropCore

private actor TestWallpaper: WallpaperLoading {
    private(set) var requests: [WallpaperRequest] = []
    private(set) var pending: CheckedContinuation<Void, Never>?
    private var pauseNext = false
    private var available = true

    func suspendNext() { pauseNext = true }
    func setAvailable(_ value: Bool) { available = value }
    func resume() {
        pending?.resume()
        pending = nil
    }

    func load(_ request: WallpaperRequest) async -> WallpaperBitmap? {
        requests.append(request)
        if pauseNext {
            pauseNext = false
            await withCheckedContinuation { pending = $0 }
        }
        guard available else { return nil }
        return WallpaperBitmap(bytes: Data([24, 64, 120, 255]), width: 1, height: 1, luma: 0.3)
    }
}

final class BlendTests: XCTestCase {
    @MainActor
    private func fixture(_ loader: TestWallpaper, allScreens: Bool = false) throws -> (AppDelegate, DropPreferences) {
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty, MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Requires a display and Metal")
        }
        let suite = "OSDrop.blend.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let prefs = DropPreferences(defaults: defaults, keychain: InMemorySecretStore())
        let app = AppDelegate(preferences: prefs) { id, screen in
            let well = DisplayWell(displayID: id, screen: screen, preferences: prefs, wallpaperSource: { _ in
                WallpaperSource(url: URL(fileURLWithPath: "/fixture.png"), scaling: .fill)
            }, loader: loader)
            well.panel.alphaValue = 0
            well.hud.alphaValue = 0
            well.panel.ignoresMouseEvents = true
            return well
        }
        app.dropGrace = .zero
        app.reconcileDisplays(allScreens ? NSScreen.screens : Array(NSScreen.screens.prefix(1)))
        for well in app.wells { well.isVisible = true }
        return (app, prefs)
    }

    @MainActor
    private func waitFor(_ condition: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let end = ContinuousClock.now + .seconds(3)
        while !(await condition()) {
            guard ContinuousClock.now < end else { return XCTFail("Timed out", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor
    func testGlassFloatsOnlyDuringFileDragsWhenEnabled() async throws {
        let loader = TestWallpaper()
        let (app, prefs) = try fixture(loader, allScreens: true)
        defer { app.reconcileDisplays([]) }
        let view = try XCTUnwrap(app.wells.first?.view)
        for mode in WindowLayerMode.allCases {
            prefs.windowLayer = mode
            app.applyWindowLayers()
            for well in app.wells {
                XCTAssertLessThan(well.panel.level.rawValue, NSWindow.Level.normal.rawValue)
            }
            app.mercuryViewDragEntered(view)
            for well in app.wells {
                if mode == .autoFloat {
                    XCTAssertEqual(well.panel.level, .floating)
                } else {
                    XCTAssertLessThan(well.panel.level.rawValue, NSWindow.Level.normal.rawValue)
                }
            }
            app.mercuryViewDragEnded(view)
            for well in app.wells {
                XCTAssertLessThan(well.panel.level.rawValue, NSWindow.Level.normal.rawValue)
            }
            app.mercuryViewDidBeginDragMove(view)
            app.mercuryViewDidEndDragMove(view)
        }
        try await Task.sleep(for: .milliseconds(150))
        let requests = await loader.requests
        XCTAssertTrue(requests.isEmpty)
        for well in app.wells {
            XCTAssertNil(well.view.wallpaper)
            XCTAssertTrue(well.view.isPaused)
        }
    }

    @MainActor
    func testAutoFloatClearsEveryDisplayAndRestoresSeparateCrops() async throws {
        let loader = TestWallpaper()
        let (app, prefs) = try fixture(loader, allScreens: true)
        defer { app.reconcileDisplays([]) }
        prefs.backdropMode = .wallpaper
        app.refreshBackdrops()
        try await waitFor { app.wells.allSatisfy { $0.view.wallpaper != nil } }
        let first = try XCTUnwrap(app.wells.first)
        app.mercuryViewDragEntered(first.view)
        for well in app.wells {
            XCTAssertNil(well.view.wallpaper)
            XCTAssertEqual(well.panel.level, .floating)
        }
        app.mercuryViewDragEnded(first.view)
        try await waitFor { app.wells.allSatisfy { $0.view.wallpaper != nil } }
        for well in app.wells {
            XCTAssertEqual(well.view.wallpaper?.displayID, well.displayID)
            XCTAssertEqual(well.view.wallpaper?.windowFrame, well.panel.frame)
            XCTAssertLessThan(well.panel.level.rawValue, NSWindow.Level.normal.rawValue)
        }

        app.mercuryViewDidBeginDragMove(first.view)
        XCTAssertNil(first.view.wallpaper)
        for other in app.wells.dropFirst() { XCTAssertNotNil(other.view.wallpaper) }
        let point = CGPoint(x: first.screen.visibleFrame.minX + 50, y: first.screen.visibleFrame.minY + 20)
        app.mercuryView(first.view, didMoveTo: point)
        app.mercuryViewDidEndDragMove(first.view)
        try await waitFor { first.view.wallpaper?.windowFrame.origin == point }
        prefs.windowLayer = .desktop
        app.applyWindowLayers()
        try await waitFor { first.view.wallpaper != nil }
        app.mercuryViewDragEntered(first.view)
        XCTAssertNotNil(first.view.wallpaper, "Disabling Float when dragging keeps the wallpaper in place")
        app.mercuryViewDragEnded(first.view)
    }

    @MainActor
    func testSpaceChangeClearsImmediatelyAndWaitsForSettle() async throws {
        let loader = TestWallpaper()
        let (app, prefs) = try fixture(loader)
        defer { app.reconcileDisplays([]) }
        let well = try XCTUnwrap(app.wells.first)
        prefs.backdropMode = .wallpaper
        app.refreshBackdrops()
        try await waitFor { well.wallpaperState == .wallpaper }
        app.handleSpaceChange()
        XCTAssertNil(well.view.wallpaper)
        app.refreshBackdrops()
        try await waitFor { well.wallpaperState == .wallpaper }
        let requests = await loader.requests
        XCTAssertEqual(requests.count, 2)
    }

    @MainActor
    func testFailedWallpaperAndRetryStayOnTheirOwnDisplay() async throws {
        let loader = TestWallpaper()
        let (app, prefs) = try fixture(loader, allScreens: true)
        defer { app.reconcileDisplays([]) }
        let well = try XCTUnwrap(app.wells.first)
        prefs.backdropMode = .wallpaper
        app.refreshBackdrops()
        try await waitFor { app.wells.allSatisfy { $0.wallpaperState == .wallpaper } }
        let others = app.wells.dropFirst().map { ($0, $0.view.wallpaper?.texture) }
        await loader.setAvailable(false)
        app.refreshBackdrop(for: well)
        try await waitFor { well.wallpaperState == .unavailable }
        XCTAssertNil(well.view.wallpaper)
        await loader.setAvailable(true)
        app.refreshBackdrop(for: well)
        try await waitFor { well.wallpaperState == .wallpaper }
        XCTAssertNotNil(well.view.wallpaper)
        for (other, texture) in others {
            XCTAssertTrue(other.view.wallpaper?.texture === texture)
        }
        let requests = await loader.requests
        XCTAssertEqual(requests.count, app.wells.count + 2)
    }

    @MainActor
    func testDisconnectReleasesWellWithoutWaitingForTheFile() async throws {
        let loader = TestWallpaper()
        let (app, prefs) = try fixture(loader)
        weak var removed = app.wells.first
        XCTAssertNotNil(removed)
        await loader.suspendNext()
        prefs.backdropMode = .wallpaper
        app.refreshBackdrops()
        try await waitFor { await loader.pending != nil }
        app.reconcileDisplays([])
        XCTAssertNil(removed)
        await loader.resume()
    }

    @MainActor
    func testLateWallpaperCannotRestoreAnOldSurface() async throws {
        let loader = TestWallpaper()
        let (app, prefs) = try fixture(loader)
        defer { app.reconcileDisplays([]) }
        let well = try XCTUnwrap(app.wells.first)
        for invalidate in [
            { prefs.backdropMode = .glass; app.refreshBackdrops() },
            { app.mercuryViewDragEntered(well.view) },
            { app.reconcileDisplays([]) }
        ] {
            await loader.suspendNext()
            prefs.backdropMode = .wallpaper
            prefs.windowLayer = .autoFloat
            app.applyWindowLayers()
            try await waitFor { await loader.pending != nil }
            invalidate()
            await loader.resume()
            try await Task.sleep(for: .milliseconds(40))
            XCTAssertNil(well.view.wallpaper)
            XCTAssertEqual(well.wallpaperState, .glass)
            prefs.backdropMode = .glass
            app.mercuryViewDragEnded(well.view)
        }
    }
}
