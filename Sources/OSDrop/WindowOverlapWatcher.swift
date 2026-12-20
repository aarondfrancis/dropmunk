import AppKit

/// AppKit supplies the region on the main actor. Copy and filter the window
/// list off that actor, with at most one scan running and one pending.
@MainActor
final class WindowOverlapWatcher {
    struct Window: Equatable, Sendable {
        let id: Int
        let bounds: CGRect
    }

    typealias ReadWindows = @Sendable (CGRect) async -> [Window]?
    private let readWindows: ReadWindows
    var onChange: (() -> Void)?
    private var timer: Timer?
    private var region: CGRect?
    private var previous: [Window]?
    private var generation: UInt64 = 0
    private var scanning = false
    private var pending = false
    private var lastMotion: CFTimeInterval = 0
    private var lastScan: CFTimeInterval = 0

    init(readWindows: @escaping ReadWindows = { WindowOverlapWatcher.windows(overlapping: $0) }) {
        self.readWindows = readWindows
    }

    func watch(_ frame: CGRect?) {
        let next = frame.flatMap { frame -> CGRect? in
            guard let primary = NSScreen.screens.first else { return nil }
            return CGRect(
                x: frame.minX, y: primary.frame.maxY - frame.maxY, width: frame.width, height: frame.height
            ).insetBy(dx: -36, dy: -36)
        }
        guard next != region else { return }
        generation &+= 1
        region = next
        previous = nil
        pending = false
        timer?.invalidate()
        timer = nil
        guard next != nil else { return }

        scan()
        // Workspace events and drags handle interactive changes. This catches
        // geometry changes with no corresponding mouse or workspace event.
        let fallback = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.scan() }
        }
        fallback.tolerance = 0.5
        timer = fallback
    }

    func scan(duringDrag: Bool = false) {
        guard let region else { return }
        let now = CACurrentMediaTime()
        if duringDrag {
            let interval: CFTimeInterval = now - lastMotion < 0.25 ? 1 / 80 : 1 / 15
            if now - lastScan < interval { return }
        }
        guard !scanning else {
            pending = true
            return
        }
        lastScan = now
        scanning = true
        let stamp = generation
        Task { [weak self, readWindows] in
            let windows = await Task.detached(priority: duringDrag ? .userInitiated : .utility) {
                await readWindows(region)
            }.value
            guard let self else { return }
            self.scanning = false
            if stamp == self.generation, let windows {
                let changed = self.previous != nil && windows != self.previous
                self.previous = windows
                if changed {
                    self.lastMotion = CACurrentMediaTime()
                    self.onChange?()
                }
            }
            if self.pending {
                self.pending = false
                self.scan()
            }
        }
    }

    private nonisolated static func windows(overlapping region: CGRect) -> [Window]? {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return nil }

        let ownPID = Int(getpid())
        let draggingLayer = Int(CGWindowLevelForKey(.draggingWindow))
        // Preserve front-to-back order so a change in stacking also refreshes the well.
        return list.compactMap { info in
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            guard info[kCGWindowOwnerPID as String] as? Int != ownPID,
                  layer >= 0, layer < draggingLayer,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let id = info[kCGWindowNumber as String] as? Int,
                  let value = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: value),
                  bounds.intersects(region) else { return nil }
            return Window(id: id, bounds: bounds)
        }
    }
}
