import AppKit
import SwiftUI
import OSDropCore

@MainActor
final class DropPanel: NSPanel {
    let mercuryView: MercuryWellView

    init(frame: CGRect, makeView: @MainActor (CGRect) -> MercuryWellView = { MercuryWellView(frame: $0) }) {
        self.mercuryView = makeView(CGRect(origin: .zero, size: frame.size))
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        title = "Dropmunk"
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        isFloatingPanel = true
        hidesOnDeactivate = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]

        mercuryView.autoresizingMask = [.width, .height]
        contentView = mercuryView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func applyWindowLayer(_ mode: WindowLayerMode, draggingFiles: Bool = false) {
        level = mode.floats(draggingFiles: draggingFiles)
            ? .floating
            : NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
    }
}

// MARK: - Floating Popover Anchor Panel

/// Invisible, click-through floating anchor following the resting well while the
/// Settings popover is open so the popover always appears in front of regular app
/// windows even when the Mercury Well sits at desktop level.
@MainActor
final class PopoverAnchorPanel: NSPanel, NSWindowDelegate {
    static let popoverLevel = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
    private weak var popover: NSPopover?

    init(popover: NSPopover? = nil) {
        self.popover = popover
        super.init(
            contentRect: CGRect(x: 0, y: 0, width: 88, height: 88),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        isFloatingPanel = true
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        level = Self.popoverLevel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let anchorView = NSView(frame: CGRect(x: 0, y: 0, width: 88, height: 88))
        anchorView.autoresizingMask = [.width, .height]
        contentView = anchorView
        delegate = self
    }

    func windowDidResize(_ notification: Notification) {
        // AppKit follows the anchor's origin but retains the rect passed to show().
        // Track the live bounds during slider animations, including the bottom edge.
        guard isVisible, let popover, popover.isShown, let contentView,
              popover.positioningRect != contentView.bounds else { return }
        popover.positioningRect = contentView.bounds
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Unobtrusive Floating Whisper Pill HUD

enum WhisperKind: Equatable {
    case hover(showsShortcut: Bool)
    case watching(showsShortcut: Bool)
    case drag(allowed: Bool, showsShortcut: Bool = false)
    case uploading
    case success
    case error

    var showsShortcut: Bool {
        switch self {
        case .hover(let show), .watching(let show), .drag(true, let show): return show
        case .drag(false, _), .uploading, .success, .error: return false
        }
    }

    var isHint: Bool {
        switch self {
        case .hover, .watching, .drag: return true
        case .uploading, .success, .error: return false
        }
    }

    func canReplace(_ current: WhisperKind) -> Bool {
        switch self {
        case .hover:
            if case .hover = current { return true }
            return false
        case .watching, .drag: return current.isHint
        case .uploading, .success, .error: return true
        }
    }

    // Hover can miss mouseExited. File hints follow the drag session's
    // lifetime, including its fallback for a missed mouse-up.
    var lifetime: Duration? {
        switch self {
        case .hover, .success: return .milliseconds(2400)
        case .watching, .drag, .uploading: return nil
        case .error: return .seconds(4)
        }
    }

    var dotColor: Color {
        switch self {
        case .hover, .watching: return DropmunkBrand.amber
        case .drag(true, _): return .white
        case .uploading: return DropmunkBrand.amber
        case .success: return Color(red: 0.32, green: 0.82, blue: 0.60)
        case .error, .drag(false, _): return Color(red: 0.94, green: 0.43, blue: 0.43)
        }
    }
}

/// The passive HUD and the interactive destination rows use the same glass.
struct WhisperCapsule: View {
    var highlighted = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Capsule(style: .circular)
            .fill(DropmunkBrand.midnight.opacity(reduceTransparency ? 1 : 0.92))
            .overlay(Capsule(style: .circular).fill(DropmunkBrand.control.opacity(highlighted ? 0.38 : 0)))
            .overlay(Capsule(style: .circular).strokeBorder(
                highlighted ? DropmunkBrand.quiet.opacity(0.9) : DropmunkBrand.quiet.opacity(0.2), lineWidth: 1
            ))
    }
}

struct WhisperPillView: View {
    let text: String
    let meta: String
    let kind: WhisperKind
    let corner: DropCorner

    var body: some View {
        // Keep the destination closest to the well on either edge of the display.
        VStack(alignment: corner.isRight ? .trailing : .leading, spacing: DestinationStackLayout.gap) {
            if !corner.isTop { shortcut }
            message
            if corner.isTop { shortcut }
        }
        .shadow(color: .black.opacity(0.28), radius: 8, x: 0, y: 2)
        .fixedSize()
        .padding(WhisperHUDPanel.shadowInset)
    }

    @ViewBuilder private var shortcut: some View {
        if kind.showsShortcut {
            HStack(spacing: 5) {
                Image(systemName: "option")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(DropmunkBrand.quiet)
                    .accessibilityHidden(true)
                Text("Option-drag to choose")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.82))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(WhisperCapsule())
        }
    }

    private var message: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(kind.dotColor)
                .frame(width: 6, height: 6)
                .shadow(color: kind.dotColor.opacity(0.65), radius: 3)

            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(1)

            if !meta.isEmpty {
                Text(meta)
                    .font(.system(size: 10.5, weight: .regular, design: .monospaced))
                    .foregroundStyle(PopoverTheme.textValue)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(WhisperCapsule())
    }
}

@MainActor
final class WhisperHUDPanel: NSPanel {
    static let shadowInset: CGFloat = 24
    private let hosting: NSHostingView<WhisperPillView>
    private(set) var dismissal: Task<Void, Never>?
    private(set) var quickActions: S3QuickActionsPanel?
    private(set) var current: (text: String, meta: String, kind: WhisperKind)?
    static let fadeOut = 0.22
    enum Feedback { case none, showing, fading }
    /// Upload progress or its result, as opposed to a hint.
    private(set) var feedback = Feedback.none {
        didSet { if feedback != oldValue { onFeedbackChanged?() } }
    }
    var onFeedbackChanged: (() -> Void)?
    private var lastAnchorFrame: CGRect = .zero
    private var lastCorner: DropCorner?

