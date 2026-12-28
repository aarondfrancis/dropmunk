import AppKit
import SwiftUI
import OSDropCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate, MercuryWellInteractionDelegate {
    private enum FileDrag: Equatable {
        case inactive
        case tracking
        case watching(CGDirectDisplayID, choosingDestination: Bool)
        case overWell(CGDirectDisplayID)
    }

    private weak var activePicker: DestinationPicker?
    var chooseDestination: @MainActor (DestinationPicker) -> DropDestinationID? = { $0.choose() }
    /// Replaces the open panel in tests.
    var chooseFiles: (@MainActor (@escaping @MainActor ([URL]) -> Void) -> Void)?
    private var isChoosingFiles = false
    var presentQuitAlert: ((NSAlert) -> NSApplication.ModalResponse)?
    private var welcomeWindow: WelcomeWindow?
    private let preferences: DropPreferences
    private let uploader: DropUploader
    private let pasteboard: NSPasteboard
    private(set) lazy var settingsController = SettingsController(preferences: preferences, uploader: uploader)
    private let makeWell: @MainActor (CGDirectDisplayID, NSScreen) -> DisplayWell
    private(set) var wells: [DisplayWell] = []
    private weak var popoverWell: DisplayWell?
    /// The well whose Settings popover is open. He's always in front with his face showing.
    private weak var settingsWell: DisplayWell? {
        didSet {
            guard oldValue !== settingsWell else { return }
            for well in [oldValue, settingsWell].compactMap({ $0 }) { updateWindowLayer(of: well) }
            updateSettingsFace()
        }
    }
    private weak var uploadWell: DisplayWell? {
        didSet {
            guard oldValue !== uploadWell else { return }
            for well in [oldValue, uploadWell].compactMap({ $0 }) { updateWindowLayer(of: well) }
        }
    }
    private weak var pickerWell: DisplayWell?
    /// A drop can start its upload just after the drag ends. Don't dip behind a window in between.
    var dropGrace: Duration = .milliseconds(300)
    private var landing: Task<Void, Never>?
    private var uploadProgress = 0.0
    private var uploadLabel: String?
    private var popoverAnchorPanel: PopoverAnchorPanel!
    private var statusItem: NSStatusItem?
    var makeChewSound: () -> any ChewSound = { ChompPlayer() }
    private(set) var popover: NSPopover!

    private var dragMonitor: Any?
    private var inputMonitor: Any?
    private var localInputMonitor: Any?
    private let spaceTransition = SpaceTransition()
    private var screensAsleep = false
    var fileDragBoard: @MainActor () -> NSPasteboard = { NSPasteboard(name: .drag) }
    private var dragPoll = DragPasteboardPoll()
    private var lastDragPasteboardCount: Int = NSPasteboard(name: .drag).changeCount
    private var fileDrag = FileDrag.inactive
    private var dragReleaseCheck: Task<Void, Never>?
    private var isSystemFileDragActive: Bool { fileDrag != .inactive }
    private let uploads: UploadQueue
    private var isRepositioningPopover = false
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
        self.uploads = UploadQueue(preferences: preferences, uploader: uploader)
        self.pasteboard = pasteboard
        self.makeWell = makeWell
        super.init()
        setupSpaceTransition()
        configureUploads()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task.detached(priority: .utility) { DropUploader.sweepStaging() }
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

    /// Opening the app again is the way back to Settings without a pointer or menu bar icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard activePicker == nil, !isChoosingFiles else { return false }
        if let welcomeWindow {
            sender.activate()
            welcomeWindow.makeKeyAndOrderFront(nil)
        } else if let well = popoverWell ?? menuWell {
            openSettings(at: well)
        }
        return false
    }

    /// Unlike a click on the well, this never closes Settings.
    private func openSettings(at well: DisplayWell) {
        guard let popover else { return }
        if popover.isShown {
            NSApp.activate()
            popover.contentViewController?.view.window?.makeKeyAndOrderFront(nil)
        } else {
            showPopover(from: well.view, preferredEdge: preferredPopoverEdge(for: well.panel.frame, in: well.screen))
        }
    }

    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === welcomeWindow { welcomeWindow = nil }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if settingsController.deferQuitDuringInstall(reply: { sender.reply(toApplicationShouldTerminate: $0) }) {
            return .terminateLater
        }
        return uploads.requestQuit(choose: { self.confirmUploadQuit(sender) },
                                   reply: { sender.reply(toApplicationShouldTerminate: $0) })
    }

    private func confirmUploadQuit(_ sender: NSApplication) -> UploadQueue.QuitChoice {
        let alert = NSAlert()
        alert.messageText = "Uploads are still in progress"
        alert.informativeText = "Wait for them to finish or stop now and retry interrupted drops later."
        alert.addButton(withTitle: "Finish Uploads and Quit")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Stop and Quit")
        if presentQuitAlert == nil { sender.activate() }
        switch presentQuitAlert?(alert) ?? alert.runModal() {
        case .alertFirstButtonReturn: return .wait
        case .alertThirdButtonReturn: return .stop
        default: return .cancel
        }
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
        uploads.stop()
        settingsController.stopBackgroundTasks()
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
                settingsWell = nil
            }
            if uploadWell === well { uploadWell = nil }
            well.remove()
        }

        for well in wells {
            if previous[well.displayID] == nil {
                well.view.interactionDelegate = self
                well.hud.onFeedbackChanged = { [weak self, weak well] in
                    guard let self, let well else { return }
                    well.view.setFeedback(well.hud.feedback == .showing)
                    self.updateWindowLayer(of: well)
                }
                well.view.onChewEnd = { [weak self, weak well] in
                    // This can fire while drawing. Let the frame finish first.
                    Task { @MainActor in
                        guard let self, let well else { return }
                        self.updateWindowLayer(of: well)
                    }
                }
                applyWindowLayer(to: well)
                well.panel.orderFrontRegardless()
            } else {
                if well.isDragging {
                    well.move(to: well.panel.frame.origin)
                } else {
                    relayoutPanel(well, animated: false, repositionPopover: true)
                }
            }
        }
        if uploads.busy, uploadWell == nil {
            uploadWell = wells.first
            showUploadProgress(resuming: true)
        }
        syncRendererSettings()
        updateVisibility()
    }

    func setupPopover() {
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
        settingsController.onTabChanged = { [weak self] in self?.updateSettingsFace() }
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
            self?.uploads.busy ?? false
        }
        settingsController.currentUpload = { [weak self] in self?.uploads.task }
        settingsController.onChooseFiles = { [weak self] in
            guard let self, let well = self.popoverWell ?? self.menuWell else { return }
            self.mercuryView(well.view, perform: .chooseFiles)
        }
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
        if popover.isShown { settingsWell = well }
    }

    /// Appearance previews how he looks at rest, so leave his face off there.
    private func updateSettingsFace() {
        for well in wells {
            well.view.setAwake(well === settingsWell && settingsController.selectedTab != .appearance)
        }
    }

    func popoverWillClose(_ notification: Notification) {
        guard !isRepositioningPopover else { return }
        settingsWell?.view.setAwake(false)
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
        settingsController.showsFocusRings = false
        if settingsController.selectedTab == .appearance {
            preferences.dismissBlendMigrationNotice()
        }
        popoverAnchorPanel.orderOut(nil)
        settingsWell = nil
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

    func setupWorkspaceObservers() {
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
        globalDragEnded(landing: false)
        updateVisibility()
    }

    @objc private func handleWake() {
        screensAsleep = false
        wells.forEach(updateWindowLayer)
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
        for well in wells { applyWindowLayer(to: well) }
    }

    private func applyWindowLayer(to well: DisplayWell) {
        let layer = windowLayer(for: well)
        if layer.floating && !layer.forSettings { well.showGlass() }
        well.floatsForSettings = layer.forSettings
        well.panel.setFloating(layer.floating)
        // Settings raises him in place, so a wallpaper he already has still fits.
        if (!layer.floating || layer.forSettings) && well.view.wallpaper == nil { refreshBackdrop(for: well) }
    }

    private func windowLayer(for well: DisplayWell) -> (floating: Bool, forSettings: Bool) {
        let active = preferences.windowLayer.floats(draggingFiles: needsToFloat(well))
        let forSettings = !active && !screensAsleep && settingsWell === well
        return (active || forSettings, forSettings)
    }

    /// Stay up with the pill until the upload and its result are gone. Slow speakers can
    /// make him start late, so let him finish chewing too.
    private func needsToFloat(_ well: DisplayWell) -> Bool {
        guard !screensAsleep else { return false }
        return isSystemFileDragActive || landing != nil || pickerWell === well
            || uploadWell === well || well.hud.feedback != .none || well.view.isChewing
    }

    private func updateWindowLayer(of well: DisplayWell) {
        guard wells.contains(where: { $0 === well }) else { return }
        let layer = windowLayer(for: well)
        guard layer.floating != (well.panel.level == .floating)
                || layer.forSettings != well.floatsForSettings else { return }
        applyWindowLayer(to: well)
        if layer.floating { well.panel.orderFrontRegardless() }
    }

    // MARK: - Space Gestures & Auto-Float File Drags

    private func setupInputMonitors() {
        dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) { [weak self] event in
            MainActor.assumeIsolated {
                self?.globalDragMoved(
                    choosingDestination: event.modifierFlags.contains(.option), timestamp: event.timestamp
                )
            }
        }
        // Global monitors skip events delivered to this app. Also clear a cancelled
        // session on the next press if its source swallowed the release.
        let events: NSEvent.EventTypeMask = [
            .leftMouseUp, .leftMouseDown, .rightMouseDown, .otherMouseDown, .gesture, .swipe
        ]
        inputMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] event in
            MainActor.assumeIsolated { self?.handleInput(event, global: true) }
        }
        localInputMonitor = NSEvent.addLocalMonitorForEvents(matching: events.union(.keyDown)) { [weak self] event in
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

    func handleInput(_ event: NSEvent, global: Bool) {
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
        case .keyDown where event.keyCode == 48: // Tab
            guard !settingsController.showsFocusRings, popover?.isShown == true,
                  event.window === popover.contentViewController?.view.window else { break }
            settingsController.showsFocusRings = true
        case .leftMouseDown, .leftMouseUp:
            if event.type == .leftMouseDown { settingsController.showsFocusRings = false }
            dragPoll.reset()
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

    func globalDragMoved(choosingDestination: Bool, timestamp: TimeInterval) {
        guard !screensAsleep, activePicker == nil else { return }
        if !isSystemFileDragActive {
            guard dragPoll.shouldRead(at: timestamp) else { return }
            let board = fileDragBoard()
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
        if pressedMouseButtons & 1 == 0 { globalDragEnded(landing: false) }
    }

    private func globalDragEnded(landing expectsDrop: Bool = true) {
        guard isSystemFileDragActive else { return }
        fileDrag = .inactive
        dragReleaseCheck?.cancel()
        dragReleaseCheck = nil
        lastDragPasteboardCount = fileDragBoard().changeCount
        for well in wells {
            well.view.finishFileDrag()
            well.hud.hideHint()
        }
        landing?.cancel()
        landing = nil
        if expectsDrop { waitForDrop() }
        if landing == nil, preferences.windowLayer == .autoFloat { applyWindowLayers() }
    }

    private func waitForDrop() {
        guard dropGrace > .zero, preferences.windowLayer == .autoFloat else { return }
        landing?.cancel()
        landing = Task { [weak self, dropGrace] in
            do { try await Task.sleep(for: dropGrace) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.landing = nil
            self.wells.forEach(self.updateWindowLayer)
        }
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
            if preferences.chewingSounds != (well.view.chewSound != nil) {
                well.view.chewSound = preferences.chewingSounds ? makeChewSound() : nil
            }
        }
    }

    // MARK: - MercuryWellInteractionDelegate

    func mercuryViewDidRequestSettings(from view: MercuryWellView) {
        guard let well = well(for: view) else { return }
        togglePopover(from: view, preferredEdge: preferredPopoverEdge(for: well.panel.frame, in: well.screen))
    }

    func mercuryView(_ view: MercuryWellView, perform action: WellAction) {
        guard activePicker == nil, !isChoosingFiles, let well = well(for: view) else { return }
        switch action {
        case .openSettings:
            openSettings(at: well)
        case .chooseFiles:
            popover?.performClose(nil)
            isChoosingFiles = true
            let completion: @MainActor ([URL]) -> Void = { [weak self] urls in
                guard let self else { return }
                self.isChoosingFiles = false
                // The display can disconnect while the panel is open.
                guard !urls.isEmpty, let target = self.well(for: view) ?? self.menuWell else { return }
                _ = self.mercuryView(target.view, didReceive: urls.map(DroppedFileItem.file))
            }
            if let chooseFiles { chooseFiles(completion) } else { showOpenPanel(completion) }
        }
    }

    private func showOpenPanel(_ completion: @escaping @MainActor ([URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Send"
        panel.message = "Choose files or folders to send with Dropmunk."
        NSApp.activate()
        panel.begin { response in
            MainActor.assumeIsolated { completion(response == .OK ? panel.urls : []) }
        }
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
        pickerWell = well
        updateWindowLayer(of: well)
        well.view.watchFile(at: CGPoint(x: picker.frame.midX, y: picker.frame.midY))
        defer {
            activePicker = nil
            well.view.finishFileDrag()
            well.hud.alphaValue = hudAlpha
            pickerWell = nil
            updateWindowLayer(of: well)
        }
        let choice = chooseDestination(picker)
        if choice != nil { waitForDrop() }
        return choice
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
                view.triggerDropRejection()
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
            guard !uploads.quitting else { throw DropUploadError.transportFailure("Dropmunk is quitting.") }
            uploads.enqueue(.init(jobs: try accept(), displayID: well.displayID, isRetry: isRetry))
            return true
        } catch {
            well.view.triggerDropRejection()
            well.showHUD("Drop not accepted", meta: error.localizedDescription, kind: .error)
            return false
        }
    }

    private func configureUploads() {
        uploads.started = { [weak self] id in
            guard let self else { return }
            self.uploadWell = self.wells.first { $0.displayID == id } ?? self.wells.first
            self.uploadProgress = 0
            self.uploadLabel = nil
            self.showUploadProgress()
        }
        uploads.advanced = { [weak self] label, progress in
            self?.uploadProgress = progress
            self?.uploadLabel = label
            self?.showUploadProgress()
        }
        uploads.rejected = { [weak self] error, job in self?.settingsController.reportRejectedUpload(error, job: job) }
        uploads.completed = { [weak self] result in self?.showResult(result) }
    }

    private func showUploadProgress(resuming: Bool = false) {
        uploadWell?.view.setUploading(true, progress: uploadProgress, resuming: resuming)
        guard let uploadLabel else { return }
        uploadWell?.showHUD(uploadLabel, meta: "\(Int(round(uploadProgress * 100)))%", kind: .uploading)
    }

    private func showResult(_ result: UploadQueue.Result) {
        defer { uploadWell = nil }
        let job = result.first
        let success = result.delivered == result.total
        let host = preferences.destinations.count > 1 ? "\(job.destinationLabel) · \(job.hostLabel)" : job.hostLabel
        var title = success ? "Upload successful" : result.error ?? "Upload failed"
        var detail = result.total == 1 ? host : "\(result.total) files · \(host)"
        if !success {
            detail = result.delivered > 0 ? "\(result.delivered)/\(result.total) sent" : "Retry in Drops"
        }
        if case .s3(let settings) = job.auth, settings.afterUpload != .none, !result.keys.isEmpty {
            do {
                if let copied = try S3Clipboard.copyBatch(result, settings: settings, from: preferences, to: pasteboard) {
                    title = copied
                    if !success {
                        detail = "Retry failed files in Drops"
                    } else if settings.afterUpload == .temporary {
                        detail = "Expires in \(settings.expiry.label)"
                    } else if settings.afterUpload == .publicLink {
                        detail = URL(string: settings.publicBase)?.host ?? detail
                    }
                }
            } catch {
                detail = "Couldn’t copy · See Drops"
            }
        }
        if preferences.historyError != nil { detail = "Couldn’t save history · Check delivery before retrying" }
        if success {
            uploadWell?.view.triggerSuccessPulse()
            uploadWell?.showHUD(title, meta: detail, kind: .success)
            if result.total == 1, !result.isRetry, job.authMode == .s3 {
                offerQuickLinks(for: job)
            }
        } else {
            uploadWell?.view.triggerErrorFlash()
            uploadWell?.showHUD(title, meta: detail, kind: .error)
        }
    }

    private func offerQuickLinks(for job: QueuedDropJob) {
        guard let well = uploadWell, !uploads.hasPending, !well.isDragging,
              !isSystemFileDragActive, activePicker == nil, popover?.isShown != true,
              !screensAsleep, !spaceTransition.isActive,
              let record = preferences.recentDrops.first(where: { $0.id == job.id }),
              let settings = preferences.storageForDeliveredDrop(record),
              preferences.canStart(job) else { return }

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
}
