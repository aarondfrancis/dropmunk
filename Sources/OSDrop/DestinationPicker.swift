import AppKit
import SwiftUI
import OSDropCore

/// Both pickers carry display labels and scoped IDs, never URL paths or tokens.
struct DestinationChoice: Equatable {
    let id: DropDestinationID
    let name: String
    let source: String
    let isDefault: Bool

    var title: String { "\(name) · \(source)" }
}

extension SettingsController {
    var destinationChoices: [DestinationChoice] {
        let targets = preferences.destinations.filter { isReady($0) }
        let titles = targets.map { $0.name + " · " + $0.source }
        let counts = Dictionary(grouping: titles, by: { $0.lowercased() })
        return zip(targets, titles).map { target, label in
            var source = target.source
            if (counts[label.lowercased()]?.count ?? 0) > 1 {
                switch target.authMode {
                case .customWebhook: source += " · Webhook"
                case .laravelOS: source += " · Server"
                case .s3: source += " · S3"
                }
            }
            return DestinationChoice(
                id: target.id, name: target.name, source: source,
                isDefault: target.id == preferences.defaultDestinationID
            )
        }
    }
}

/// Geometry is in screen points. Only the transparent shadow inset can cross the visible frame.
struct DestinationStackLayout {
    static let height: CGFloat = 30
    static let gap: CGFloat = 5
    static let inset: CGFloat = 18

    let frame: CGRect
    let rows: Int

    init(choices: [DestinationChoice], anchor: CGRect, visibleFrame: CGRect) {
        let bounds = visibleFrame.insetBy(dx: 12, dy: 12)
        let nameFont = NSFont.systemFont(ofSize: 12, weight: .medium)
        let sourceFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        let widest = choices.reduce(CGFloat(0)) { width, choice in
            let name = (choice.name as NSString).size(withAttributes: [.font: nameFont]).width
            let source = (choice.source as NSString).size(withAttributes: [.font: sourceFont]).width
            return max(width, name + source + 64)
        }
        let width = min(bounds.width, max(180, min(ceil(widest), 360)))
        // The well's window includes clear space around the ears and feedback ring.
        let clearance = anchor.height * 0.34 + 9
        let below = anchor.midY - clearance - bounds.minY
        let above = bounds.maxY - anchor.midY - clearance
        let step = Self.height + Self.gap
        let wanted = min(8, choices.count)
        let down = below >= CGFloat(wanted) * step - Self.gap || below >= above
        let available = down ? below : above
        rows = max(1, min(wanted, Int((available + Self.gap) / step)))
        let height = CGFloat(rows) * step - Self.gap
        let x = min(max(anchor.midX - width / 2, bounds.minX), bounds.maxX - width)
        let y = down ? anchor.midY - clearance - height : anchor.midY + clearance
        let rect = CGRect(x: round(x), y: round(min(max(y, bounds.minY), bounds.maxY - height)),
                          width: width, height: height)
        frame = rect.insetBy(dx: -Self.inset, dy: -Self.inset)
    }
}

@MainActor
private final class DestinationFocus: ObservableObject {
    @Published var keyboard: Int?
    @Published var hovered: Int?
    var active: Int? { keyboard ?? hovered }
}

private struct DestinationPills: View {
    let choices: [DestinationChoice]
    let layout: DestinationStackLayout
    @ObservedObject var focus: DestinationFocus
    let select: (Int) -> Void
    let cancel: () -> Void

    var body: some View {
        Group {
            if choices.count > layout.rows {
                ScrollViewReader { reader in
                    ScrollView(.vertical) { rows }
                        .scrollIndicators(.hidden)
                        .onChange(of: focus.keyboard) { _, index in
                            if let index { reader.scrollTo(index) }
                        }
                }
            } else {
                rows
            }
        }
        .shadow(color: .black.opacity(0.28), radius: 8, y: 2)
        .padding(DestinationStackLayout.inset)
        .background(Color.clear.contentShape(Rectangle()).onTapGesture(perform: cancel))
        .environment(\.colorScheme, .dark)
    }

