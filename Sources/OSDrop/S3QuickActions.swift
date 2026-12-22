import AppKit
import SwiftUI
import OSDropCore

enum S3QuickLink: Hashable {
    case publicLink
    case temporary(S3Expiry)

    var expiry: S3Expiry? {
        if case .temporary(let duration) = self { return duration }
        return nil
    }

    var label: String {
        expiry.map { "Copy link that expires in \($0.label)" } ?? "Copy public link"
    }
}

private struct QuickLinkPills: View {
    let links: [S3QuickLink]
    let select: (S3QuickLink) -> Void
    let hover: (Bool) -> Void
    @State private var highlighted: S3QuickLink?

    var body: some View {
        HStack(spacing: DestinationStackLayout.gap) {
            ForEach(links, id: \.self) { link in
                Button { select(link) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: link == .publicLink ? "globe" : "link")
                            .foregroundStyle(highlighted == link ? DropmunkBrand.amber : DropmunkBrand.quiet)
                        Text(link.expiry?.shortLabel ?? "Public")
                            .foregroundStyle(.white.opacity(0.95))
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(WhisperCapsule(highlighted: highlighted == link))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(link.label)
                .help(link.label)
                .onHover { inside in
                    if inside { highlighted = link }
                    else if highlighted == link { highlighted = nil }
                }
            }
        }
        .fixedSize()
        .onHover(perform: hover)
        .environment(\.colorScheme, .dark)
    }
}

private final class QuickLinkHostingView: NSHostingView<QuickLinkPills> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Only the buttons receive mouse events. The success message and its shadow stay click-through.
@MainActor
final class S3QuickActionsPanel: NSPanel {
    let links: [S3QuickLink]
    private let copyLink: (S3QuickLink) -> Void

    init(publicLink: Bool, message: CGRect, corner: DropCorner, visibleFrame: CGRect,
         hover: @escaping (Bool) -> Void, copy: @escaping (S3QuickLink) -> Void) {
        links = (publicLink ? [.publicLink] : []) + [.temporary(.quarterHour), .temporary(.sixHours), .temporary(.day)]
        copyLink = copy
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let hosting = QuickLinkHostingView(rootView: QuickLinkPills(
            links: links, select: { [weak self] in self?.select($0) }, hover: hover
        ))
        let size = hosting.fittingSize
        let bounds = visibleFrame.insetBy(dx: 12, dy: 12)
        let x = corner.isRight ? message.maxX - size.width : message.minX
        let y = corner.isTop ? message.minY - DestinationStackLayout.gap - size.height
                             : message.maxY + DestinationStackLayout.gap
        let origin = CGPoint(x: min(max(x, bounds.minX), bounds.maxX - size.width),
                             y: min(max(y, bounds.minY), bounds.maxY - size.height))
        setFrame(CGRect(origin: origin, size: size), display: false)
        contentView = hosting
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func select(_ link: S3QuickLink) {
        guard isVisible, links.contains(link) else { return }
        copyLink(link)
    }
}
