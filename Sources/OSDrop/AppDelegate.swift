import AppKit
import SwiftUI
import OSDropCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, MercuryWellInteractionDelegate {
    private struct PendingDrop {
        let job: QueuedDropJob
        let displayID: CGDirectDisplayID
    }

    private let preferences: DropPreferences
    private let uploader: DropUploader
    private lazy var settingsController = SettingsController(preferences: preferences, uploader: uploader)
    private let makeWell: @MainActor (CGDirectDisplayID, NSScreen) -> DisplayWell
    private(set) var wells: [DisplayWell] = []
    private weak var popoverWell: DisplayWell?
    private weak var uploadWell: DisplayWell?
    private var uploadProgress = 0.0
    private var popoverAnchorPanel: PopoverAnchorPanel!
    private var statusItem: NSStatusItem?
    private var popover: NSPopover!

    private var dragMonitor: Any?
    private var inputMonitor: Any?
    private var localInputMonitor: Any?
    private let spaceTransition = SpaceTransition()
    private let overlapWatcher = WindowOverlapWatcher()
    private var screensAsleep = false
    private var lastDragPasteboardCount: Int = NSPasteboard(name: .drag).changeCount
    private var isSystemFileDragActive = false
    private var isGlobalWindowDragActive = false
    private var isElevatedForGlobalDrag = false
    private var isUploading = false
    private var activeJobID: UUID?
    private var isRepositioningPopover = false
    private var activeUploadTask: Task<Void, Never>?
    private var pendingDropQueue: [PendingDrop] = []
    private var hasActiveUploads: Bool { isUploading || !pendingDropQueue.isEmpty }

    override convenience init() {
        let preferences = DropPreferences(
            historyDirectory: URL.applicationSupportDirectory.appendingPathComponent("com.aarondfrancis.osdrop", isDirectory: true)
        )
        self.init(preferences: preferences) { id, screen in
            DisplayWell(displayID: id, screen: screen, preferences: preferences, backdrop: BackdropCaptureService())
        }
    }

    init(
        preferences: DropPreferences,
        uploader: DropUploader = DropUploader(),
        makeWell: @escaping @MainActor (CGDirectDisplayID, NSScreen) -> DisplayWell
    ) {
        self.preferences = preferences
        self.uploader = uploader
        self.makeWell = makeWell
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        NotificationCenter.default.addObserver(
            self, selector: #selector(handleScreenChange), name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        startWhenDisplayAvailable()
    }

    private func startWhenDisplayAvailable() {
        guard popover == nil, !NSScreen.screens.isEmpty else { return }
        setupPopover()
        syncMenuBarItem()
        setupBackdropCallbacks()
        setupWorkspaceObservers()
        setupInputMonitors()
        reconcileDisplays(NSScreen.screens)
        settingsController.startBackgroundUpdateChecks()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if settingsController.deferQuitDuringInstall(reply: { sender.reply(toApplicationShouldTerminate: $0) }) {
            return .terminateLater
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        spaceTransition.cancel()
        overlapWatcher.watch([:])
        wells.forEach { $0.remove() }
        wells.removeAll()
        if let m = dragMonitor { NSEvent.removeMonitor(m) }
        if let m = inputMonitor { NSEvent.removeMonitor(m) }
        if let m = localInputMonitor { NSEvent.removeMonitor(m) }
        activeUploadTask?.cancel()
        activeUploadTask = nil
        settingsController.stopBackgroundTasks()
        activeJobID = nil
        pendingDropQueue.removeAll()
        preferences.markInFlightDropsInterrupted()
    }

    // MARK: - Window & UI Setup

    private func well(for view: NSView) -> DisplayWell? {
        wells.first { $0.view === view }
    }

    private var menuWell: DisplayWell? {
        let mouse = NSEvent.mouseLocation
        return wells.first { $0.screen.frame.contains(mouse) } ?? wells.first
    }

    /// Keep each display's renderer alive across changes to screen order or geometry.
    func reconcileDisplays(_ screens: [NSScreen]) {
        let previous = Dictionary(uniqueKeysWithValues: wells.map { ($0.displayID, $0) })
        var seen = Set<CGDirectDisplayID>()
        wells = screens.compactMap { screen in
            guard let id = screen.displayID, seen.insert(id).inserted else { return nil }
            guard let well = previous[id] else { return makeWell(id, screen) }
            well.screen = screen
            return well
        }

        for well in previous.values where !seen.contains(well.displayID) {
            if popoverWell === well {
                popover.close()
                popover.contentViewController = nil
                popoverWell = nil
            }
            if uploadWell === well { uploadWell = nil }
            well.remove()
        }

        for well in wells {
            if previous[well.displayID] == nil {
                well.view.interactionDelegate = self
                well.backdrop.onBackdropUpdated = { [weak self, weak well] frame in
                    guard let self, let well else { return }
                    well.isRefreshing = false
                    well.view.applyBackdropFrame(frame)
                    self.updateOverlapWatcherState()
                }
                well.panel.applyWindowLayer(preferences.windowLayer, draggingElevated: isElevatedForGlobalDrag)
                well.panel.orderFrontRegardless()
            } else {
                well.backdrop.invalidateDirectWallpaperCache()
                well.backdrop.invalidateFilterCache()
                if well.isDragging {
                    well.move(to: well.panel.frame.origin)
                } else {
                    relayoutPanel(well, animated: false, repositionPopover: true)
                }
                refreshBackdrop(for: well, debounceMs: 200, fullScreen: well.isDragging)
            }
        }
        if isUploading, uploadWell == nil {
            uploadWell = wells.first
            uploadWell?.view.setUploading(true, progress: uploadProgress)
        }
        syncRendererSettings()
        updateVisibility()
    }

    private func setupPopover() {
        settingsController.onLayoutChanged = { [weak self] in
            guard let self else { return }
            for well in self.wells where !well.isDragging {
                let target = self.relayoutPanel(well, animated: true)
                self.refreshBackdrop(for: well, debounceMs: 310, targetFrame: target)
            }
        }
        settingsController.onRendererSettingsChanged = { [weak self] in
            self?.syncRendererSettings()
        }
        settingsController.onCornerChanged = { [weak self] in
            guard let self, let well = self.popoverWell else { return }
            self.moveToCorner(well)
        }
        settingsController.onBackdropModeChanged = { [weak self] in
            self?.refreshAllBackdrops()
        }
        settingsController.onWindowLayerChanged = { [weak self] in
            guard let self else { return }
            for well in self.wells {
                well.panel.applyWindowLayer(self.preferences.windowLayer, draggingElevated: self.isElevatedForGlobalDrag)
                self.refreshBackdrop(for: well, debounceMs: 120)
            }
        }
        settingsController.onMenuBarVisibilityChanged = { [weak self] in
            self?.syncMenuBarItem()
        }
        settingsController.onRefreshBackdrop = { [weak self] in
            self?.refreshAllBackdrops()
        }
        settingsController.onRetryDrop = { [weak self] record, confirmation in
            guard let self, let well = self.popoverWell ?? self.wells.first else { return }
            _ = self.enqueue(from: well) { [try self.preferences.acceptRetry(record, confirming: confirmation)] }
        }
        settingsController.hasActiveUploads = { [weak self] in
            self?.hasActiveUploads ?? false
        }
        settingsController.currentUpload = { [weak self] in self?.activeUploadTask }
        settingsController.onQuit = {
            NSApp.terminate(nil)
        }

        popoverAnchorPanel = PopoverAnchorPanel()

        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.appearance = NSAppearance(named: .darkAqua)
        popover.contentSize = NSSize(width: 356, height: 544)
    }

    private func syncMenuBarItem() {
        if preferences.showMenuBarIcon {
            guard statusItem == nil else { return }
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            if let button = item.button {
                button.image = makeStatusBarIcon()
                button.image?.isTemplate = true
                button.toolTip = "OS Drop"
                button.action = #selector(handleStatusBarClick(_:))
                button.sendAction(on: [.leftMouseUp, .rightMouseUp])
                button.target = self
            }
            statusItem = item
        } else if let existing = statusItem {
            if popover.isShown && !popoverAnchorPanel.isVisible {
                popover.performClose(nil)
            }
            NSStatusBar.system.removeStatusItem(existing)
            statusItem = nil
        }
    }

    private func makeStatusBarIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { _ in
            NSColor.labelColor.setStroke()
            NSColor.labelColor.setFill()

            let outer = NSBezierPath(ovalIn: NSRect(x: 2.5, y: 2.5, width: 13, height: 13))
            outer.lineWidth = 1.4
            outer.stroke()

            let inner = NSBezierPath(ovalIn: NSRect(x: 6.2, y: 6.2, width: 5.6, height: 5.6))
            inner.fill()
            return true
        }
        img.isTemplate = true
        return img
    }

    @objc private func handleStatusBarClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePopover(from: sender, preferredEdge: .minY)
            return
        }
        if event.type == .rightMouseUp {
            let menu = NSMenu()
            menu.addItem(withTitle: "Open Settings…", action: #selector(menuOpenSettings), keyEquivalent: ",")
            if let update = settingsController.updateInfo, update.available, let newVer = update.newVersion {
                menu.addItem(withTitle: "Update Available (v\(newVer))…", action: #selector(menuCheckForUpdates), keyEquivalent: "")
            } else {
                menu.addItem(withTitle: "Check for Updates…", action: #selector(menuCheckForUpdates), keyEquivalent: "")
            }
            menu.addItem(withTitle: "Refresh Blend", action: #selector(menuRefreshBackdrop), keyEquivalent: "r")
            menu.addItem(.separator())

            let cornerMenu = NSMenu()
            let position = menuWell.map { preferences.position(displayID: $0.displayID, screenFrame: $0.screen.frame) }
            for c in DropCorner.allCases {
                let item = NSMenuItem(title: c.label, action: #selector(menuSelectCorner(_:)), keyEquivalent: "")
                item.representedObject = c.rawValue
                item.state = (position?.corner == c && position?.offset == nil) ? .on : .off
                cornerMenu.addItem(item)
            }
            let cornerParent = NSMenuItem(title: "Corner", action: nil, keyEquivalent: "")
            cornerParent.submenu = cornerMenu
            menu.addItem(cornerParent)

            menu.addItem(.separator())
            menu.addItem(withTitle: "Quit OS Drop", action: #selector(menuQuit), keyEquivalent: "q")
            statusItem?.menu = menu
            statusItem?.button?.performClick(nil)
            statusItem?.menu = nil
        } else {
            togglePopover(from: sender, preferredEdge: .minY)
        }
    }

    @objc private func menuOpenSettings() {
        if let button = statusItem?.button {
            showPopover(from: button, preferredEdge: .minY)
        }
    }

    @objc private func menuCheckForUpdates() {
        settingsController.selectedTab = .updates
        if let button = statusItem?.button {
            showPopover(from: button, preferredEdge: .minY)
        }
        if settingsController.updateInfo?.available != true {
            settingsController.checkForUpdates()
        }
    }

    @objc private func menuRefreshBackdrop() {
        refreshAllBackdrops()
    }

    @objc private func menuSelectCorner(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let corner = DropCorner(rawValue: raw),
              let well = menuWell else { return }
        preferences.selectCorner(corner, displayID: well.displayID)
        moveToCorner(well)
    }

    private func moveToCorner(_ well: DisplayWell) {
        let target = relayoutPanel(well, animated: true, repositionPopover: true)
        refreshBackdrop(for: well, debounceMs: 310, targetFrame: target)
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
    }

    private func preferredPopoverEdge(for frame: CGRect, in screen: NSScreen) -> NSRectEdge {
        frame.midY >= screen.visibleFrame.midY ? .minY : .maxY
    }

    private func togglePopover(from view: NSView, preferredEdge: NSRectEdge) {
        if popover.isShown && popoverWell === (well(for: view) ?? menuWell) {
            popover.performClose(nil)
        } else {
            showPopover(from: view, preferredEdge: preferredEdge)
        }
    }

    private func showPopover(from view: NSView, preferredEdge: NSRectEdge, anchorFrame: CGRect? = nil) {
        guard let well = well(for: view) ?? menuWell else { return }
        if popoverWell !== well {
            if popover.isShown { popover.close() }
            popoverWell = well
            popover.contentViewController = NSHostingController(rootView: SettingsPopoverView(
                controller: settingsController, well: well
            ))
        }
        well.hud.hide(immediate: true)
        wells.forEach { $0.backdrop.refreshPermissionState() }
        updateOverlapWatcherState()
        settingsController.refreshSystemStatuses()

        if view === well.view {
            popoverAnchorPanel.setFrame(anchorFrame ?? well.panel.frame, display: false)
            popoverAnchorPanel.orderFrontRegardless()
            NSApp.activate()
            if let anchorView = popoverAnchorPanel.contentView {
                popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: preferredEdge)
            } else {
                popover.show(relativeTo: view.bounds, of: view, preferredEdge: preferredEdge)
            }
            if let popWindow = popover.contentViewController?.view.window {
                applyPopoverSurfaceColor(to: popWindow)
                popWindow.level = PopoverAnchorPanel.popoverLevel
                popWindow.makeKeyAndOrderFront(nil)
            }
        } else {
            popoverAnchorPanel.orderOut(nil)
            NSApp.activate()
            popover.show(relativeTo: view.bounds, of: view, preferredEdge: preferredEdge)
            if let popWindow = popover.contentViewController?.view.window {
                applyPopoverSurfaceColor(to: popWindow)
                popWindow.makeKeyAndOrderFront(nil)
            }
        }
    }

    /// Tints `NSPopoverFrame` (including the top/bottom arrow triangle) with the exact `#1E1E20`
    /// popover surface color so there is no lighter vibrancy seam at the arrow base.
    private func applyPopoverSurfaceColor(to window: NSWindow) {
        guard let contentView = window.contentView,
              let frameView = contentView.superview else { return }

        let surfaceColor = NSColor(srgbRed: 30 / 255, green: 30 / 255, blue: 32 / 255, alpha: 1).cgColor
        let bgID = NSUserInterfaceItemIdentifier("osdrop.popover.surface")

        if let existing = frameView.subviews.first(where: { $0.identifier == bgID }) {
            existing.frame = frameView.bounds
            existing.layer?.backgroundColor = surfaceColor
            return
        }

        let bgView = NSView(frame: frameView.bounds)
        bgView.identifier = bgID
        bgView.autoresizingMask = [.width, .height]
        bgView.wantsLayer = true
        bgView.layer?.backgroundColor = surfaceColor
        frameView.addSubview(bgView, positioned: .below, relativeTo: contentView)
    }

    func popoverDidClose(_ notification: Notification) {
        guard !isRepositioningPopover, !popover.isShown else { return }
        settingsController.showKey = false
        popoverAnchorPanel.orderOut(nil)
    }

    // MARK: - Backdrop Refresh & Workspace Observers

    private func setupBackdropCallbacks() {
        spaceTransition.onBegin = { [weak self] in
            self?.wells.forEach {
                $0.hud.hideHint(immediate: true)
                $0.backdrop.clearForSpaceChange()
            }
        }
        spaceTransition.onSettle = { [weak self] in
            guard let self else { return }
            for well in self.wells {
                self.refreshBackdrop(for: well, debounceMs: 0, fullScreen: well.isDragging)
            }
        }
        overlapWatcher.onChange = { [weak self] id in
            guard let self, let well = self.wells.first(where: { $0.displayID == id }),
                  self.canTrackOverlap(well) else { return }
            if self.isGlobalWindowDragActive || self.isSystemFileDragActive { well.needsPostDragRefresh = true }
            guard !self.isSystemFileDragActive else { return }
            well.backdrop.requestLiveUpdate(
                for: well.screen, windowFrame: well.panel.frame, mode: self.preferences.backdropMode
            )
        }
    }

    private func setupWorkspaceObservers() {
        let wsnc = NSWorkspace.shared.notificationCenter
        wsnc.addObserver(self, selector: #selector(handleSpaceChange), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(handleSleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(handleSleep), name: NSWorkspace.willSleepNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(handleWake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(handleWake), name: NSWorkspace.didWakeNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(updateVisibility), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(handleAppActivated), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(handleAppActivated), name: NSWorkspace.didHideApplicationNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(handleAppActivated), name: NSWorkspace.didUnhideApplicationNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(handleAppActivated), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(handleAppActivated), name: NSWorkspace.didTerminateApplicationNotification, object: nil)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleOcclusion(_:)),
            name: NSWindow.didChangeOcclusionStateNotification,
            object: nil
        )

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(handleBackdropTrigger), name: Notification.Name("com.apple.desktop.ready"), object: nil)
        dnc.addObserver(self, selector: #selector(handleBackdropTrigger), name: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil)
    }

    @objc private func handleSleep() {
        screensAsleep = true
        spaceTransition.cancel()
        isGlobalWindowDragActive = false
        wells.forEach { $0.needsPostDragRefresh = false }
        resetGlobalDragElevationIfNeeded()
        updateVisibility()
    }

    @objc private func handleWake() {
        screensAsleep = false
        for well in wells {
            well.backdrop.invalidateDirectWallpaperCache()
            well.backdrop.invalidateFilterCache()
        }
        updateVisibility()
    }

    @objc private func handleOcclusion(_ note: Notification) {
        guard note.object is DropPanel else { return }
        updateVisibility()
    }

    @objc private func updateVisibility() {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for well in wells {
            let visible = !screensAsleep && well.panel.isVisible && well.panel.occlusionState.contains(.visible)
            well.view.setPresentation(visible: visible, reduceMotion: reduceMotion)
            guard visible != well.isVisible else { continue }
            well.isVisible = visible
            if visible {
                refreshBackdrop(for: well, debounceMs: 80, fullScreen: well.isDragging)
            } else {
                well.hud.hideHint(immediate: true)
                well.isRefreshing = false
                well.backdrop.cancelPendingCaptures()
            }
        }
        updateOverlapWatcherState()
    }

    @objc private func handleSpaceChange() {
        spaceTransition.spaceChanged()
    }

    @objc private func handleBackdropTrigger() {
        for well in wells {
            well.backdrop.invalidateDirectWallpaperCache()
            well.backdrop.invalidateFilterCache()
            refreshBackdrop(for: well, debounceMs: 180)
        }
    }

    @objc private func handleAppActivated() {
        wells.forEach { $0.backdrop.invalidateFilterCache() }
        overlapWatcher.scan()
    }

    @objc private func handleScreenChange() {
        guard popover != nil else { startWhenDisplayAvailable(); return }
        reconcileDisplays(NSScreen.screens)
    }

    private func refreshAllBackdrops() {
        for well in wells {
            well.backdrop.invalidateDirectWallpaperCache()
            refreshBackdrop(for: well, debounceMs: 0, probePermission: true)
        }
        updateOverlapWatcherState()
    }

    private func refreshBackdrop(
        for well: DisplayWell,
        debounceMs: UInt64,
        fullScreen: Bool = false,
        probePermission: Bool = false,
        targetFrame: CGRect? = nil
    ) {
        guard well.isVisible, !spaceTransition.isActive else { return }
        if isSystemFileDragActive && preferences.backdropMode == .snapshotAll && well.backdrop.hasPermission && !probePermission {
            well.needsPostDragRefresh = true
            return
        }
        well.isRefreshing = true
        updateOverlapWatcherState()
        well.backdrop.scheduleRefresh(
            for: well.screen,
            windowFrame: targetFrame ?? well.panel.frame,
            mode: preferences.backdropMode,
            fullScreen: fullScreen,
            debounceMs: debounceMs,
            probePermission: probePermission
        )
    }

    private func resetGlobalDragElevationIfNeeded() {
        isSystemFileDragActive = false
        if isElevatedForGlobalDrag {
            isElevatedForGlobalDrag = false
            if preferences.windowLayer == .autoFloat {
                wells.forEach { $0.panel.applyWindowLayer(.autoFloat, draggingElevated: false) }
            }
        }
    }

    // MARK: - Space Gestures, Window Movement & Auto-Float File Drags

    private func setupInputMonitors() {
        dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) { [weak self] _ in
            MainActor.assumeIsolated { self?.globalDragMoved() }
        }
        // Global monitors skip events delivered to this app. Also clear a cancelled
        // session on the next press if its source swallowed the release.
        let events: NSEvent.EventTypeMask = [.leftMouseUp, .leftMouseDown, .gesture, .swipe]
        inputMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] event in
            MainActor.assumeIsolated { self?.handleInput(event) }
        }
        localInputMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            MainActor.assumeIsolated { self?.handleInput(event) }
            return event
        }
    }

    private func handleInput(_ event: NSEvent) {
        if event.type == .leftMouseUp || event.type == .leftMouseDown {
            if event.type == .leftMouseDown { wells.forEach { $0.hud.hideHover() } }
            globalDragEnded()
        } else if wells.contains(where: { $0.isVisible && ($0.backdrop.hasPermission || preferences.backdropMode == .directWallpaper) }) {
            spaceTransition.observe(event)
        }
    }

    private func globalDragMoved() {
        guard !screensAsleep else { return }
        let board = NSPasteboard(name: .drag)
        if board.changeCount != lastDragPasteboardCount {
            lastDragPasteboardCount = board.changeCount
            if board.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
                || board.availableType(from: [.png, .tiff]) != nil {
                isSystemFileDragActive = true
                wells.forEach { $0.hud.hideHover() }
                if preferences.windowLayer == .autoFloat && !isElevatedForGlobalDrag {
                    isElevatedForGlobalDrag = true
                    for well in wells {
                        well.panel.applyWindowLayer(.autoFloat, draggingElevated: true)
                        well.panel.orderFrontRegardless()
                    }
                }
            }
        }
        guard !isSystemFileDragActive, wells.contains(where: canTrackOverlap) else { return }
        isGlobalWindowDragActive = true
        overlapWatcher.scan(duringDrag: true)
    }

    private func globalDragEnded() {
        let wasFileDrag = isSystemFileDragActive
        guard wasFileDrag || isGlobalWindowDragActive else { return }
        if wasFileDrag { wells.forEach { $0.hud.hideHint() } }
        isGlobalWindowDragActive = false
        resetGlobalDragElevationIfNeeded()
        for well in wells where well.needsPostDragRefresh {
            well.needsPostDragRefresh = false
            refreshBackdrop(for: well, debounceMs: wasFileDrag ? 220 : 110)
        }
        overlapWatcher.scan()
    }

    private func canTrackOverlap(_ well: DisplayWell) -> Bool {
        well.isVisible && preferences.backdropMode == .snapshotAll && well.backdrop.hasPermission
            && !well.isDragging && !well.isRefreshing && !spaceTransition.isActive
    }

    private func updateOverlapWatcherState() {
        var frames: [CGDirectDisplayID: CGRect] = [:]
        for well in wells where canTrackOverlap(well) {
            frames[well.displayID] = well.panel.frame
        }
        overlapWatcher.watch(frames)
    }

    // MARK: - Layout & Rendering Sync

    @discardableResult
    private func relayoutPanel(_ well: DisplayWell, animated: Bool, repositionPopover: Bool = false) -> CGRect {
        let screen = well.screen
        let frame = preferences.windowFrame(
            displayID: well.displayID, screenFrame: screen.frame, visibleFrame: screen.visibleFrame
        )
        let anchored = popoverWell === well && popover.isShown && popoverAnchorPanel.isVisible
        let reopen = repositionPopover && anchored
        let wasAnimated = popover?.animates ?? false
        if reopen {
            isRepositioningPopover = true
            popover.animates = false
            popover.close()
            isRepositioningPopover = false
        }

        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.28
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                well.panel.animator().setFrame(frame, display: true)
                if anchored && !reopen {
                    popoverAnchorPanel.animator().setFrame(frame, display: false)
                }
            }
        } else {
            well.panel.setFrame(frame, display: true)
            if anchored && !reopen {
                popoverAnchorPanel.setFrame(frame, display: false)
            }
        }
        if reopen {
            showPopover(from: well.view, preferredEdge: preferredPopoverEdge(for: frame, in: screen), anchorFrame: frame)
            popover.animates = wasAnimated
        }
        return frame
    }

    private func syncRendererSettings() {
        for well in wells {
            well.view.gravity = Float(preferences.gravity)
            well.view.ambientSpeed = Float(preferences.ambientSpeed)
        }
    }

    // MARK: - MercuryWellInteractionDelegate

    func mercuryViewDidRequestSettings(from view: MercuryWellView) {
        guard let well = well(for: view) else { return }
        togglePopover(from: view, preferredEdge: preferredPopoverEdge(for: well.panel.frame, in: well.screen))
    }

    func mercuryViewDidBeginDragMove(_ view: MercuryWellView) {
        guard let well = well(for: view) else { return }
        well.isDragging = true
        updateOverlapWatcherState()
        well.hud.hide()
        if popover?.isShown == true { popover.performClose(nil) }
        // Reuse one full-display snapshot throughout the drag.
        refreshBackdrop(for: well, debounceMs: 0, fullScreen: true)
    }

    func mercuryView(_ view: MercuryWellView, didMoveTo origin: CGPoint) {
        well(for: view)?.move(to: origin)
    }

    func mercuryViewDidEndDragMove(_ view: MercuryWellView) {
        guard let well = well(for: view) else { return }
        well.isDragging = false
        preferences.saveCustomOrigin(well.panel.frame.origin, displayID: well.displayID, screenFrame: well.screen.frame)
        refreshBackdrop(for: well, debounceMs: 40)
    }

    func mercuryViewDragEntered(_ view: MercuryWellView) {
        guard let well = well(for: view) else { return }
        isSystemFileDragActive = true
        if popover?.isShown == true { popover.performClose(nil) }
        guard uploadWell !== well else { return }
        well.showHUD(
            preferences.isConfigured ? "Release to drop" : "Sign in to Laravel OS first",
            meta: preferences.isConfigured ? preferences.activeDestinationLabel : "",
            kind: .drag(allowed: preferences.isConfigured)
        )
    }

    func mercuryViewDragEnded(_ view: MercuryWellView) {
        globalDragEnded()
    }

    func mercuryViewDragExited(_ view: MercuryWellView) {
        well(for: view)?.hud.hideHint()
    }

    func mercuryView(_ view: MercuryWellView, hoverChanged hovered: Bool) {
        guard let well = well(for: view) else { return }
        guard hovered else { return well.hud.hideHover() }
        guard well.isVisible, !well.isDragging, !isSystemFileDragActive, !spaceTransition.isActive,
              uploadWell !== well, popover?.isShown != true else { return }
        well.showHUD(
            preferences.isConfigured ? "Drop to \(preferences.activeDestinationLabel)" : "Right-click to sign in",
            meta: preferences.isConfigured ? preferences.endpointHostLabel : "",
            kind: .hover
        )
    }

    // MARK: - Upload Orchestration

    func mercuryView(_ view: MercuryWellView, didReceive items: [DroppedFileItem]) -> Bool {
        guard let well = well(for: view), !items.isEmpty else { return false }
        guard preferences.isConfigured else {
            view.triggerErrorFlash()
            settingsController.selectedTab = .destination
            showPopover(from: view, preferredEdge: preferredPopoverEdge(for: well.panel.frame, in: well.screen))
            return false
        }
        return enqueue(from: well) { try preferences.acceptDrops(items) }
    }

    private func enqueue(from well: DisplayWell, _ accept: () throws -> [QueuedDropJob]) -> Bool {
        do {
            guard !settingsController.installingUpdate else {
                throw DropUploadError.transportFailure("Update in progress. Drop again after relaunch.")
            }
            if preferences.authMode == .customWebhook, !settingsController.commitSigningKeyDraft() {
                throw DropUploadError.transportFailure(preferences.lastKeychainError ?? "Check your signing key.")
            }
            let jobs = try accept()
            pendingDropQueue.append(contentsOf: jobs.map { PendingDrop(job: $0, displayID: well.displayID) })
            drainNextUploadBatch()
            return true
        } catch {
            well.view.triggerErrorFlash()
            well.showHUD("Drop not accepted", meta: error.localizedDescription, kind: .error)
            return false
        }
    }

    private func updateProgress(_ progress: Double) {
        uploadProgress = progress
        uploadWell?.view.setUploading(true, progress: progress)
    }

    private func drainNextUploadBatch() {
        guard !isUploading, let first = pendingDropQueue.first else { return }

        // Keep one FIFO upload queue. Progress belongs to the display that accepted the drop.
        let batch = pendingDropQueue.prefix { $0.displayID == first.displayID }.map(\.job)
        pendingDropQueue.removeFirst(batch.count)
        uploadWell = wells.first { $0.displayID == first.displayID } ?? wells.first

        let totalCount = batch.count
        let uploadStarted = CFAbsoluteTimeGetCurrent()
        let batchHostLabel = Set(batch.map(\.hostLabel)).count == 1 ? batch[0].hostLabel : "multiple destinations"

        isUploading = true
        updateProgress(0.08)

        activeUploadTask = Task { [weak self] in
            guard let self else { return }
            var succeeded = 0
            var lastError: String?
            var haltedAuthFailures: [(endpoint: String, auth: UploadAuth, message: String)] = []

            for (idx, job) in batch.enumerated() {
                guard !Task.isCancelled else { return }
                let changed = "Destination or account changed. Check settings and retry."
                guard self.preferences.canStart(job) else {
                    lastError = changed
                    self.markDropFailed(jobID: job.id, detail: changed)
                    continue
                }
                self.activeJobID = job.id
                defer { self.activeJobID = nil }

                // If an earlier item in this batch got 401/403 on the same endpoint/credentials, pause remaining items.
                if let halted = haltedAuthFailures.first(where: { $0.endpoint == job.endpointURL && $0.auth == job.auth }) {
                    self.markDropFailed(jobID: job.id, detail: halted.message)
                    continue
                }

                let name = job.displayFilename
                let label = totalCount > 1 ? "[\(idx + 1)/\(totalCount)] \(name)" : name
                self.uploadWell?.showHUD(label, meta: "0%", kind: .uploading)

                do {
                    let resp = try await self.uploader.uploadFile(
                        at: job.sourceURL,
                        displayFilenameOverride: job.displayFilename,
                        endpointRaw: job.endpointURL,
                        auth: job.auth,
                        routeHeader: job.routeHeader,
                        onPrepared: { @MainActor [weak self] filename, byteCount in
                            // Archiving a folder can take long enough for the user to sign out.
                            guard let self, self.activeJobID == job.id else { throw CancellationError() }
                            guard self.preferences.canStart(job) else { throw DropUploadError.transportFailure(changed) }
                            self.preferences.notePreparedPayload(id: job.id, filename: filename, byteCount: byteCount)
                        }
                    ) { [weak self] fileProgress in
                        Task { @MainActor [weak self] in
                            guard let self, self.activeJobID == job.id else { return }
                            let overall = (Double(idx) + fileProgress) / Double(totalCount)
                            self.updateProgress(overall)
                            let pct = Int(round(overall * 100))
                            self.uploadWell?.showHUD(label, meta: "\(pct)%", kind: .uploading)
                        }
                    }

                    succeeded += 1
                    self.markDropDelivered(jobID: job.id, response: resp)
                } catch let uploadError as DropUploadError {
                    let msg = uploadError.localizedDescription
                    lastError = msg
                    self.markDropFailed(jobID: job.id, detail: msg)
                    self.settingsController.reportRejectedUpload(uploadError, job: job)
                    switch uploadError {
                    case .unauthorized, .insufficientScope, .httpFailure(403, _):
                        if !haltedAuthFailures.contains(where: { $0.endpoint == job.endpointURL && $0.auth == job.auth }) {
                            haltedAuthFailures.append((job.endpointURL, job.auth, msg))
                        }
                    default:
                        break
                    }
                } catch {
                    let msg = error.localizedDescription
                    lastError = msg
                    self.markDropFailed(jobID: job.id, detail: msg)
                }
            }

            // Pause any newly queued jobs that also share any rejected credentials.
            if !haltedAuthFailures.isEmpty {
                var remaining: [PendingDrop] = []
                for pending in self.pendingDropQueue {
                    let queued = pending.job
                    if let halted = haltedAuthFailures.first(where: { $0.endpoint == queued.endpointURL && $0.auth == queued.auth }) {
                        self.markDropFailed(jobID: queued.id, detail: halted.message)
                    } else {
                        remaining.append(pending)
                    }
                }
                self.pendingDropQueue = remaining
            }

            // Ensure even a 4ms localhost upload sweeps smoothly to 100% before firing the completion ripple
            if succeeded == totalCount {
                self.updateProgress(1)
                let elapsed = CFAbsoluteTimeGetCurrent() - uploadStarted
                if elapsed < 0.36 {
                    try? await Task.sleep(nanoseconds: UInt64((0.36 - elapsed) * 1_000_000_000))
                }
            }

            guard !Task.isCancelled else { return }
            self.isUploading = false
            self.activeUploadTask = nil

            if succeeded == totalCount {
                self.uploadWell?.view.triggerSuccessPulse()
                let label = totalCount == 1 ? batchHostLabel : "\(totalCount) files · \(batchHostLabel)"
                self.uploadWell?.showHUD("Upload successful", meta: label, kind: .success)
            } else {
                self.uploadWell?.view.triggerErrorFlash()
                self.uploadWell?.showHUD(
                    lastError ?? "Upload failed",
                    meta: succeeded > 0 ? "\(succeeded)/\(totalCount) sent" : "Retry in Drops",
                    kind: .error
                )
            }
            self.uploadWell = nil

            // Drain any files dropped while this batch was in flight
            if !self.pendingDropQueue.isEmpty {
                self.drainNextUploadBatch()
            }
        }
    }

    private func markDropDelivered(jobID: UUID, response: UploadResponse) {
        guard var record = preferences.recentDrops.first(where: { $0.id == jobID }) else { return }
        if !response.displayFilename.isEmpty {
            record.filename = response.displayFilename
            let ext = URL(fileURLWithPath: response.displayFilename).pathExtension
            if !ext.isEmpty {
                record.fileExtension = ext.lowercased()
            }
        }
        record.byteSize = response.byteCount
        record.status = .delivered
        record.statusDetail = nil
        preferences.addOrUpdateDrop(record)
    }

    private func markDropFailed(jobID: UUID, detail: String) {
        guard var record = preferences.recentDrops.first(where: { $0.id == jobID }) else { return }
        record.status = .failed
        record.statusDetail = detail
        preferences.addOrUpdateDrop(record)
    }
}
