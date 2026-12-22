import AppKit
import SwiftUI
import OSDropCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate, MercuryWellInteractionDelegate {
    private struct PendingDrop {
        let batchID: UUID
        let job: QueuedDropJob
        let displayID: CGDirectDisplayID
        let isRetry: Bool
    }

    private enum FileDrag: Equatable {
        case inactive
        case tracking
        case watching(CGDirectDisplayID, choosingDestination: Bool)
        case overWell(CGDirectDisplayID)
    }

    private struct Rejection {
        let job: QueuedDropJob
        let message: String
        let entireConnection: Bool

        func blocks(_ other: QueuedDropJob) -> Bool {
            guard job.auth == other.auth, let id = job.destinationID else { return false }
            if entireConnection { return id.connectionID == other.destinationID?.connectionID }
            return id == other.destinationID && job.endpointURL == other.endpointURL
        }
    }

    private weak var activePicker: DestinationPicker?
    var chooseDestination: @MainActor (DestinationPicker) -> DropDestinationID? = { $0.choose() }
    private var welcomeWindow: WelcomeWindow?
    private let preferences: DropPreferences
    private let uploader: DropUploader
    private let pasteboard: NSPasteboard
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
    private var screensAsleep = false
    private var lastDragPasteboardCount: Int = NSPasteboard(name: .drag).changeCount
    private var fileDrag = FileDrag.inactive
    private var dragReleaseCheck: Task<Void, Never>?
    private var isSystemFileDragActive: Bool { fileDrag != .inactive }
    private var isUploading = false
    private var activeJobID: UUID?
    private var isRepositioningPopover = false
    private var activeUploadTask: Task<Void, Never>?
    private var pendingDropQueue: [PendingDrop] = []
    private var hasActiveUploads: Bool { isUploading || !pendingDropQueue.isEmpty }

    override convenience init() {
        let preferences = DropPreferences(
            historyDirectory: URL.applicationSupportDirectory.appendingPathComponent("com.aarondfrancis.osdrop", isDirectory: true),
            deferMigration: AppUpdater.installingProcessID(for: Bundle.main.bundleURL) != nil
        )
        self.init(preferences: preferences) { id, screen in
            DisplayWell(displayID: id, screen: screen, preferences: preferences)
        }
    }

    init(
        preferences: DropPreferences,
        uploader: DropUploader = DropUploader(),
        pasteboard: NSPasteboard = .general,
        makeWell: @escaping @MainActor (CGDirectDisplayID, NSScreen) -> DisplayWell
    ) {
        self.preferences = preferences
        self.uploader = uploader
        self.pasteboard = pasteboard
        self.makeWell = makeWell
        super.init()
        setupSpaceTransition()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.mainMenu = Self.makeMainMenu()

        NotificationCenter.default.addObserver(
            self, selector: #selector(handleScreenChange), name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        startWhenDisplayAvailable()
    }

    /// This accessory app has no main menu nib. AppKit still needs Edit key
    /// equivalents to route commands to the popover's active field editor.
    static func makeMainMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "Dropmunk", action: nil, keyEquivalent: "").submenu = NSMenu(title: "Dropmunk")
        let edit = NSMenu(title: "Edit")
        menu.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
            .keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        return menu
    }

    private func startWhenDisplayAvailable() {
        guard popover == nil, !NSScreen.screens.isEmpty else { return }
        setupPopover()
        syncMenuBarItem()
        setupWorkspaceObservers()
        setupInputMonitors()
        reconcileDisplays(NSScreen.screens)
        settingsController.startBackgroundUpdateChecks()
        if WelcomeWindow.takeLaunchHint(for: preferences) { showWelcome() }
    }

    private func showWelcome() {
        let window = WelcomeWindow { [weak self] choice in
            guard let self, let well = self.menuWell else { return }
            self.settingsController.selectedTab = .destination
            self.settingsController.setupRequest = choice
            self.showPopover(from: well.view, preferredEdge: self.preferredPopoverEdge(
                for: well.panel.frame, in: well.screen
            ))
        }
        window.delegate = self
        welcomeWindow = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === welcomeWindow { welcomeWindow = nil }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if settingsController.deferQuitDuringInstall(reply: { sender.reply(toApplicationShouldTerminate: $0) }) {
            return .terminateLater
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        activePicker?.cancel()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        spaceTransition.cancel()
        dragReleaseCheck?.cancel()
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
        activePicker?.cancel()
        dismissQuickActions()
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
                well.panel.applyWindowLayer(preferences.windowLayer, draggingFiles: isSystemFileDragActive)
                well.panel.orderFrontRegardless()
            } else {
                if well.isDragging {
                    well.move(to: well.panel.frame.origin)
                } else {
                    relayoutPanel(well, animated: false, repositionPopover: true)
                }
            }
        }
        if isUploading, uploadWell == nil {
            uploadWell = wells.first
            uploadWell?.view.setUploading(true, progress: uploadProgress, resuming: true)
        }
        syncRendererSettings()
        updateVisibility()
    }

    private func setupPopover() {
        settingsController.onLayoutChanged = { [weak self] in
            guard let self else { return }
            for well in self.wells where !well.isDragging {
                self.relayoutPanel(well, animated: true)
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
            self?.refreshBackdrops()
        }
        settingsController.onRetryWallpaper = { [weak self] well in
            self?.refreshBackdrop(for: well)
        }
        settingsController.onWindowLayerChanged = { [weak self] in
            self?.applyWindowLayers()
        }
        settingsController.onMenuBarVisibilityChanged = { [weak self] in
            self?.syncMenuBarItem()
        }
        settingsController.onRetryDrop = { [weak self] record, confirmation in
            guard let self, let well = self.popoverWell ?? self.wells.first else { return }
            _ = self.enqueue(from: well, isRetry: true) {
                [try self.preferences.acceptRetry(record, confirming: confirmation)]
            }
        }
        settingsController.hasActiveUploads = { [weak self] in
            self?.hasActiveUploads ?? false
        }
        settingsController.currentUpload = { [weak self] in self?.activeUploadTask }
        settingsController.onQuit = {
            NSApp.terminate(nil)
        }

        popover = NSPopover()
        popoverAnchorPanel = PopoverAnchorPanel(popover: popover)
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
                button.image = DropmunkBrand.menuBarImage()
                button.toolTip = "Dropmunk"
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
            menu.addItem(.separator())

            let choices = settingsController.destinationChoices
            if choices.count > 1 || choices.first?.isDefault == false {
                let destinations = NSMenu()
                for choice in choices {
                    let item = destinations.addItem(
                        withTitle: choice.title, action: #selector(menuSelectDestination(_:)), keyEquivalent: ""
                    )
                    item.target = self
                    item.representedObject = choice.id
                    item.state = choice.isDefault ? .on : .off
                }
                menu.addItem(withTitle: "Default Destination", action: nil, keyEquivalent: "").submenu = destinations
            }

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
            menu.addItem(withTitle: "Quit Dropmunk", action: #selector(menuQuit), keyEquivalent: "q")
            statusItem?.menu = menu
            statusItem?.button?.performClick(nil)
            statusItem?.menu = nil
        } else {
            togglePopover(from: sender, preferredEdge: .minY)
        }
    }

    @objc private func menuSelectDestination(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? DropDestinationID else { return }
        do { try preferences.setDefaultDestination(id) }
        catch {
            settingsController.signInError = error.localizedDescription
            settingsController.selectedTab = .destination
            menuOpenSettings()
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

    @objc private func menuSelectCorner(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let corner = DropCorner(rawValue: raw),
              let well = menuWell else { return }
        preferences.selectCorner(corner, displayID: well.displayID)
        moveToCorner(well)
    }

    private func moveToCorner(_ well: DisplayWell) {
        relayoutPanel(well, animated: true, repositionPopover: true)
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
        dismissQuickActions()
        guard let well = well(for: view) ?? menuWell else { return }
        welcomeWindow?.close()
        if popoverWell !== well {
            if popover.isShown { popover.close() }
            popoverWell = well
            popover.contentViewController = NSHostingController(rootView: SettingsPopoverView(
                controller: settingsController, well: well
            ))
        }
        well.hud.hide(immediate: true)
        settingsController.refreshSystemStatuses()

        if view === well.view {
            let anchor = well.view.restingFrame(for: anchorFrame ?? well.panel.frame)
            popoverAnchorPanel.setFrame(anchor, display: false)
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

    /// Tints `NSPopoverFrame` (including the top/bottom arrow triangle) with the popover's
    /// exact surface color so there is no lighter vibrancy seam at the arrow base.
    private func applyPopoverSurfaceColor(to window: NSWindow) {
        guard let contentView = window.contentView,
              let frameView = contentView.superview else { return }

        let surfaceColor = NSColor(PopoverTheme.surface).cgColor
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
        settingsController.selectedDropID = nil
        if settingsController.selectedTab == .appearance {
            preferences.dismissBlendMigrationNotice()
        }
        popoverAnchorPanel.orderOut(nil)
    }

    // MARK: - Backdrop Refresh & Workspace Observers

    private func setupSpaceTransition() {
        spaceTransition.onBegin = { [weak self] in
            self?.dismissQuickActions()
            self?.wells.forEach {
                $0.hud.hideHint(immediate: true)
                $0.showGlass()
            }
        }
        spaceTransition.onSettle = { [weak self] in
            guard let self else { return }
            self.refreshBackdrops()
            if case .watching(let id, let choosing) = self.fileDrag,
               let well = self.wells.first(where: { $0.displayID == id }) {
                self.showDestinationHint(at: well, choosingDestination: choosing)
            }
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
        activePicker?.cancel()
        dismissQuickActions()
        screensAsleep = true
        spaceTransition.cancel()
        globalDragEnded()
        updateVisibility()
    }

    @objc private func handleWake() {
        screensAsleep = false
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
                refreshBackdrop(for: well, delay: .milliseconds(80))
                // Auto-float can uncover the well after the first drag event.
                if case .watching(well.displayID, let choosing) = fileDrag {
                    showDestinationHint(at: well, choosingDestination: choosing)
                }
            } else {
                well.hud.hideHint(immediate: true)
                well.showGlass()
            }
        }
    }

    @objc func handleSpaceChange() {
        activePicker?.cancel()
        spaceTransition.spaceChanged()
    }

    @objc private func handleBackdropTrigger() {
        refreshBackdrops(delay: .milliseconds(180))
    }

    @objc private func handleScreenChange() {
        guard popover != nil else { startWhenDisplayAvailable(); return }
        reconcileDisplays(NSScreen.screens)
    }

    func refreshBackdrops(delay: Duration = .zero) {
        for well in wells { refreshBackdrop(for: well, delay: delay) }
    }

    func refreshBackdrop(for well: DisplayWell, delay: Duration = .zero) {
        let enabled = preferences.backdropMode == .wallpaper && !screensAsleep && !spaceTransition.isActive
        well.refreshWallpaper(enabled: enabled, delay: delay)
    }

    func applyWindowLayers() {
        let mode = preferences.windowLayer
        let floating = mode.floats(draggingFiles: isSystemFileDragActive)
        for well in wells {
            if floating { well.showGlass() }
            well.panel.applyWindowLayer(mode, draggingFiles: isSystemFileDragActive)
            if !floating { refreshBackdrop(for: well) }
        }
    }

    // MARK: - Space Gestures & Auto-Float File Drags

    private func setupInputMonitors() {
        dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) { [weak self] event in
            MainActor.assumeIsolated { self?.globalDragMoved(choosingDestination: event.modifierFlags.contains(.option)) }
        }
        // Global monitors skip events delivered to this app. Also clear a cancelled
        // session on the next press if its source swallowed the release.
        let events: NSEvent.EventTypeMask = [
            .leftMouseUp, .leftMouseDown, .rightMouseDown, .otherMouseDown, .gesture, .swipe
        ]
        inputMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] event in
            MainActor.assumeIsolated { self?.handleInput(event, global: true) }
        }
        localInputMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            MainActor.assumeIsolated { self?.handleInput(event, global: false) }
            return event
        }
    }

    private func dismissQuickActions(except target: NSWindow? = nil) {
        for well in wells {
            if let panel = well.hud.quickActions, panel !== target {
                well.hud.hide(immediate: true)
            }
        }
    }

    private func handleInput(_ event: NSEvent, global: Bool) {
        if event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown {
            dismissQuickActions(except: !global && event.type == .leftMouseDown ? event.window : nil)
        }
        // A transient popover on a nonactivating anchor can survive a click in
        // another app. Close on the press without swallowing the original event.
        if popover?.isShown == true, let window = popover.contentViewController?.view.window,
           Self.shouldDismissSettings(on: event, global: global, window: window, statusWindow: statusItem?.button?.window) {
            popover.close()
        }

        switch event.type {
        case .leftMouseDown, .leftMouseUp:
            if event.type == .leftMouseDown { wells.forEach { $0.hud.hideHover() } }
            globalDragEnded()
        case .gesture, .swipe:
            if preferences.backdropMode == .wallpaper, wells.contains(where: { $0.isVisible }) {
                spaceTransition.observe(event)
            }
        default: break
        }
    }

    static func shouldDismissSettings(
        on event: NSEvent, global: Bool, window: NSWindow, statusWindow: NSWindow?
    ) -> Bool {
        guard event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown,
              window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        if global { return true }
        guard let target = event.window else { return true }

        // Let the existing toggle actions close or move the popover themselves.
        if target === statusWindow && event.type == .leftMouseDown { return false }
        if target is DropPanel && (event.type == .rightMouseDown ||
            (event.type == .leftMouseDown && event.modifierFlags.contains(.control))) { return false }

        var owner: NSWindow? = target
        while let current = owner {
            if current === window || current.level == .popUpMenu { return false }
            owner = current.sheetParent ?? current.parent
        }
        return true
    }

    private func globalDragMoved(choosingDestination: Bool) {
        guard !screensAsleep, activePicker == nil else { return }
        if !isSystemFileDragActive {
            let board = NSPasteboard(name: .drag)
            guard board.changeCount != lastDragPasteboardCount else { return }
            lastDragPasteboardCount = board.changeCount
            guard board.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
                || board.availableType(from: [.png, .tiff]) != nil else { return }
        }
        trackFileDrag(at: NSEvent.mouseLocation, choosingDestination: choosingDestination)
    }

    func trackFileDrag(at point: CGPoint, choosingDestination: Bool = false) {
        beginFileDrag()
        var active: DisplayWell?
        for well in wells {
            let onDisplay = well.screen.frame.contains(point)
            well.view.watchFile(at: onDisplay ? point : nil)
            if onDisplay { active = well }
        }

        // AppKit owns the release cue over the target. Elsewhere only update
        // the pills when crossing displays or changing the Option modifier.
        if let active, fileDrag == .overWell(active.displayID) { return }
        // Resume the preview on the next movement after upload feedback clears.
        if active?.hud.current?.kind.isHint == false { active = nil }
        let next = active.map {
            FileDrag.watching($0.displayID, choosingDestination: choosingDestination)
        } ?? .tracking
        guard next != fileDrag else { return }
        fileDrag = next
        for well in wells where well !== active { well.hud.hideHint() }
        if let active { showDestinationHint(at: active, choosingDestination: choosingDestination) }
    }

    private func beginFileDrag() {
        guard !isSystemFileDragActive else { return }
        dismissQuickActions()
        fileDrag = .tracking
        // A drag source can swallow mouse-up. End the whole session in that
        // case so a stale hint or floating well can't return on a new Space.
        dragReleaseCheck = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.checkForMissedRelease(pressedMouseButtons: NSEvent.pressedMouseButtons)
            }
        }
        wells.forEach { $0.hud.hideHover() }
        if preferences.windowLayer == .autoFloat {
            applyWindowLayers()
            wells.forEach { $0.panel.orderFrontRegardless() }
        }
    }

    func checkForMissedRelease(pressedMouseButtons: Int) {
        if pressedMouseButtons & 1 == 0 { globalDragEnded() }
    }

    private func globalDragEnded() {
        guard isSystemFileDragActive else { return }
        fileDrag = .inactive
        dragReleaseCheck?.cancel()
        dragReleaseCheck = nil
        lastDragPasteboardCount = NSPasteboard(name: .drag).changeCount
        for well in wells {
            well.view.finishFileDrag()
            well.hud.hideHint()
        }
        if preferences.windowLayer == .autoFloat { applyWindowLayers() }
    }

    // MARK: - Layout & Rendering Sync

    private func relayoutPanel(_ well: DisplayWell, animated: Bool, repositionPopover: Bool = false) {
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

        well.showGlass()
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let layoutID = UUID()
            well.layoutID = layoutID
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.28
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                well.panel.animator().setFrame(frame, display: true)
                if anchored && !reopen {
                    popoverAnchorPanel.animator().setFrame(well.view.restingFrame(for: frame), display: false)
                }
            } completionHandler: { [weak self, weak well] in
                Task { @MainActor in
                    guard let well, well.layoutID == layoutID else { return }
                    well.layoutID = nil
                    well.view.requestStaticFrame()
                    self?.refreshBackdrop(for: well)
                }
            }
        } else {
            well.layoutID = nil
            well.panel.setFrame(frame, display: true)
            well.view.requestStaticFrame()
            if anchored && !reopen {
                popoverAnchorPanel.setFrame(well.view.restingFrame(for: frame), display: false)
            }
            refreshBackdrop(for: well)
        }
        if reopen {
            showPopover(from: well.view, preferredEdge: preferredPopoverEdge(for: frame, in: screen), anchorFrame: frame)
            popover.animates = wasAnimated
        }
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
        well.showGlass()
        well.hud.hide()
        if popover?.isShown == true { popover.performClose(nil) }
    }

    func mercuryView(_ view: MercuryWellView, didMoveTo origin: CGPoint) {
        well(for: view)?.move(to: origin)
    }

    func mercuryViewDidEndDragMove(_ view: MercuryWellView) {
        guard let well = well(for: view) else { return }
        well.isDragging = false
        preferences.saveCustomOrigin(well.panel.frame.origin, displayID: well.displayID, screenFrame: well.screen.frame)
        refreshBackdrop(for: well)
    }

    private var readyDefault: DropDestination? {
        guard let target = preferences.defaultDestination, settingsController.isReady(target) else { return nil }
        return target
    }

    private var hasReadyDestination: Bool {
        preferences.destinations.contains(where: settingsController.isReady)
    }

    private func hasAlternative(to target: DropDestination) -> Bool {
        preferences.destinations.contains { $0.id != target.id && settingsController.isReady($0) }
    }

    func mercuryViewDragEntered(_ view: MercuryWellView, choosingDestination: Bool = false) {
        guard let well = well(for: view) else { return }
        beginFileDrag()
        fileDrag = .overWell(well.displayID)
        for other in wells where other !== well { other.hud.hideHint() }
        if popover?.isShown == true { popover.performClose(nil) }
        guard uploadWell !== well else { return }
        if !choosingDestination, let target = readyDefault {
            well.showHUD(
                "Release to drop", meta: target.name,
                kind: .drag(allowed: true, showsShortcut: hasAlternative(to: target))
            )
        } else if hasReadyDestination {
            well.showHUD("Release to choose a destination", kind: .drag(allowed: true))
        } else {
            well.showHUD("Set up a destination first", kind: .drag(allowed: false))
        }
    }

    func mercuryViewDragEnded(_ view: MercuryWellView) {
        globalDragEnded()
    }

    func mercuryViewDragExited(_ view: MercuryWellView) {
        guard let well = well(for: view), fileDrag == .overWell(well.displayID) else { return }
        fileDrag = .tracking
        well.hud.hideHint()
    }

    func mercuryView(_ view: MercuryWellView, hoverChanged hovered: Bool) {
        guard let well = well(for: view) else { return }
        guard hovered else { return well.hud.hideHover() }
        guard !isSystemFileDragActive else { return }
        showDestinationHint(at: well, choosingDestination: false)
    }

    private func showDestinationHint(at well: DisplayWell, choosingDestination: Bool) {
        guard activePicker == nil, well.isVisible, !well.isDragging, !spaceTransition.isActive,
              uploadWell !== well, popover?.isShown != true else { return }
        func kind(showsShortcut: Bool) -> WhisperKind {
            isSystemFileDragActive ? .watching(showsShortcut: showsShortcut) : .hover(showsShortcut: showsShortcut)
        }
        if !choosingDestination, let target = readyDefault {
            well.showHUD("Drop to \(target.name)", kind: kind(showsShortcut: hasAlternative(to: target)))
        } else if hasReadyDestination {
            well.showHUD("Drop to choose a destination", kind: kind(showsShortcut: false))
        } else if isSystemFileDragActive {
            well.hud.hideHint()
        } else {
            well.showHUD("Right-click to set up a destination", kind: .hover(showsShortcut: false))
        }
    }

    // MARK: - Upload Orchestration

    private func pickDestination(_ choices: [DestinationChoice], at well: DisplayWell) -> DropDestinationID? {
        let picker = DestinationPicker(
            choices: choices, anchor: well.panel.frame, visibleFrame: well.screen.visibleFrame
        )
        activePicker = picker
        // Keep the source well visible after Option-release. Avoid drawing an
        // upload HUD through the pills if an earlier drop finishes meanwhile.
        let hudAlpha = well.hud.alphaValue
        well.hud.hideHint(immediate: true)
        well.hud.alphaValue = 0
        if preferences.windowLayer == .autoFloat {
            well.showGlass()
            well.panel.applyWindowLayer(.autoFloat, draggingFiles: true)
        }
        well.view.watchFile(at: CGPoint(x: picker.frame.midX, y: picker.frame.midY))
        defer {
            activePicker = nil
            well.view.finishFileDrag()
            well.hud.alphaValue = hudAlpha
            if preferences.windowLayer == .autoFloat, wells.contains(where: { $0 === well }) {
                well.panel.applyWindowLayer(.autoFloat)
                refreshBackdrop(for: well)
            }
        }
        return chooseDestination(picker)
    }

    func mercuryView(
        _ view: MercuryWellView, didReceive items: [DroppedFileItem], choosingDestination: Bool = false
    ) -> Bool {
        guard activePicker == nil, let well = well(for: view), !items.isEmpty else { return false }
        dismissQuickActions()
        let target: DropDestination
        if !choosingDestination, let current = readyDefault {
            target = current
        } else {
            let choices = settingsController.destinationChoices
            guard !choices.isEmpty else {
                view.triggerErrorFlash()
                settingsController.selectedTab = .destination
                if popover != nil {
                    showPopover(from: view, preferredEdge: preferredPopoverEdge(for: well.panel.frame, in: well.screen))
                }
                return false
            }
            // A refresh or sign-out can finish while the pills are on screen.
            let offered = preferences.destinations
            guard let id = pickDestination(choices, at: well), self.well(for: view) === well,
                  choices.contains(where: { $0.id == id }),
                  let selected = offered.first(where: { $0.id == id }) else { return false }
            guard preferences.destination(id) == selected, settingsController.isReady(selected) else {
                well.showHUD("Destination changed", meta: "Drop again to choose", kind: .error)
                return false
            }
            target = selected
        }
        return enqueue(from: well) { try preferences.acceptDrops(items, to: target.id) }
    }

    private func enqueue(from well: DisplayWell, isRetry: Bool = false, _ accept: () throws -> [QueuedDropJob]) -> Bool {
        do {
            guard !settingsController.installingUpdate else {
                throw DropUploadError.transportFailure("Update in progress. Drop again after relaunch.")
            }
            let jobs = try accept()
            let batchID = UUID()
            pendingDropQueue.append(contentsOf: jobs.map {
                PendingDrop(batchID: batchID, job: $0, displayID: well.displayID, isRetry: isRetry)
            })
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
        let batch = pendingDropQueue.prefix {
            $0.batchID == first.batchID
        }.map(\.job)
        pendingDropQueue.removeFirst(batch.count)
        uploadWell = wells.first { $0.displayID == first.displayID } ?? wells.first

        let totalCount = batch.count
        let uploadStarted = CFAbsoluteTimeGetCurrent()
        let batchHostLabel = preferences.destinations.count > 1
            ? "\(first.job.destinationLabel) · \(first.job.hostLabel)" : first.job.hostLabel

        isUploading = true
        updateProgress(0.08)

        activeUploadTask = Task { [weak self] in
            guard let self else { return }
            var succeeded = 0
            var objectKeys: [String] = []
            var lastError: String?
            var haltedAuthFailures: [Rejection] = []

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
                if let halted = haltedAuthFailures.first(where: { $0.blocks(job) }) {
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
                            try self.preferences.validatePreparedUpload(job, byteCount: byteCount)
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
                    if let key = resp.objectKey { objectKeys.append(key) }
                    self.markDropDelivered(jobID: job.id, response: resp)
                } catch let uploadError as DropUploadError {
                    let msg = uploadError.localizedDescription
                    lastError = msg
                    self.markDropFailed(jobID: job.id, detail: msg)
                    self.settingsController.reportRejectedUpload(uploadError, job: job)
                    switch uploadError {
                    case .unauthorized(let isOAuth):
                        haltedAuthFailures.append(Rejection(job: job, message: msg, entireConnection: isOAuth))
                    case .insufficientScope:
                        haltedAuthFailures.append(Rejection(job: job, message: msg, entireConnection: false))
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
                    if let halted = haltedAuthFailures.first(where: { $0.blocks(queued) }) {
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
                var title = "Upload successful"
                var detail = label
                if case .s3(let settings) = first.job.auth, settings.afterUpload != .none {
                    do {
                        guard objectKeys.count == totalCount, self.preferences.canStart(first.job) else {
                            throw DestinationError.unavailable
                        }
                        title = try S3Clipboard.copy(
                            objectKeys, settings: settings, action: settings.afterUpload, to: self.pasteboard
                        )
                        switch settings.afterUpload {
                        case .temporary: detail = "Expires in \(settings.expiry.label)"
                        case .publicLink: detail = URL(string: settings.publicBase)?.host ?? label
                        default: break
                        }
                    } catch {
                        detail = "Couldn’t copy · See Drops"
                    }
                }
                self.uploadWell?.showHUD(title, meta: detail, kind: .success)
                if totalCount == 1, !first.isRetry, first.job.authMode == .s3 {
                    self.offerQuickLinks(for: first.job)
                }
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

    private func offerQuickLinks(for job: QueuedDropJob) {
        guard let well = uploadWell, pendingDropQueue.isEmpty, !well.isDragging,
              !isSystemFileDragActive, activePicker == nil, popover?.isShown != true,
              !screensAsleep, !spaceTransition.isActive,
              let record = preferences.recentDrops.first(where: { $0.id == job.id }),
              let settings = preferences.storageForDeliveredDrop(record),
              job.auth == .s3(settings) else { return }

        well.hud.offerLinks(publicLink: settings.afterUpload == .publicLink,
                            visibleFrame: well.screen.visibleFrame) { [weak self, weak well] link in
            guard let self, let well else { return }
            do {
                let title = try S3Clipboard.copyDelivered(
                    record, from: self.preferences, action: link == .publicLink ? .publicLink : .temporary,
                    expiry: link.expiry, to: self.pasteboard
                )
                let detail = link.expiry.map { "Expires in \($0.label)" } ?? "Public link"
                well.showHUD(title, meta: detail, kind: .success)
            } catch {
                well.showHUD("Couldn’t copy link", meta: "See Drops", kind: .error)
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
        record.objectKey = response.objectKey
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
