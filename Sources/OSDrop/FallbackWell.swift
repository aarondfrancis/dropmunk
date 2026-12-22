import AppKit
import SwiftUI

/// Drawn with AppKit when Metal is unavailable. It never animates and leaves
/// input, drops and accessibility to the MercuryWellView underneath it.
@MainActor
final class FallbackWell: NSView {
    struct State: Equatable {
        var active = false
        var failed = false
        /// Nil when no upload is running.
        var progress: Double?
    }

    var state = State() { didSet { if state != oldValue { needsDisplay = true } } }
    /// The resting artwork's frame inside the well, matching the Metal version.
    var artwork: (() -> CGRect)?

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        var frame = artwork?() ?? bounds
        frame.origin.y = bounds.height - frame.maxY
        let side = min(frame.width, frame.height)
        let mark = frame.insetBy(dx: side * 0.2, dy: side * 0.2)
        let path = DropmunkMark().path(in: mark).cgPath
        let edge = state.failed ? NSColor.systemRed : NSColor(state.active ? DropmunkBrand.amber : DropmunkBrand.quiet)

        context.addPath(path)
        context.setFillColor(NSColor(DropmunkBrand.midnight).withAlphaComponent(0.85).cgColor)
        context.fillPath(using: .evenOdd)
        context.addPath(path)
        context.setStrokeColor(edge.cgColor)
        context.setLineWidth(state.active || state.failed ? 2.5 : 1.5)
        context.strokePath()

        guard let progress = state.progress else { return }
        let ring = frame.insetBy(dx: side * 0.1, dy: side * 0.1)
        context.setLineWidth(3)
        context.setLineCap(.round)
        context.setStrokeColor(NSColor(DropmunkBrand.quiet).withAlphaComponent(0.35).cgColor)
        context.strokeEllipse(in: ring)
        context.setStrokeColor(NSColor(DropmunkBrand.amber).cgColor)
        context.addArc(center: CGPoint(x: ring.midX, y: ring.midY), radius: ring.width / 2,
                       startAngle: -.pi / 2, endAngle: -.pi / 2 + 2 * .pi * progress, clockwise: false)
        context.strokePath()
    }
}
