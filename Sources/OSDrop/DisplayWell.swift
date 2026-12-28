import AppKit
import OSDropCore

/// One logical display owns its window, wallpaper and in-flight decode.
/// Uploads, input monitors, and settings are shared by the application.
@MainActor
final class DisplayWell: ObservableObject {
    enum WallpaperState { case glass, wallpaper, unavailable }

    let displayID: CGDirectDisplayID
    var screen: NSScreen {
        didSet { view.desktopBounds = screen.visibleFrame }
    }
    let panel: DropPanel
    let hud = WhisperHUDPanel()
    var isVisible = false
    var isDragging = false
    var layoutID: UUID?
    var announce: @MainActor (String) -> Void = { AccessibilityAnnouncement.post($0) }
    @Published private(set) var wallpaperState: WallpaperState = .glass

    private let wallpaperSource: @MainActor (NSScreen) -> WallpaperSource?
    private let loader: any WallpaperLoading
    private var wallpaperTask: Task<Void, Never>?

    var view: MercuryWellView { panel.mercuryView }
    var corner: DropCorner {
        .nearest(to: CGPoint(x: panel.frame.midX, y: panel.frame.midY), in: screen.visibleFrame)
    }

    init(
        displayID: CGDirectDisplayID, screen: NSScreen, preferences: DropPreferences,
        wallpaperSource: @escaping @MainActor (NSScreen) -> WallpaperSource? = { WallpaperSource.current(on: $0) },
        loader: any WallpaperLoading = WallpaperLoader(),
        makeView: @MainActor (CGRect) -> MercuryWellView = { MercuryWellView(frame: $0) }
    ) {
        self.displayID = displayID
        self.screen = screen
        self.wallpaperSource = wallpaperSource
        self.loader = loader
        panel = DropPanel(frame: preferences.windowFrame(
            displayID: displayID, screenFrame: screen.frame, visibleFrame: screen.visibleFrame
        ), makeView: makeView)
        view.desktopBounds = screen.visibleFrame
    }

    func showGlass() {
        wallpaperTask?.cancel()
        wallpaperTask = nil
        view.applyWallpaper(nil)
        if wallpaperState != .glass { wallpaperState = .glass }
    }

    /// Settings brings him forward but still previews his resting look, wallpaper included.
    var floatsForSettings = false

    private var restingOnDesktop: Bool {
        isVisible && !isDragging && layoutID == nil
            && (floatsForSettings || panel.level.rawValue < NSWindow.Level.normal.rawValue)
    }

    private func wallpaperRequest() -> WallpaperRequest? {
        guard restingOnDesktop, panel.screen?.displayID == displayID else { return nil }
        guard let source = wallpaperSource(screen) else {
            wallpaperState = .unavailable
            return nil
        }
        return WallpaperRequest(
            source: source, screenFrame: screen.frame,
            windowFrame: panel.frame, backingScale: screen.backingScaleFactor
        )
    }

    func refreshWallpaper(enabled: Bool, delay: Duration = .zero) {
        showGlass()
        guard enabled, restingOnDesktop else { return }
        wallpaperTask = Task { [weak self, loader] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            // A slow file read must not retain a disconnected display's panel.
            guard !Task.isCancelled, let request = self?.wallpaperRequest() else { return }
            let bitmap = await loader.load(request)
            guard !Task.isCancelled, let self, self.restingOnDesktop,
                  self.panel.screen?.displayID == self.displayID,
                  self.screen.frame == request.screenFrame,
                  self.panel.frame == request.windowFrame,
                  self.screen.backingScaleFactor == request.backingScale else { return }
            guard let bitmap, let device = self.view.device,
                  let texture = bitmap.makeTexture(device: device) else {
                self.wallpaperState = .unavailable
                return
            }
            self.view.applyWallpaper(WallpaperFrame(
                texture: texture, displayID: self.displayID, windowFrame: request.windowFrame, luma: bitmap.luma
            ))
            self.wallpaperState = .wallpaper
        }
    }

    func move(to origin: CGPoint) {
        // There is already a well on the other side of a display boundary.
        let bounds = screen.visibleFrame
        let size = panel.frame.size
        panel.setFrameOrigin(CGPoint(
            x: max(bounds.minX, min(bounds.maxX - size.width, origin.x)),
            y: max(bounds.minY, min(bounds.maxY - size.height, origin.y))
        ))
        view.requestStaticFrame()
    }

    func showHUD(_ text: String, meta: String = "", kind: WhisperKind) {
        hud.show(
            text: text, meta: meta, kind: kind, anchoredTo: panel.frame, corner: corner, visibleFrame: screen.visibleFrame
        )
        // Each result is shown once. Hints and progress stay quiet.
        if kind == .success || kind == .error {
            announce(meta.isEmpty ? text : "\(text). \(meta)")
        }
    }

    func remove() {
        isVisible = false
        layoutID = nil
        view.interactionDelegate = nil
        view.setPresentation(visible: false, reduceMotion: false)
        showGlass()
        hud.onFeedbackChanged = nil
        view.onChewEnd = nil
        hud.hide(immediate: true)
        panel.orderOut(nil)
    }
}
