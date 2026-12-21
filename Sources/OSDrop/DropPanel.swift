import AppKit
import SwiftUI
import OSDropCore

@MainActor
final class DropPanel: NSPanel {
    let mercuryView: MercuryWellView

    init(frame: CGRect) {
        self.mercuryView = MercuryWellView(frame: CGRect(origin: .zero, size: frame.size))
        super.init(
            contentRect: frame,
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
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]

        mercuryView.autoresizingMask = [.width, .height]
        contentView = mercuryView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func applyWindowLayer(_ mode: WindowLayerMode, draggingElevated: Bool = false) {
        switch mode {
        case .floating:
            level = .floating
        case .desktop:
            level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        case .autoFloat:
            if draggingElevated {
                level = .floating
            } else {
                level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
            }
        }
    }
}

// MARK: - Floating Popover Anchor Panel

/// Invisible, click-through floating anchor mirroring `DropPanel.frame` while the
/// Settings popover is open so the popover always appears in front of regular app
/// windows even when the Mercury Well sits at desktop level.
@MainActor
final class PopoverAnchorPanel: NSPanel {
    static let popoverLevel = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)

    init() {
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
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Unobtrusive Floating Whisper Pill HUD

enum WhisperKind: Equatable {
    case hover
    case drag(allowed: Bool)
    case uploading
    case success
    case error

    var isHint: Bool {
        switch self {
        case .hover, .drag: return true
        case .uploading, .success, .error: return false
        }
    }

    func canReplace(_ current: WhisperKind) -> Bool {
        switch self {
        case .hover: return current == .hover
        case .drag: return current.isHint
        case .uploading, .success, .error: return true
        }
    }

    // Tracking areas can disappear without sending mouseExited (for example
    // when an auto-floating well goes back behind a window after a drop).
    var lifetime: Duration? {
        switch self {
        case .hover, .success: return .milliseconds(2400)
        case .drag: return .seconds(5)
        case .uploading: return nil
        case .error: return .seconds(4)
        }
    }

    var dotColor: Color {
        switch self {
        case .hover: return Color(red: 0.52, green: 0.70, blue: 1.0)
        case .drag(true): return .white
        case .uploading: return Color(red: 0.58, green: 0.78, blue: 1.0)
        case .success: return Color(red: 0.32, green: 0.82, blue: 0.60)
        case .error, .drag(false): return Color(red: 0.94, green: 0.43, blue: 0.43)
        }
    }
}

private struct WhisperPillView: View {
    let text: String
    let meta: String
    let kind: WhisperKind

    var body: some View {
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
                    .foregroundStyle(.white.opacity(0.58))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(
            Capsule()
                .fill(Color(red: 0.06, green: 0.07, blue: 0.09).opacity(0.84))
                .overlay(
                    Capsule()
                        .strokeBorder(.white.opacity(0.14), lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(0.28), radius: 8, x: 0, y: 2)
        .fixedSize()
        .padding(24)
    }
}

@MainActor
final class WhisperHUDPanel: NSPanel {
    private static let shadowInset: CGFloat = 24
    private let hosting: NSHostingView<WhisperPillView>
    private var dismissal: Task<Void, Never>?
    private(set) var current: (text: String, meta: String, kind: WhisperKind)?
    private var lastAnchorFrame: CGRect = .zero
    private var lastCorner: DropCorner?

    init() {
        self.hosting = NSHostingView(rootView: WhisperPillView(text: "", meta: "", kind: .hover))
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
        corner: DropCorner
    ) {
        // A late tracking event must never replace upload feedback or cancel its timeout.
        if let current, !kind.canReplace(current.kind) { return }

        let contentChanged = current?.text != text || current?.meta != meta || current?.kind != kind
        let geometryChanged = lastAnchorFrame != panelFrame || lastCorner != corner
        let reveal = current == nil || !isVisible

        if contentChanged {
            hosting.rootView = WhisperPillView(text: text, meta: meta, kind: kind)
            hosting.invalidateIntrinsicContentSize()
            hosting.layoutSubtreeIfNeeded()
            current = (text, meta, kind)
        }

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
            if let vis = (NSScreen.screens.first(where: { $0.frame.intersects(panelFrame) }) ?? NSScreen.main)?.visibleFrame {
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
        dismissal?.cancel()
        dismissal = nil
        if let lifetime = kind.lifetime {
            dismissal = Task { [weak self] in
                do { try await Task.sleep(for: lifetime) } catch { return }
                guard !Task.isCancelled else { return }
                self?.hide()
            }
        }
    }

    func hideHover() {
        if current?.kind == .hover { hide() }
    }

    func hideHint(immediate: Bool = false) {
        guard current?.kind.isHint == true else { return }
        hide(immediate: immediate)
    }

    func hide(immediate: Bool = false) {
        guard current != nil || immediate else { return }
        current = nil
        dismissal?.cancel()
        dismissal = nil
        if immediate || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            hosting.alphaValue = 0
            orderOut(nil)
            return
        }

        // The pointer may have left while the fade-in was still at zero.
        // Always finish the dismissal unless another message has taken over.
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.22
            hosting.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.current == nil else { return }
                self.orderOut(nil)
            }
        })
    }

    deinit { dismissal?.cancel() }
}
