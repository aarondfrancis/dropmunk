import AppKit
import SwiftUI
import OSDropCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, MercuryWellInteractionDelegate {
    private let preferences = DropPreferences(
        historyDirectory: URL.applicationSupportDirectory.appendingPathComponent("com.aarondfrancis.osdrop", isDirectory: true)
    )
    private let uploader = DropUploader()
    private lazy var backdrop = BackdropCaptureService(device: MTLCreateSystemDefaultDevice())
    private lazy var settingsController = SettingsController(
        preferences: preferences,
        backdrop: backdrop,
        uploader: uploader
    )

    private var dropPanel: DropPanel!
    private var popoverAnchorPanel: PopoverAnchorPanel!
    private var whisperHUD: WhisperHUDPanel!
    private var statusItem: NSStatusItem?
    private var popover: NSPopover!

    private var dragMonitor: Any?
    private var inputMonitor: Any?
    private var localInputMonitor: Any?
    private let spaceTransition = SpaceTransition()
    private let overlapWatcher = WindowOverlapWatcher()
    private var screensAsleep = false
    private var wellVisible = false
    private var refreshingBackdrop = false
    private var lastScreen: NSScreen!
    private var lastDragPasteboardCount: Int = NSPasteboard(name: .drag).changeCount
    private var isSystemFileDragActive = false
    private var isGlobalWindowDragActive = false
    private var needsPostDragRefresh = false
    private var isElevatedForGlobalDrag = false
    private var isDraggingWell = false
    private var lastDragDisplayID: CGDirectDisplayID?
    private var isUploading = false
    private var activeJobID: UUID?
    private var isRepositioningPopover = false
    private var activeUploadTask: Task<Void, Never>?
    private var pendingDropQueue: [QueuedDropJob] = []
    private var hasActiveUploads: Bool { isUploading || !pendingDropQueue.isEmpty }
    private var activeScreen: NSScreen {
        dropPanel?.screen ?? NSScreen.main ?? lastScreen
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        NotificationCenter.default.addObserver(
            self, selector: #selector(handleScreenChange), name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        startWhenDisplayAvailable()
    }

    private func startWhenDisplayAvailable() {
        guard dropPanel == nil, let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        lastScreen = screen
        setupDropPanel()
        setupWhisperHUD()
        setupPopover()
        syncMenuBarItem()
        setupBackdropCallbacks()
        setupWorkspaceObservers()
        setupInputMonitors()
        syncRendererSettings()
        updateVisibility()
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
        overlapWatcher.watch(nil)
        backdrop.cancelPendingCaptures()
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

    private func preferredLaunchScreen() -> NSScreen {
        if let savedDisplayID = preferences.customDisplayID,
           let matched = NSScreen.screens.first(where: { $0.displayID == savedDisplayID }) {
            return matched
        }
        if let cx = preferences.customOriginX, let cy = preferences.customOriginY {
            let pt = CGPoint(x: cx, y: cy)
            if let containing = NSScreen.screens.first(where: { $0.frame.contains(pt) }) {
                return containing
            }
        }
        return NSScreen.main ?? NSScreen.screens.first ?? lastScreen
    }

    private func setupDropPanel() {
        let screen = preferredLaunchScreen()
        let frame = targetWindowFrame(in: screen)
        dropPanel = DropPanel(frame: frame)
        dropPanel.mercuryView.interactionDelegate = self
        dropPanel.applyWindowLayer(preferences.windowLayer)
        dropPanel.orderFrontRegardless()
    }

    private func setupWhisperHUD() {
        whisperHUD = WhisperHUDPanel()
    }

    private func setupPopover() {
        settingsController.onLayoutChanged = { [weak self] in
            guard let self else { return }
            let target = self.relayoutPanel(animated: true, repositionPopover: false)
            self.syncRendererSettings()
            self.refreshBackdrop(debounceMs: 310, targetFrame: target)
        }
        settingsController.onRendererSettingsChanged = { [weak self] in
            self?.syncRendererSettings()
        }
        settingsController.onCornerChanged = { [weak self] in
            guard let self else { return }
            let target = self.relayoutPanel(animated: true, repositionPopover: true)
            self.syncRendererSettings()
            self.refreshBackdrop(debounceMs: 310, targetFrame: target)
        }
        settingsController.onBackdropModeChanged = { [weak self] in
            self?.refreshBackdrop(debounceMs: 0, probePermission: true)
            self?.updateOverlapWatcherState()
        }
        settingsController.onWindowLayerChanged = { [weak self] in
            guard let self else { return }
            self.dropPanel.applyWindowLayer(self.preferences.windowLayer, draggingElevated: self.isElevatedForGlobalDrag)
            self.refreshBackdrop(debounceMs: 120)
        }
        settingsController.onMenuBarVisibilityChanged = { [weak self] in
            self?.syncMenuBarItem()
        }
        settingsController.onRefreshBackdrop = { [weak self] in
            self?.backdrop.invalidateDirectWallpaperCache()
            self?.refreshBackdrop(debounceMs: 0, probePermission: true)
            self?.updateOverlapWatcherState()
        }
        settingsController.onRetryDrop = { [weak self] record, confirmation in
            guard let self else { return }
            _ = self.enqueue { [try self.preferences.acceptRetry(record, confirming: confirmation)] }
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
        popover.contentViewController = NSHostingController(rootView: SettingsPopoverView(controller: settingsController))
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
            for c in DropCorner.allCases {
                let item = NSMenuItem(title: c.label, action: #selector(menuSelectCorner(_:)), keyEquivalent: "")
                item.representedObject = c.rawValue
                item.state = (preferences.corner == c && preferences.customOriginX == nil) ? .on : .off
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
        refreshBackdrop(debounceMs: 0)
    }

    @objc private func menuSelectCorner(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let c = DropCorner(rawValue: raw) else { return }
        preferences.corner = c
        preferences.clearCustomOrigin()
        let target = relayoutPanel(animated: true, repositionPopover: true)
        refreshBackdrop(debounceMs: 310, targetFrame: target)
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
    }

    private func preferredPopoverEdge(for frame: CGRect, in screen: NSScreen) -> NSRectEdge {
        frame.midY >= screen.visibleFrame.midY ? .minY : .maxY
    }

    private func togglePopover(from view: NSView, preferredEdge: NSRectEdge) {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            showPopover(from: view, preferredEdge: preferredEdge)
        }
    }

    private func showPopover(from view: NSView, preferredEdge: NSRectEdge, anchorFrame: CGRect? = nil) {
        whisperHUD.hide(immediate: true)
        backdrop.refreshPermissionState()
        updateOverlapWatcherState()
        settingsController.refreshSystemStatuses()

        if view === dropPanel.mercuryView {
            popoverAnchorPanel.setFrame(anchorFrame ?? dropPanel.frame, display: false)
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
            self?.backdrop.clearForSpaceChange()
        }
        spaceTransition.onSettle = { [weak self] in
            guard let self else { return }
            self.refreshBackdrop(debounceMs: 0, fullScreen: self.isDraggingWell)
        }
        overlapWatcher.onChange = { [weak self] in
            guard let self, self.canTrackOverlap else { return }
            if self.isGlobalWindowDragActive || self.isSystemFileDragActive { self.needsPostDragRefresh = true }
            guard !self.isSystemFileDragActive else { return }
            self.backdrop.requestLiveUpdate(
                for: self.activeScreen, windowFrame: self.dropPanel.frame, mode: self.preferences.backdropMode
            )
        }
        backdrop.isTextureBusy = { [weak self] tex in
            self?.dropPanel.mercuryView.isTextureInUse(tex) ?? false
        }
        backdrop.onBackdropUpdated = { [weak self] frame in
            guard let self else { return }
            self.refreshingBackdrop = false
            self.dropPanel.mercuryView.applyBackdropFrame(frame)
            self.updateOverlapWatcherState()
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
            selector: #selector(updateVisibility),
            name: NSWindow.didChangeOcclusionStateNotification,
            object: dropPanel
        )

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(handleBackdropTrigger), name: Notification.Name("com.apple.desktop.ready"), object: nil)
        dnc.addObserver(self, selector: #selector(handleBackdropTrigger), name: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil)
    }

    @objc private func handleSleep() {
        screensAsleep = true
        spaceTransition.cancel()
        isGlobalWindowDragActive = false
        needsPostDragRefresh = false
        resetGlobalDragElevationIfNeeded()
        updateVisibility()
    }

    @objc private func handleWake() {
        screensAsleep = false
        backdrop.invalidateDirectWallpaperCache()
        backdrop.invalidateFilterCache()
        updateVisibility()
    }

    @objc private func updateVisibility() {
        let visible = !screensAsleep && dropPanel.isVisible && dropPanel.occlusionState.contains(.visible)
        dropPanel.mercuryView.setPresentation(visible: visible, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        guard visible != wellVisible else { return }
        wellVisible = visible
        if visible {
            refreshBackdrop(debounceMs: 80, fullScreen: isDraggingWell)
        } else {
            overlapWatcher.watch(nil)
            refreshingBackdrop = false
            backdrop.cancelPendingCaptures()
        }
    }

    @objc private func handleSpaceChange() {
        spaceTransition.spaceChanged()
    }

    @objc private func handleBackdropTrigger() {
        backdrop.invalidateDirectWallpaperCache()
        backdrop.invalidateFilterCache()
        refreshBackdrop(debounceMs: 180)
    }

    @objc private func handleAppActivated() {
        backdrop.invalidateFilterCache()
        overlapWatcher.scan()
    }

    @objc private func handleScreenChange() {
        guard dropPanel != nil else { startWhenDisplayAvailable(); return }
        guard !NSScreen.screens.isEmpty else { handleSleep(); return }
        screensAsleep = false
        backdrop.invalidateDirectWallpaperCache()
        backdrop.invalidateFilterCache()
        let screen = preferences.customDisplayID != nil && !isDraggingWell ? preferredLaunchScreen() : activeScreen
        lastScreen = screen
        let target = isDraggingWell ? dropPanel.frame : relayoutPanel(animated: false, repositionPopover: true, screen: screen)
        updateVisibility()
        refreshBackdrop(debounceMs: 200, fullScreen: isDraggingWell, targetScreen: screen, targetFrame: target)
    }

    private func refreshBackdrop(
        debounceMs: UInt64,
        fullScreen: Bool = false,
        probePermission: Bool = false,
        targetScreen: NSScreen? = nil,
        targetFrame: CGRect? = nil
    ) {
        guard wellVisible, !spaceTransition.isActive else { return }
        if isSystemFileDragActive && preferences.backdropMode == .snapshotAll && backdrop.hasPermission && !probePermission {
            needsPostDragRefresh = true
            return
        }
        refreshingBackdrop = true
        overlapWatcher.watch(nil)
        backdrop.scheduleRefresh(
            for: targetScreen ?? activeScreen,
            windowFrame: targetFrame ?? dropPanel.frame,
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
                dropPanel.applyWindowLayer(.autoFloat, draggingElevated: false)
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
            globalDragEnded()
        } else if wellVisible && (backdrop.hasPermission || preferences.backdropMode == .directWallpaper) {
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
                if preferences.windowLayer == .autoFloat && !isElevatedForGlobalDrag {
                    isElevatedForGlobalDrag = true
                    dropPanel.applyWindowLayer(.autoFloat, draggingElevated: true)
                    dropPanel.orderFrontRegardless()
                }
            }
        }
        guard canTrackOverlap, !isSystemFileDragActive else { return }
        isGlobalWindowDragActive = true
        overlapWatcher.scan(duringDrag: true)
    }

    private func globalDragEnded() {
        let wasFileDrag = isSystemFileDragActive
        guard wasFileDrag || isGlobalWindowDragActive else { return }
        isGlobalWindowDragActive = false
        resetGlobalDragElevationIfNeeded()
        defer { needsPostDragRefresh = false }
        guard canTrackOverlap else { return }
        if needsPostDragRefresh {
            refreshBackdrop(debounceMs: wasFileDrag ? 220 : 110)
        } else {
            overlapWatcher.scan()
        }
    }

    private var canTrackOverlap: Bool {
        wellVisible && preferences.backdropMode == .snapshotAll && backdrop.hasPermission
            && !isDraggingWell && !refreshingBackdrop && !spaceTransition.isActive
    }

    private func updateOverlapWatcherState() {
        overlapWatcher.watch(canTrackOverlap ? dropPanel.frame : nil)
    }

    // MARK: - Layout & Rendering Sync

    private func targetWindowFrame(in screen: NSScreen) -> CGRect {
        preferences.windowFrame(displayID: screen.displayID, screenFrame: screen.frame, visibleFrame: screen.visibleFrame)
    }

    @discardableResult
    private func relayoutPanel(animated: Bool, repositionPopover: Bool = false, screen requestedScreen: NSScreen? = nil) -> CGRect {
        let screen = requestedScreen ?? activeScreen
        let animated = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let frame = targetWindowFrame(in: screen)
        let shouldReposition = repositionPopover && popover.isShown && popoverAnchorPanel.isVisible

        if shouldReposition {
            let edge = preferredPopoverEdge(for: frame, in: screen)
            isRepositioningPopover = true
            let wasAnimated = popover.animates
            popover.animates = false
            popover.close()
            isRepositioningPopover = false

            if animated {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.28
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    dropPanel.animator().setFrame(frame, display: true)
                }
            } else {
                dropPanel.setFrame(frame, display: true)
            }

            showPopover(from: dropPanel.mercuryView, preferredEdge: edge, anchorFrame: frame)
            popover.animates = wasAnimated
            return frame
        }

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.28
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                dropPanel.animator().setFrame(frame, display: true)
                if popoverAnchorPanel.isVisible {
                    popoverAnchorPanel.animator().setFrame(frame, display: false)
                }
            }
        } else {
            dropPanel.setFrame(frame, display: true)
            if popoverAnchorPanel.isVisible {
                popoverAnchorPanel.setFrame(frame, display: false)
            }
        }
        return frame
    }

    private func syncRendererSettings() {
        dropPanel.mercuryView.gravity = Float(preferences.gravity)
        dropPanel.mercuryView.ambientSpeed = Float(preferences.ambientSpeed)
    }

    // MARK: - MercuryWellInteractionDelegate

    func mercuryViewDidReceiveFiles(_ items: [DroppedFileItem]) -> Bool {
        enqueueDroppedItems(items)
    }

    func mercuryViewDidRequestSettings(from view: NSView) {
        let edge = preferredPopoverEdge(for: dropPanel.frame, in: activeScreen)
        togglePopover(from: view, preferredEdge: edge)
    }

    func mercuryViewDidBeginDragMove() {
        isDraggingWell = true
        lastDragDisplayID = activeScreen.displayID
        updateOverlapWatcherState()
        whisperHUD.hide()
        if popover.isShown { popover.performClose(nil) }
        // Grab one full-display snapshot for silky 120Hz refraction anywhere across the desktop while dragging
        refreshBackdrop(debounceMs: 0, fullScreen: true)
    }

    func mercuryViewDidMove(to origin: CGPoint) {
        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? activeScreen
        let size = dropPanel.frame.size
        let clampedX = max(screen.visibleFrame.minX, min(screen.visibleFrame.maxX - size.width, origin.x))
        let clampedY = max(screen.visibleFrame.minY, min(screen.visibleFrame.maxY - size.height, origin.y))
        dropPanel.setFrameOrigin(CGPoint(x: clampedX, y: clampedY))
        dropPanel.mercuryView.requestStaticFrame()

        if let newDisplayID = screen.displayID, newDisplayID != lastDragDisplayID {
            lastDragDisplayID = newDisplayID
            refreshBackdrop(debounceMs: 0, fullScreen: true, targetScreen: screen)
        }
    }

    func mercuryViewDidEndDragMove() {
        isDraggingWell = false
        let screen = activeScreen
        let center = CGPoint(x: dropPanel.frame.midX, y: dropPanel.frame.midY)
        preferences.corner = DropCorner.nearest(to: center, in: screen.visibleFrame)
        lastScreen = screen
        preferences.saveCustomOrigin(dropPanel.frame.origin, displayID: screen.displayID, screenFrame: screen.frame)
        // Return to crisp 2x Retina cropped snapshot once settled
        refreshBackdrop(debounceMs: 40, fullScreen: false, targetScreen: screen, targetFrame: dropPanel.frame)
    }

    func mercuryViewDragEntered() {
        isSystemFileDragActive = true
        if popover.isShown { popover.performClose(nil) }
        guard !isUploading else { return }
        // Do NOT snapshot while Finder's drag ghost is hovering over OS Drop
        whisperHUD.show(
            text: preferences.isConfigured ? "Release to drop" : "Sign in to Laravel OS first",
            meta: preferences.isConfigured ? preferences.activeDestinationLabel : "",
            tone: preferences.isConfigured ? .drag : .error,
            anchoredTo: dropPanel.frame,
            corner: preferences.corner
        )
    }

    func mercuryViewDragEnded() {
        globalDragEnded()
    }

    func mercuryViewDragExited() {
        guard !isUploading else { return }
        whisperHUD.hide()
    }

    func mercuryViewHoverChanged(_ hovered: Bool) {
        guard !isUploading, !popover.isShown else { return }
        if hovered {
            whisperHUD.show(
                text: preferences.isConfigured ? "Drop to \(preferences.activeDestinationLabel)" : "Right-click to sign in",
                meta: preferences.isConfigured ? preferences.endpointHostLabel : "",
                tone: .neutral,
                anchoredTo: dropPanel.frame,
                corner: preferences.corner
            )
        } else {
            whisperHUD.hide()
        }
    }

    // MARK: - Upload Orchestration

    private func enqueueDroppedItems(_ items: [DroppedFileItem]) -> Bool {
        guard !items.isEmpty else { return false }
        guard preferences.isConfigured else {
            dropPanel.mercuryView.triggerErrorFlash()
            settingsController.selectedTab = .destination
            let edge = preferredPopoverEdge(for: dropPanel.frame, in: activeScreen)
            showPopover(from: dropPanel.mercuryView, preferredEdge: edge)
            return false
        }
        return enqueue { try preferences.acceptDrops(items) }
    }

    private func enqueue(_ accept: () throws -> [QueuedDropJob]) -> Bool {
        do {
            guard !settingsController.installingUpdate else {
                throw DropUploadError.transportFailure("Update in progress. Drop again after relaunch.")
            }
            if preferences.authMode == .customWebhook, !settingsController.commitSigningKeyDraft() {
                throw DropUploadError.transportFailure(preferences.lastKeychainError ?? "Check your signing key.")
            }
            pendingDropQueue.append(contentsOf: try accept())
            drainNextUploadBatch()
            return true
        } catch {
            dropPanel.mercuryView.triggerErrorFlash()
            whisperHUD.show(
                text: "Drop not accepted", meta: error.localizedDescription, tone: .error,
                anchoredTo: dropPanel.frame, corner: preferences.corner, autoHideAfter: 4
            )
            return false
        }
    }

    private func drainNextUploadBatch() {
        guard !isUploading, !pendingDropQueue.isEmpty else { return }

        let batch = pendingDropQueue
        pendingDropQueue.removeAll()

        let totalCount = batch.count
        let uploadStarted = CFAbsoluteTimeGetCurrent()
        let batchHostLabel = Set(batch.map(\.hostLabel)).count == 1 ? batch[0].hostLabel : "multiple destinations"

        isUploading = true
        dropPanel.mercuryView.setUploading(true, progress: 0.08)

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
                self.whisperHUD.show(
                    text: totalCount > 1 ? "[\(idx + 1)/\(totalCount)] \(name)" : name,
                    meta: "0%",
                    tone: .uploading,
                    anchoredTo: self.dropPanel.frame,
                    corner: self.preferences.corner
                )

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
                            self.dropPanel.mercuryView.setUploading(true, progress: overall)
                            let pct = Int(round(overall * 100))
                            self.whisperHUD.show(
                                text: totalCount > 1 ? "[\(idx + 1)/\(totalCount)] \(name)" : name,
                                meta: "\(pct)%",
                                tone: .uploading,
                                anchoredTo: self.dropPanel.frame,
                                corner: self.preferences.corner
                            )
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
                var remaining: [QueuedDropJob] = []
                for queued in self.pendingDropQueue {
                    if let halted = haltedAuthFailures.first(where: { $0.endpoint == queued.endpointURL && $0.auth == queued.auth }) {
                        self.markDropFailed(jobID: queued.id, detail: halted.message)
                    } else {
                        remaining.append(queued)
                    }
                }
                self.pendingDropQueue = remaining
            }

            // Ensure even a 4ms localhost upload sweeps smoothly to 100% before firing the completion ripple
            if succeeded == totalCount {
                self.dropPanel.mercuryView.setUploading(true, progress: 1.0)
                let elapsed = CFAbsoluteTimeGetCurrent() - uploadStarted
                if elapsed < 0.36 {
                    try? await Task.sleep(nanoseconds: UInt64((0.36 - elapsed) * 1_000_000_000))
                }
            }

            guard !Task.isCancelled else { return }
            self.isUploading = false
            self.activeUploadTask = nil

            if succeeded == totalCount {
                self.dropPanel.mercuryView.triggerSuccessPulse()
                let label = totalCount == 1 ? "Sent to \(batchHostLabel)" : "Sent \(totalCount) files to \(batchHostLabel)"
                self.whisperHUD.show(
                    text: label,
                    meta: "",
                    tone: .success,
                    anchoredTo: self.dropPanel.frame,
                    corner: self.preferences.corner,
                    autoHideAfter: 2.4
                )
            } else {
                self.dropPanel.mercuryView.triggerErrorFlash()
                self.whisperHUD.show(
                    text: lastError ?? "Upload failed",
                    meta: succeeded > 0 ? "\(succeeded)/\(totalCount) sent" : "Retry in Drops",
                    tone: .error,
                    anchoredTo: self.dropPanel.frame,
                    corner: self.preferences.corner,
                    autoHideAfter: 3.4
                )
            }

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
