import AppKit
import SwiftUI
import OSDropCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, MercuryWellInteractionDelegate {
    private let preferences = DropPreferences()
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
    private var dragEndMonitor: Any?
    private var overlapPollTimer: Timer?
    private var lastOverlapSignature: String = ""
    private var lastDragPasteboardCount: Int = NSPasteboard(name: .drag).changeCount
    private var isSystemFileDragActive = false
    private var lastWindowDragCaptureTime: CFTimeInterval = 0
    private var didLiveDragOverlap = false
    private var mouseUpSettleWorkItem: DispatchWorkItem?
    private var isElevatedForGlobalDrag = false
    private var isDraggingWell = false
    private var lastDragDisplayID: CGDirectDisplayID?
    private var isUploading = false
    private var isRepositioningPopover = false
    private var activeUploadTask: Task<Void, Never>?
    private var pendingDropQueue: [QueuedDropJob] = []
    private var hasActiveUploads: Bool { isUploading || !pendingDropQueue.isEmpty }
    private var activeScreen: NSScreen {
        dropPanel?.screen ?? NSScreen.main ?? NSScreen.screens[0]
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        setupDropPanel()
        setupWhisperHUD()
        setupPopover()
        syncMenuBarItem()
        setupBackdropCallbacks()
        setupWorkspaceObservers()
        setupGlobalDragWatcher()
        updateOverlapWatcherState()

        syncRendererSettings()
        refreshBackdrop(debounceMs: 80)
        settingsController.startBackgroundUpdateChecks()
    }

    func applicationWillTerminate(_ notification: Notification) {
        overlapPollTimer?.invalidate()
        overlapPollTimer = nil
        mouseUpSettleWorkItem?.cancel()
        mouseUpSettleWorkItem = nil
        if let m = dragMonitor { NSEvent.removeMonitor(m) }
        if let m = dragEndMonitor { NSEvent.removeMonitor(m) }
        activeUploadTask?.cancel()
        activeUploadTask = nil
        settingsController.stopBackgroundTasks()
        for job in pendingDropQueue {
            if let dir = job.ownsTemporaryDirectory {
                try? FileManager.default.removeItem(at: dir)
            }
        }
        pendingDropQueue.removeAll()
        preferences.markInFlightDropsInterrupted(reason: "Interrupted when OS Drop quit")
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
        return NSScreen.main ?? NSScreen.screens[0]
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
            self.refreshBackdrop(debounceMs: 120, targetFrame: target)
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
        settingsController.onRetryDrop = { [weak self] record in
            self?.retryDrop(record)
        }
        settingsController.hasActiveUploads = { [weak self] in
            self?.hasActiveUploads ?? false
        }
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
            NSApp.activate(ignoringOtherApps: true)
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
            NSApp.activate(ignoringOtherApps: true)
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
        guard !isRepositioningPopover else { return }
        popoverAnchorPanel.orderOut(nil)
    }

    // MARK: - Backdrop Refresh & Workspace Observers

    private func setupBackdropCallbacks() {
        backdrop.isTextureBusy = { [weak self] tex in
            self?.dropPanel.mercuryView.isTextureInUse(tex) ?? false
        }
        backdrop.onBackdropUpdated = { [weak self] frame in
            guard let self else { return }
            self.dropPanel.mercuryView.applyBackdropFrame(frame)
            self.updateOverlapWatcherState()
        }
    }

    private func setupWorkspaceObservers() {
        let wsnc = NSWorkspace.shared.notificationCenter
        wsnc.addObserver(self, selector: #selector(handleBackdropTrigger), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(handleBackdropTrigger), name: NSWorkspace.didWakeNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(handleAppActivated), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(handleAppActivated), name: NSWorkspace.didHideApplicationNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(handleAppActivated), name: NSWorkspace.didUnhideApplicationNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(handleAppActivated), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(handleAppActivated), name: NSWorkspace.didTerminateApplicationNotification, object: nil)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(handleBackdropTrigger), name: Notification.Name("com.apple.desktop.ready"), object: nil)
        dnc.addObserver(self, selector: #selector(handleBackdropTrigger), name: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil)
    }

    @objc private func handleBackdropTrigger() {
        backdrop.invalidateDirectWallpaperCache()
        backdrop.invalidateFilterCache()
        refreshBackdrop(debounceMs: 180)
    }

    @objc private func handleAppActivated() {
        backdrop.invalidateFilterCache()
        // Only recapture on app switch when capturing windows behind widget
        if preferences.backdropMode == .snapshotAll && backdrop.hasPermission && !isDraggingWell {
            let sig = computeOverlappingWindowsSignature()
            if sig != lastOverlapSignature {
                lastOverlapSignature = sig
                refreshBackdrop(debounceMs: 120)
            }
        }
    }

    @objc private func handleScreenChange() {
        backdrop.invalidateDirectWallpaperCache()
        backdrop.invalidateFilterCache()
        let target = relayoutPanel(animated: false)
        refreshBackdrop(debounceMs: 200, targetFrame: target)
    }

    private func refreshBackdrop(
        debounceMs: UInt64,
        fullScreen: Bool = false,
        probePermission: Bool = false,
        targetScreen: NSScreen? = nil,
        targetFrame: CGRect? = nil
    ) {
        mouseUpSettleWorkItem?.cancel()
        mouseUpSettleWorkItem = nil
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

    // MARK: - Global Window-Move Backdrop Sync & Auto-Float File Drag Watcher

    private func setupGlobalDragWatcher() {
        dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let dragPB = NSPasteboard(name: .drag)
                if dragPB.changeCount != self.lastDragPasteboardCount {
                    self.lastDragPasteboardCount = dragPB.changeCount
                    let hasFiles = dragPB.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
                    if hasFiles {
                        self.isSystemFileDragActive = true
                        if self.preferences.windowLayer == .autoFloat && !self.isElevatedForGlobalDrag {
                            self.isElevatedForGlobalDrag = true
                            self.dropPanel.applyWindowLayer(.autoFloat, draggingElevated: true)
                            self.dropPanel.orderFrontRegardless()
                        }
                    }
                    return
                }

                // Stream high-rate live backdrop frames while a window moves near/behind OS Drop.
                if !self.isSystemFileDragActive
                    && !self.isDraggingWell
                    && self.preferences.backdropMode == .snapshotAll
                    && self.backdrop.hasPermission {
                    let now = CACurrentMediaTime()
                    // Poll window list slower (20Hz) while no window is near the well; shift to ~80Hz once overlapping.
                    let checkInterval: CFTimeInterval = self.lastOverlapSignature.isEmpty ? 0.05 : 0.012
                    if now - self.lastWindowDragCaptureTime >= checkInterval {
                        self.lastWindowDragCaptureTime = now
                        let sig = self.computeOverlappingWindowsSignature()
                        if sig != self.lastOverlapSignature {
                            self.lastOverlapSignature = sig
                            self.didLiveDragOverlap = true
                            self.mouseUpSettleWorkItem?.cancel()
                            self.mouseUpSettleWorkItem = nil
                            self.backdrop.requestLiveUpdate(
                                for: self.activeScreen,
                                windowFrame: self.dropPanel.frame,
                                mode: self.preferences.backdropMode
                            )
                        }
                    }
                }
            }
        }

        dragEndMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasFileDrag = self.isSystemFileDragActive
                let hadLiveDragOverlap = self.didLiveDragOverlap
                self.didLiveDragOverlap = false
                self.resetGlobalDragElevationIfNeeded()

                // Capture a crisp resting frame only when a file drag ended, a live overlap drag occurred,
                // or overlapping window geometry actually changed (never on unrelated clicks).
                if !self.isDraggingWell
                    && self.preferences.backdropMode == .snapshotAll
                    && self.backdrop.hasPermission {
                    let sig = self.computeOverlappingWindowsSignature()
                    if wasFileDrag || hadLiveDragOverlap || sig != self.lastOverlapSignature {
                        self.lastOverlapSignature = sig
                        if wasFileDrag {
                            self.refreshBackdrop(debounceMs: 220)
                        } else {
                            self.backdrop.requestLiveUpdate(
                                for: self.activeScreen,
                                windowFrame: self.dropPanel.frame,
                                mode: self.preferences.backdropMode
                            )
                            self.mouseUpSettleWorkItem?.cancel()
                            let settle = DispatchWorkItem { [weak self] in
                                guard let self,
                                      !self.isDraggingWell,
                                      self.preferences.backdropMode == .snapshotAll,
                                      self.backdrop.hasPermission else { return }
                                self.mouseUpSettleWorkItem = nil
                                self.backdrop.requestLiveUpdate(
                                    for: self.activeScreen,
                                    windowFrame: self.dropPanel.frame,
                                    mode: self.preferences.backdropMode
                                )
                            }
                            self.mouseUpSettleWorkItem = settle
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.11, execute: settle)
                        }
                    }
                }
            }
        }
    }

    /// Watches window geometry overlapping OS Drop only while Screen-blend capture is active and permitted.
    /// Suspends the timer completely when permission is denied, another mode is active, or dragging the well.
    private func updateOverlapWatcherState() {
        let shouldPoll = preferences.backdropMode == .snapshotAll
            && backdrop.hasPermission
            && !isDraggingWell

        if shouldPoll {
            guard overlapPollTimer == nil else { return }
            let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.preferences.backdropMode == .snapshotAll,
                          self.backdrop.hasPermission,
                          !self.isDraggingWell,
                          !self.isSystemFileDragActive,
                          !self.isUploading else { return }

                    let sig = self.computeOverlappingWindowsSignature()
                    if sig != self.lastOverlapSignature {
                        self.lastOverlapSignature = sig
                        self.backdrop.requestLiveUpdate(
                            for: self.activeScreen,
                            windowFrame: self.dropPanel.frame,
                            mode: self.preferences.backdropMode
                        )
                    }
                }
            }
            timer.tolerance = 0.2
            overlapPollTimer = timer
        } else if let existing = overlapPollTimer {
            existing.invalidate()
            overlapPollTimer = nil
        }
    }

    private func computeOverlappingWindowsSignature() -> String {
        guard let primaryHeight = NSScreen.screens.first?.frame.height else { return "" }
        let wf = dropPanel.frame
        let wellQuartz = CGRect(
            x: wf.minX,
            y: primaryHeight - wf.maxY,
            width: wf.width,
            height: wf.height
        ).insetBy(dx: -36, dy: -36)

        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return ""
        }

        let ownPID = Int(ProcessInfo.processInfo.processIdentifier)
        let draggingLayer = Int(CGWindowLevelForKey(.draggingWindow))
        var parts: [String] = []
        parts.reserveCapacity(8)

        for info in list {
            let pid = (info[kCGWindowOwnerPID as String] as? Int) ?? 0
            if pid == ownPID { continue }
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            if layer >= draggingLayer || layer < 0 { continue }
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            if alpha <= 0.01 { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.intersects(wellQuartz) else { continue }
            let wid = (info[kCGWindowNumber as String] as? Int) ?? 0
            parts.append("\(wid):\(Int(bounds.minX)),\(Int(bounds.minY)),\(Int(bounds.width)),\(Int(bounds.height))")
        }
        return parts.joined(separator: "|")
    }

    // MARK: - Layout & Rendering Sync

    private func targetWindowFrame(in screen: NSScreen) -> CGRect {
        let size = CGFloat(preferences.widgetSize)
        if let cx = preferences.customOriginX, let cy = preferences.customOriginY {
            let vis = screen.visibleFrame
            let clampedX = max(vis.minX, min(vis.maxX - size, CGFloat(cx)))
            let clampedY = max(vis.minY, min(vis.maxY - size, CGFloat(cy)))
            return CGRect(x: round(clampedX), y: round(clampedY), width: round(size), height: round(size))
        }
        return preferences.corner.windowFrame(size: size, inset: CGFloat(preferences.cornerInset), in: screen.visibleFrame)
    }

    @discardableResult
    private func relayoutPanel(animated: Bool, repositionPopover: Bool = false) -> CGRect {
        let screen = activeScreen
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
        resetGlobalDragElevationIfNeeded()
        return enqueueDroppedItems(items)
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
        preferences.customOriginX = Double(dropPanel.frame.origin.x)
        preferences.customOriginY = Double(dropPanel.frame.origin.y)
        preferences.customDisplayID = screen.displayID
        updateOverlapWatcherState()
        // Return to crisp 2x Retina cropped snapshot once settled
        refreshBackdrop(debounceMs: 40, fullScreen: false, targetScreen: screen, targetFrame: dropPanel.frame)
    }

    func mercuryViewDragEntered() {
        if popover.isShown { popover.performClose(nil) }
        // Do NOT snapshot while Finder's drag ghost is hovering over OS Drop
        whisperHUD.show(
            text: preferences.isConfigured ? "Release to drop" : "Sign in to Laravel OS first",
            meta: preferences.isConfigured ? preferences.activeDestinationLabel : "",
            tone: preferences.isConfigured ? .drag : .error,
            anchoredTo: dropPanel.frame,
            corner: preferences.corner
        )
    }

    func mercuryViewDragExited() {
        resetGlobalDragElevationIfNeeded()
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
            whisperHUD.show(
                text: "Not signed in",
                meta: "Opening Settings",
                tone: .error,
                anchoredTo: dropPanel.frame,
                corner: preferences.corner,
                autoHideAfter: 2.5
            )
            let edge = preferredPopoverEdge(for: dropPanel.frame, in: activeScreen)
            showPopover(from: dropPanel.mercuryView, preferredEdge: edge)
            return false
        }

        var jobs: [QueuedDropJob] = []
        jobs.reserveCapacity(items.count)
        for item in items {
            if let job = preferences.makeQueuedDropJob(
                for: item.url,
                displayFilename: item.displayFilename,
                ownsTemporaryDirectory: item.ownsTemporaryDirectory
            ) {
                jobs.append(job)
                persistInitialDropRecord(for: job)
            }
        }
        guard !jobs.isEmpty else { return false }

        pendingDropQueue.append(contentsOf: jobs)
        if !isUploading {
            drainNextUploadBatch()
        }
        return true
    }

    private func retryDrop(_ record: DropRecord) {
        let (job, error) = preferences.makeRetryJob(for: record)
        guard let job else {
            var updated = record
            updated.statusDetail = error ?? "Cannot retry drop"
            preferences.addOrUpdateDrop(updated)
            whisperHUD.show(
                text: "Cannot retry",
                meta: error ?? "",
                tone: .error,
                anchoredTo: dropPanel.frame,
                corner: preferences.corner,
                autoHideAfter: 3.0
            )
            return
        }

        // Reuse the existing history record ID if present by replacing its status to uploading.
        var fresh = DropRecord(
            id: job.id,
            filename: job.displayFilename,
            byteSize: record.byteSize,
            fileExtension: record.fileExtension,
            routeLabel: job.destinationLabel,
            status: .uploading,
            sourcePath: job.sourceURL.path,
            endpointURL: job.endpointURL,
            routeHeader: job.routeHeader,
            authMode: job.authMode
        )
        fresh.statusDetail = nil
        preferences.addOrUpdateDrop(fresh)

        pendingDropQueue.append(job)
        if !isUploading {
            drainNextUploadBatch()
        }
    }

    private func persistInitialDropRecord(for job: QueuedDropJob) {
        let attrs = try? FileManager.default.attributesOfItem(atPath: job.sourceURL.path)
        let size = (attrs?[.size] as? Int64) ?? 0
        let rawExt = URL(fileURLWithPath: job.displayFilename).pathExtension
        let ext = rawExt.isEmpty ? "file" : rawExt.lowercased()

        let record = DropRecord(
            id: job.id,
            filename: job.displayFilename,
            byteSize: size,
            fileExtension: ext,
            routeLabel: job.destinationLabel,
            status: .uploading,
            // Owned temp image dirs are cleaned up after transfer, so don't store a stale retry path.
            sourcePath: job.ownsTemporaryDirectory == nil ? job.sourceURL.path : nil,
            endpointURL: job.endpointURL,
            routeHeader: job.routeHeader,
            authMode: job.authMode
        )
        preferences.addOrUpdateDrop(record)
    }

    private func drainNextUploadBatch() {
        guard !isUploading, !pendingDropQueue.isEmpty else { return }

        let batch = pendingDropQueue
        pendingDropQueue.removeAll()

        let totalCount = batch.count
        let uploadStarted = CFAbsoluteTimeGetCurrent()
        let batchHostLabel = batch.first?.hostLabel ?? preferences.endpointHostLabel

        isUploading = true
        dropPanel.mercuryView.setUploading(true, progress: 0.08)

        activeUploadTask = Task { [weak self] in
            guard let self else { return }
            var succeeded = 0
            var lastError: String?
            var haltedAuthFailures: [(endpoint: String, auth: UploadAuth, message: String)] = []

            for (idx, job) in batch.enumerated() {
                defer {
                    if let tempDir = job.ownsTemporaryDirectory {
                        try? FileManager.default.removeItem(at: tempDir)
                    }
                }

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
                        routeHeader: job.routeHeader
                    ) { [weak self] fileProgress in
                        Task { @MainActor [weak self] in
                            guard let self, self.isUploading else { return }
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
                    switch uploadError {
                    case .unauthorized, .insufficientScope:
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
                        if let dir = queued.ownsTemporaryDirectory {
                            try? FileManager.default.removeItem(at: dir)
                        }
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

            // Clean post-drop backdrop refresh after Finder's drag ghost has disappeared
            if self.preferences.backdropMode == .snapshotAll && self.backdrop.hasPermission {
                self.refreshBackdrop(debounceMs: 260)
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
