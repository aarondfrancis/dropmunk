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

enum WhisperTone: Equatable {
    case neutral
    case drag
    case uploading
    case success
    case error

    var dotColor: Color {
        switch self {
        case .neutral: return Color(red: 0.52, green: 0.70, blue: 1.0)
        case .drag: return .white
        case .uploading: return Color(red: 0.58, green: 0.78, blue: 1.0)
        case .success: return Color(red: 0.32, green: 0.82, blue: 0.60)
        case .error: return Color(red: 0.94, green: 0.43, blue: 0.43)
        }
    }
}

private struct WhisperPillView: View {
    let text: String
    let meta: String
    let tone: WhisperTone

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(tone.dotColor)
                .frame(width: 6, height: 6)
                .shadow(color: tone.dotColor.opacity(0.65), radius: 3)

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
    private var hideWorkItem: DispatchWorkItem?
    private var lastContent: (text: String, meta: String, tone: WhisperTone)?
    private var lastAnchorFrame: CGRect = .zero
    private var lastCorner: DropCorner?

    init() {
        self.hosting = NSHostingView(rootView: WhisperPillView(text: "", meta: "", tone: .neutral))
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
        alphaValue = 0
    }

    func show(
        text: String,
        meta: String = "",
        tone: WhisperTone = .neutral,
        anchoredTo panelFrame: CGRect,
        corner: DropCorner,
        autoHideAfter delay: TimeInterval? = nil
    ) {
        hideWorkItem?.cancel()

        let contentChanged = lastContent?.text != text || lastContent?.meta != meta || lastContent?.tone != tone
        let geometryChanged = lastAnchorFrame != panelFrame || lastCorner != corner

        if contentChanged {
            hosting.rootView = WhisperPillView(text: text, meta: meta, tone: tone)
            hosting.invalidateIntrinsicContentSize()
            hosting.layoutSubtreeIfNeeded()
            lastContent = (text, meta, tone)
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

        let needsFadeIn = !isVisible || alphaValue < 0.99
        if !isVisible {
            orderFrontRegardless()
        }
        if needsFadeIn {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                animator().alphaValue = 1.0
            }
        }

        if let delay {
            let work = DispatchWorkItem { [weak self] in
                self?.hide()
            }
            hideWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    func hide(immediate: Bool = false) {
        hideWorkItem?.cancel()
        if immediate {
            alphaValue = 0
            orderOut(nil)
            return
        }
        guard alphaValue > 0.01 else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                if self?.alphaValue == 0 {
                    self?.orderOut(nil)
                }
            }
        })
    }
}
