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
    private var isElevatedForGlobalDrag = false
    private var isUploading = false
    private var pendingDropQueue: [URL] = []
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
        setupOverlapWatcher()

        syncRendererSettings()
        refreshBackdrop(debounceMs: 80)
        settingsController.startBackgroundUpdateChecks()
    }

    func applicationWillTerminate(_ notification: Notification) {
        overlapPollTimer?.invalidate()
        if let m = dragMonitor { NSEvent.removeMonitor(m) }
        if let m = dragEndMonitor { NSEvent.removeMonitor(m) }
    }

    // MARK: - Window & UI Setup

    private func setupDropPanel() {
        let screen = NSScreen.main ?? NSScreen.screens[0]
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
            self?.relayoutPanel(animated: true)
            self?.syncRendererSettings()
            self?.refreshBackdrop(debounceMs: 120)
        }
        settingsController.onBackdropModeChanged = { [weak self] in
            self?.refreshBackdrop(debounceMs: 0, probePermission: true)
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
            self?.refreshBackdrop(debounceMs: 0, probePermission: true)
        }
        settingsController.onRetryDrop = { [weak self] record in
            guard let path = record.sourcePath else { return }
            self?.uploadFiles([URL(fileURLWithPath: path)])
        }
        settingsController.onQuit = {
            NSApp.terminate(nil)
        }

        popoverAnchorPanel = PopoverAnchorPanel()

        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentSize = NSSize(width: 356, height: 472)
        popover.contentViewController = NSHostingController(rootView: SettingsPopoverView(controller: settingsController))
    }

    private func syncMenuBarItem() {
        if preferences.showMenuBarIcon {
            guard statusItem == nil else { return }
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            if let button = item.button {
                button.image = makeStatusBarIcon()
                button.image?.isTemplate = true
                button.toolTip = "OS Drop — Mercury Well"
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
            menu.addItem(withTitle: "Refresh Backdrop", action: #selector(menuRefreshBackdrop), keyEquivalent: "r")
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
        settingsController.selectedTab = .appearance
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
        relayoutPanel(animated: true)
        refreshBackdrop(debounceMs: 120)
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
    }

    private func togglePopover(from view: NSView, preferredEdge: NSRectEdge) {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            showPopover(from: view, preferredEdge: preferredEdge)
        }
    }

    private func showPopover(from view: NSView, preferredEdge: NSRectEdge) {
        whisperHUD.hide(immediate: true)
        backdrop.refreshPermissionState()

        if view === dropPanel.mercuryView {
            popoverAnchorPanel.setFrame(dropPanel.frame, display: false)
            popoverAnchorPanel.orderFrontRegardless()
            NSApp.activate(ignoringOtherApps: true)
            if let anchorView = popoverAnchorPanel.contentView {
                popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: preferredEdge)
            } else {
                popover.show(relativeTo: view.bounds, of: view, preferredEdge: preferredEdge)
            }
            if let popWindow = popover.contentViewController?.view.window {
                popWindow.level = PopoverAnchorPanel.popoverLevel
                popWindow.makeKeyAndOrderFront(nil)
            }
        } else {
            popoverAnchorPanel.orderOut(nil)
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: view.bounds, of: view, preferredEdge: preferredEdge)
            if let popWindow = popover.contentViewController?.view.window {
                popWindow.makeKeyAndOrderFront(nil)
            }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        popoverAnchorPanel.orderOut(nil)
    }

    // MARK: - Backdrop Refresh & Workspace Observers

    private func setupBackdropCallbacks() {
        backdrop.onBackdropUpdated = { [weak self] frame in
            self?.dropPanel.mercuryView.applyBackdropFrame(frame)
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
        refreshBackdrop(debounceMs: 180)
    }

    @objc private func handleAppActivated() {
        // Only recapture on app switch when capturing windows behind widget
        if preferences.backdropMode == .snapshotAll {
            refreshBackdrop(debounceMs: 220)
        }
    }

    @objc private func handleScreenChange() {
        relayoutPanel(animated: false)
        refreshBackdrop(debounceMs: 200)
    }

    private func refreshBackdrop(
        debounceMs: UInt64,
        fullScreen: Bool = false,
        probePermission: Bool = false
    ) {
        backdrop.scheduleRefresh(
            for: activeScreen,
            windowFrame: dropPanel.frame,
            mode: preferences.backdropMode,
            fullScreen: fullScreen,
            debounceMs: debounceMs,
            probePermission: probePermission
        )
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

                // If user is moving/resizing a window (not dragging a file), refresh one-shot backdrop cleanly
                if !self.isSystemFileDragActive && self.preferences.backdropMode == .snapshotAll {
                    let now = CACurrentMediaTime()
                    if now - self.lastWindowDragCaptureTime >= 0.22 {
                        self.lastWindowDragCaptureTime = now
                        self.refreshBackdrop(debounceMs: 0)
                    }
                }
            }
        }

        dragEndMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasFileDrag = self.isSystemFileDragActive
                self.isSystemFileDragActive = false

                if self.isElevatedForGlobalDrag {
                    self.isElevatedForGlobalDrag = false
                    if self.preferences.windowLayer == .autoFloat {
                        self.dropPanel.applyWindowLayer(.autoFloat, draggingElevated: false)
                    }
                }

                // Refresh backdrop once user finishes dragging/resizing/clicking any window!
                if self.preferences.backdropMode == .snapshotAll {
                    self.refreshBackdrop(debounceMs: wasFileDrag ? 220 : 90)
                }
            }
        }
    }

    /// Watches window geometry overlapping Mercury Well (zero Screen Recording indicator!)
    /// and triggers a single one-shot snapshot whenever any window moves/opens/closes behind it.
    private func setupOverlapWatcher() {
        overlapPollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.preferences.backdropMode == .snapshotAll,
                      !self.isSystemFileDragActive,
                      !self.isUploading else { return }

                let sig = self.computeOverlappingWindowsSignature()
                if sig != self.lastOverlapSignature {
                    self.lastOverlapSignature = sig
                    self.refreshBackdrop(debounceMs: 35)
                }
            }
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
        ).insetBy(dx: -8, dy: -8)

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

    private func relayoutPanel(animated: Bool) {
        let frame = targetWindowFrame(in: activeScreen)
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
    }

    private func syncRendererSettings() {
        dropPanel.mercuryView.gravity = Float(preferences.gravity)
        dropPanel.mercuryView.ambientSpeed = Float(preferences.ambientSpeed)
    }

    // MARK: - MercuryWellInteractionDelegate

    func mercuryViewDidReceiveFiles(_ urls: [URL]) {
        uploadFiles(urls)
    }

    func mercuryViewDidRequestSettings(from view: NSView) {
        let edge: NSRectEdge = preferences.corner.isTop ? .minY : .maxY
        togglePopover(from: view, preferredEdge: edge)
    }

    func mercuryViewDidBeginDragMove() {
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
    }

    func mercuryViewDidEndDragMove(freePosition: Bool) {
        let screen = activeScreen
        let center = CGPoint(x: dropPanel.frame.midX, y: dropPanel.frame.midY)
        let nearest = DropCorner.nearest(to: center, in: screen.visibleFrame)
        preferences.corner = nearest

        if freePosition {
            preferences.customOriginX = Double(dropPanel.frame.origin.x)
            preferences.customOriginY = Double(dropPanel.frame.origin.y)
        } else {
            preferences.clearCustomOrigin()
            relayoutPanel(animated: true)
        }
        // Return to crisp 2x Retina cropped snapshot once settled
        refreshBackdrop(debounceMs: freePosition ? 40 : 310, fullScreen: false)
    }

    func mercuryViewDragEntered() {
        if popover.isShown { popover.performClose(nil) }
        // Do NOT snapshot while Finder's drag ghost is hovering over Mercury Well
        whisperHUD.show(
            text: preferences.isConfigured ? "Release to drop" : "Sign in to Laravel OS first",
            meta: preferences.isConfigured ? preferences.activeDestinationLabel : "",
            tone: preferences.isConfigured ? .drag : .error,
            anchoredTo: dropPanel.frame,
            corner: preferences.corner
        )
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

    private func uploadFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }

        if isUploading {
            pendingDropQueue.append(contentsOf: urls)
            return
        }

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
            let edge: NSRectEdge = preferences.corner.isTop ? .minY : .maxY
            showPopover(from: dropPanel.mercuryView, preferredEdge: edge)
            return
        }

        let endpoint = preferences.activeEndpointURL
        let auth: UploadAuth
        let routeHeader: String?
        let destLabel = preferences.activeDestinationLabel
        switch preferences.authMode {
        case .laravelOS:
            auth = .bearer(preferences.oauthAccessToken)
            routeHeader = preferences.selectedDestinationID
        case .customWebhook:
            auth = .hmacSecret(preferences.signingKey)
            routeHeader = preferences.route.headerValue
        }
        let hostLabel = preferences.endpointHostLabel
        let totalCount = urls.count
        let uploadStarted = CFAbsoluteTimeGetCurrent()

        isUploading = true
        dropPanel.mercuryView.setUploading(true, progress: 0.08)

        Task {
            var succeeded = 0
            var lastError: String?

            for (idx, fileURL) in urls.enumerated() {
                let name = fileURL.lastPathComponent
                let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
                let size = (attrs?[.size] as? Int64) ?? 0
                let ext = fileURL.pathExtension.isEmpty ? "file" : fileURL.pathExtension.lowercased()

                var record = DropRecord(
                    filename: name,
                    byteSize: size,
                    fileExtension: ext,
                    routeLabel: destLabel,
                    status: .uploading,
                    sourcePath: fileURL.path
                )
                preferences.addOrUpdateDrop(record)

                whisperHUD.show(
                    text: totalCount > 1 ? "[\(idx + 1)/\(totalCount)] \(name)" : name,
                    meta: "0%",
                    tone: .uploading,
                    anchoredTo: dropPanel.frame,
                    corner: preferences.corner
                )

                do {
                    let resp = try await uploader.uploadFile(
                        at: fileURL,
                        endpointRaw: endpoint,
                        auth: auth,
                        routeHeader: routeHeader
                    ) { [weak self] fileProgress in
                        Task { @MainActor [weak self] in
                            // Guard prevents late delegate callbacks from stalling the renderer after completion!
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
                    record.status = .delivered
                    record.statusDetail = "\(resp.statusCode) OK"
                    preferences.addOrUpdateDrop(record)
                } catch {
                    lastError = error.localizedDescription
                    record.status = .failed
                    record.statusDetail = error.localizedDescription
                    preferences.addOrUpdateDrop(record)
                }
            }

            // Ensure even a 4ms localhost upload sweeps smoothly to 100% before firing the completion ripple
            if succeeded == totalCount {
                dropPanel.mercuryView.setUploading(true, progress: 1.0)
                let elapsed = CFAbsoluteTimeGetCurrent() - uploadStarted
                if elapsed < 0.36 {
                    try? await Task.sleep(nanoseconds: UInt64((0.36 - elapsed) * 1_000_000_000))
                }
            }

            isUploading = false
            if succeeded == totalCount {
                dropPanel.mercuryView.triggerSuccessPulse()
                let label = totalCount == 1 ? "Sent to \(hostLabel)" : "Sent \(totalCount) files to \(hostLabel)"
                whisperHUD.show(
                    text: label,
                    meta: "200 OK",
                    tone: .success,
                    anchoredTo: dropPanel.frame,
                    corner: preferences.corner,
                    autoHideAfter: 2.4
                )
            } else {
                dropPanel.mercuryView.triggerErrorFlash()
                whisperHUD.show(
                    text: lastError ?? "Upload failed",
                    meta: succeeded > 0 ? "\(succeeded)/\(totalCount) sent" : "Retry in Drops",
                    tone: .error,
                    anchoredTo: dropPanel.frame,
                    corner: preferences.corner,
                    autoHideAfter: 3.4
                )
            }

            // Clean post-drop backdrop refresh after Finder's drag ghost has disappeared
            if preferences.backdropMode == .snapshotAll {
                refreshBackdrop(debounceMs: 260)
            }

            // Drain any files dropped while this batch was in flight
            if !pendingDropQueue.isEmpty {
                let nextBatch = pendingDropQueue
                pendingDropQueue.removeAll()
                uploadFiles(nextBatch)
            }
        }
    }
}
