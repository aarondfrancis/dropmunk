import AppKit
import OSDropCore

/// One logical display owns its window, textures and in-flight captures.
/// Uploads, input monitors, and settings are shared by the application.
@MainActor
final class DisplayWell {
    let displayID: CGDirectDisplayID
    var screen: NSScreen
    let panel: DropPanel
    let backdrop: BackdropCaptureService
    let hud = WhisperHUDPanel()
    var isVisible = false
    var isDragging = false
    var isRefreshing = false
    var needsPostDragRefresh = false

    var view: MercuryWellView { panel.mercuryView }
    var corner: DropCorner {
        .nearest(to: CGPoint(x: panel.frame.midX, y: panel.frame.midY), in: screen.visibleFrame)
    }

    init(displayID: CGDirectDisplayID, screen: NSScreen, preferences: DropPreferences,
         backdrop: BackdropCaptureService) {
        self.displayID = displayID
        self.screen = screen
        self.backdrop = backdrop
        panel = DropPanel(frame: preferences.windowFrame(
            displayID: displayID, screenFrame: screen.frame, visibleFrame: screen.visibleFrame
        ))
        backdrop.isTextureBusy = { [weak view] texture in view?.isTextureInUse(texture) ?? false }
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
        hud.show(text: text, meta: meta, kind: kind, anchoredTo: panel.frame, corner: corner)
    }

    func remove() {
        isVisible = false
        isRefreshing = false
        backdrop.onBackdropUpdated = nil
        backdrop.cancelPendingCaptures()
        view.interactionDelegate = nil
        view.setPresentation(visible: false, reduceMotion: false)
        view.applyBackdropFrame(nil)
        hud.hide(immediate: true)
        panel.orderOut(nil)
    }
}
