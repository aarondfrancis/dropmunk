import AppKit

/// All displays share one timer and one window-list read. Only a well whose
/// overlapping windows changed needs a new snapshot.
@MainActor
final class WindowOverlapWatcher {
    struct Window: Equatable, Sendable {
        let id: Int
        let bounds: CGRect
    }

    typealias ReadWindows = @Sendable () async -> [Window]?
    private let readWindows: ReadWindows
    var onChange: ((CGDirectDisplayID) -> Void)?
    private var timer: Timer?
    private var regions: [CGDirectDisplayID: CGRect] = [:]
    private var previous: [CGDirectDisplayID: [Window]] = [:]
    private var generation: UInt64 = 0
    private var scanning = false
    private var pending = false
    private var lastMotion: CFTimeInterval = 0
    private var lastScan: CFTimeInterval = 0

    init(readWindows: @escaping ReadWindows = { WindowOverlapWatcher.windows() }) {
        self.readWindows = readWindows
    }

    func watch(_ frames: [CGDirectDisplayID: CGRect]) {
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        let next = frames.mapValues { frame in
            CGRect(x: frame.minX, y: primaryTop - frame.maxY, width: frame.width, height: frame.height)
                .insetBy(dx: -36, dy: -36)
        }
        guard next != regions else { return }
        generation &+= 1
        previous = previous.filter { next[$0.key] == regions[$0.key] }
        regions = next
        pending = false
        guard !regions.isEmpty else {
            timer?.invalidate()
            timer = nil
            return
        }

        scan()
        guard timer == nil else { return }
        // Workspace events and drags handle interactive changes. This catches
        // geometry changes with no corresponding mouse or workspace event.
        let fallback = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.scan() }
        }
        fallback.tolerance = 0.5
        timer = fallback
    }

    func scan(duringDrag: Bool = false) {
        guard !regions.isEmpty else { return }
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
        Task { [weak self, readWindows, regions] in
            let result = await Task.detached(priority: duringDrag ? .userInitiated : .utility) {
                await readWindows().map { windows in
                    regions.mapValues { region in windows.filter { $0.bounds.intersects(region) } }
                }
            }.value
            guard let self else { return }
            self.scanning = false
            if stamp == self.generation, let result {
                let changed = result.keys.filter { self.previous[$0] != nil && self.previous[$0] != result[$0] }
                self.previous = result
                for displayID in changed {
                    self.lastMotion = CACurrentMediaTime()
                    self.onChange?(displayID)
                }
            }
            if self.pending {
                self.pending = false
                self.scan()
            }
        }
    }

    private nonisolated static func windows() -> [Window]? {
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
                  let bounds = CGRect(dictionaryRepresentation: value) else { return nil }
            return Window(id: id, bounds: bounds)
        }
    }
}