    private var rows: some View {
        VStack(spacing: DestinationStackLayout.gap) {
            ForEach(choices.indices, id: \.self) { index in
                let choice = choices[index]
                Button { select(index) } label: {
                    HStack(spacing: 7) {
                        Group {
                            if choice.isDefault {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 13, weight: .medium))
                            } else {
                                Circle().frame(width: 6, height: 6)
                            }
                        }
                        .foregroundStyle(choice.isDefault ? DropmunkBrand.amber : DropmunkBrand.quiet)
                        .frame(width: 14)
                        Text(choice.name)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.95))
                        Spacer(minLength: 0)
                        Text(choice.source)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(focus.active == index ? PopoverTheme.textPrimary : DropmunkBrand.quiet)
                    }
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 12)
                    .frame(height: DestinationStackLayout.height)
                    .background(WhisperCapsule(highlighted: focus.active == index))
                    .contentShape(Capsule(style: .circular))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(choice.title)
                .accessibilityValue(choice.isDefault ? "Default destination" : "")
                .accessibilityAddTraits(focus.active == index ? .isSelected : [])
                .help(choice.title)
                .onHover { inside in
                    if inside { focus.hovered = index }
                    else if focus.hovered == index { focus.hovered = nil }
                }
                .id(index)
            }
        }
    }
}

/// One short-lived panel per drop. Finish tracking before returning to AppKit so
/// cancellation cannot acknowledge a drag or write an unassigned history entry.
@MainActor
final class DestinationPicker: NSPanel {
    let choices: [DestinationChoice]
    let layout: DestinationStackLayout
    private let focus = DestinationFocus()
    private var tracking = false
    private var waitingForEvent = false
    private(set) var selection: DropDestinationID?
    var highlightedIndex: Int? { focus.active }
    /// Arrow keys move a highlight, not the system focus, so speak each choice.
    var announce: @MainActor (String) -> Void = { AccessibilityAnnouncement.post($0) }

    init(choices: [DestinationChoice], anchor: CGRect, visibleFrame: CGRect) {
        self.choices = choices
        layout = DestinationStackLayout(choices: choices, anchor: anchor, visibleFrame: visibleFrame)
        super.init(contentRect: layout.frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        title = "Send this drop to…"
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isFloatingPanel = true
        hidesOnDeactivate = false
        acceptsMouseMovedEvents = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        let hosting = NSHostingView(rootView: DestinationPills(
            choices: choices, layout: layout, focus: focus,
            select: { [weak self] in self?.select($0) },
            cancel: { [weak self] in self?.cancel() }
        ))
        hosting.sizingOptions = []
        contentView = hosting
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func choose() -> DropDestinationID? {
        guard !tracking, !choices.isEmpty, NSApp.modalWindow == nil else { return nil }
        tracking = true
        selection = nil
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let outside = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel() }
        }
        defer {
            if let outside { NSEvent.removeMonitor(outside) }
            tracking = false
            orderOut(nil)
        }
        makeKeyAndOrderFront(nil)
        // Modal sessions filter clicks on the source well. Track like a menu
        // instead, sleeping between events and dismissing on the first outside click.
        while tracking {
            autoreleasepool {
                waitingForEvent = true
                let next = NSApp.nextEvent(matching: .any, until: .distantFuture, inMode: .eventTracking, dequeue: true)
                waitingForEvent = false
                guard tracking, let event = next else { tracking = false; return }
                if event.type == .rightMouseDown || event.type == .otherMouseDown
                    || (event.type == .leftMouseDown && event.window !== self) {
                    cancel()
                    return
                }
                NSApp.sendEvent(event)
                NSApp.updateWindows()
            }
        }
        return selection
    }

    func cancel() {
        guard tracking else { return }
        tracking = false
        // Global clicks and display notifications arrive while nextEvent is waiting.
        if waitingForEvent, let wake = NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: windowNumber, context: nil, subtype: 0, data1: 0, data2: 0
        ) {
            NSApp.postEvent(wake, atStart: true)
        }
    }

    override func resignKey() {
        super.resignKey()
        cancel()
    }

    override func cancelOperation(_ sender: Any?) { cancel() }

    private func select(_ index: Int) {
        guard choices.indices.contains(index) else { return }
        selection = choices[index].id
        cancel()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .mouseMoved || event.type == .scrollWheel, focus.keyboard != nil {
            focus.keyboard = nil
        }
        if event.type == .keyDown, !choices.isEmpty, event.modifierFlags.isDisjoint(with: [.command, .control]) {
            switch event.keyCode {
            case 53: cancel() // Escape
            case 36, 76, 49: // Return, keypad Enter, Space
                if let index = focus.active { select(index) }
            case 125, 126, 48: // Down, Up, Tab
                let down = event.keyCode == 125 || (event.keyCode == 48 && !event.modifierFlags.contains(.shift))
                let next = (focus.active ?? (down ? -1 : choices.count)) + (down ? 1 : -1)
                let index = (next + choices.count) % choices.count
                focus.keyboard = index
                let choice = choices[index]
                announce("\(choice.title)\(choice.isDefault ? ", default" : ""), \(index + 1) of \(choices.count)")
            default: super.sendEvent(event)
            }
            return
        }
        super.sendEvent(event)
    }
}