    init() {
        self.hosting = NSHostingView(rootView: WhisperPillView(
            text: "", meta: "", kind: .hover(showsShortcut: false), corner: .topRight
        ))
        super.init(
            contentRect: CGRect(x: 0, y: 0, width: 240, height: 76),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.layer?.isOpaque = false
        contentView = hosting
        hosting.alphaValue = 0
    }

    func show(
        text: String,
        meta: String = "",
        kind: WhisperKind,
        anchoredTo panelFrame: CGRect,
        corner: DropCorner,
        visibleFrame: CGRect? = nil
    ) {
        // A late tracking event must never replace upload feedback or cancel its timeout.
        if let current, !kind.canReplace(current.kind) { return }
        removeQuickActions()

        let contentChanged = current?.text != text || current?.meta != meta || current?.kind != kind
        let geometryChanged = lastAnchorFrame != panelFrame || lastCorner != corner
        let reveal = current == nil || !isVisible

        if contentChanged || lastCorner != corner {
            hosting.rootView = WhisperPillView(text: text, meta: meta, kind: kind, corner: corner)
            hosting.invalidateIntrinsicContentSize()
            hosting.layoutSubtreeIfNeeded()
            current = (text, meta, kind)
        }

        feedback = kind.isHint ? .none : .showing

        if contentChanged || geometryChanged || !isVisible {
            let size = hosting.fittingSize
            hosting.setFrameSize(size)
            let pad = Self.shadowInset
            let gap: CGFloat = 4

            var x: CGFloat = corner.isRight
                ? (panelFrame.maxX - (size.width - pad) - 6)
                : (panelFrame.minX - pad + 6)
            var y: CGFloat = corner.isTop
                ? (panelFrame.minY - (size.height - pad) - gap)
                : (panelFrame.maxY - pad + gap)

            // Clamp the visible pill (inset by `pad` on each side) inside the active display's visible frame.
            if let vis = visibleFrame ?? (NSScreen.screens.first(where: { $0.frame.intersects(panelFrame) }) ?? NSScreen.main)?.visibleFrame {
                let margin: CGFloat = 12
                let minX = vis.minX + margin - pad
                let maxX = vis.maxX - margin - (size.width - pad)
                if minX <= maxX {
                    x = min(maxX, max(minX, x))
                }
                let minY = vis.minY + margin - pad
                let maxY = vis.maxY - margin - (size.height - pad)
                if minY <= maxY {
                    y = min(maxY, max(minY, y))
                }
            }

            setFrame(CGRect(origin: CGPoint(x: round(x), y: round(y)), size: size), display: true)
            lastAnchorFrame = panelFrame
            lastCorner = corner
        }

        if reveal {
            if !isVisible { orderFrontRegardless() }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
                hosting.animator().alphaValue = 1
            }
        }

        // Repeated mouse-enter events must not extend the lifetime of a hint.
        guard contentChanged || !kind.isHint else { return }
        scheduleDismissal(after: kind.lifetime)
    }

    func offerLinks(publicLink: Bool, visibleFrame: CGRect, copy: @escaping (S3QuickLink) -> Void) {
        guard current?.kind == .success, let corner = lastCorner, quickActions == nil else { return }
        let panel = S3QuickActionsPanel(
            publicLink: publicLink, message: frame.insetBy(dx: Self.shadowInset, dy: Self.shadowInset),
            corner: corner, visibleFrame: visibleFrame,
            hover: { [weak self] inside in self?.updateLinkHover(inside) }, copy: copy
        )
        quickActions = panel
        scheduleDismissal(after: .seconds(6))
        panel.alphaValue = alphaValue
        panel.orderFrontRegardless()
    }

    func updateLinkHover(_ inside: Bool) {
        guard quickActions != nil else { return }
        scheduleDismissal(after: inside ? nil : .seconds(2))
    }

    private func scheduleDismissal(after lifetime: Duration?) {
        dismissal?.cancel()
        dismissal = nil
        guard let lifetime else { return }
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for: lifetime) } catch { return }
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }

    private func removeQuickActions() {
        let panel = quickActions
        quickActions = nil
        panel?.orderOut(nil)
    }

    func hideHover() {
        if case .hover = current?.kind { hide() }
    }

    func hideHint(immediate: Bool = false) {
        guard current?.kind.isHint == true else { return }
        hide(immediate: immediate)
    }

    func hide(immediate: Bool = false) {
        guard current != nil || immediate else { return }
        removeQuickActions()
        current = nil
        dismissal?.cancel()
        dismissal = nil
        if immediate || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            hosting.alphaValue = 0
            orderOut(nil)
            feedback = .none
            return
        }
        if feedback == .showing { feedback = .fading }

        // The pointer may have left while the fade-in was still at zero.
        // Always finish the dismissal unless another message has taken over.
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.fadeOut
            hosting.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.current == nil else { return }
                self.orderOut(nil)
                self.feedback = .none
            }
        })
    }

    deinit { dismissal?.cancel() }
}
