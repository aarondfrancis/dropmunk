import AppKit

/// A horizontal trackpad gesture can arrive before AppKit reports a new Space.
/// The workspace notification also covers keyboard switches and gestures the OS consumes.
@MainActor
final class SpaceTransition {
    var onBegin: (() -> Void)?
    var onSettle: (() -> Void)?
    var isActive: Bool { timer != nil }

    private var timer: Timer?
    private var origin: (count: Int, point: CGPoint)?
    private var swiping = false

    // The system may take over the gesture or cancel it without an end event.
    // A confirmed Space change shortens this fallback to the settling delay below.
    private let swipeTimeout: TimeInterval = 0.8

    func observe(_ event: NSEvent) {
        if event.type == .swipe {
            if !isActive && abs(event.deltaX) > abs(event.deltaY) { holdGlass(for: swipeTimeout) }
            return
        }
        guard event.type == .gesture else { return }
        let touches = event.touches(matching: .touching, in: nil)
        guard touches.count >= 3 else { return resetTouches() }
        var count = 0
        var center = CGPoint.zero
        for touch in touches where touch.type == .indirect && !touch.isResting {
            if touch.phase == .began { origin = nil }
            count += 1
            center.x += touch.normalizedPosition.x
            center.y += touch.normalizedPosition.y
        }
        if count > 0 {
            center.x /= CGFloat(count)
            center.y /= CGFloat(count)
        }
        updateTouches(count: count, center: center)
    }

    func updateTouches(count: Int, center: CGPoint) {
        guard count >= 3 else { return resetTouches() }
        // Adding or lifting a finger shifts the center even without movement.
        guard let origin, origin.count == count else {
            self.origin = (count, center)
            return
        }
        let dx = abs(center.x - origin.point.x)
        let dy = abs(center.y - origin.point.y)
        guard swiping || (dx > 0.015 && dx > dy * 1.5) else { return }
        swiping = true
        holdGlass(for: swipeTimeout)
    }

    private func resetTouches() {
        origin = nil
        swiping = false
    }

    func spaceChanged() {
        resetTouches()
        holdGlass(for: 0.12)
    }

    private func holdGlass(for interval: TimeInterval) {
        if let timer {
            timer.fireDate = Date(timeIntervalSinceNow: interval)
            return
        }
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cancel()
                self?.onSettle?()
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        onBegin?()
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        resetTouches()
    }
}
