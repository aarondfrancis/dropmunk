import AppKit
import SwiftUI

extension Bundle {
    /// The packaged app places its resources directly in Contents/Resources.
    /// Accessing SwiftPM's generated bundle there would trap at runtime.
    static var dropmunkResources: Bundle {
        main.bundleURL.pathExtension == "app" ? main : .module
    }
}

enum DropmunkBrand {
    /// Reserved for the current choice, the primary action, progress and update badges.
    static let amber = Color(red: 246 / 255, green: 184 / 255, blue: 89 / 255)
    static let amberFill = LinearGradient(
        colors: [Color(red: 248 / 255, green: 192 / 255, blue: 103 / 255), Color(red: 238 / 255, green: 163 / 255, blue: 59 / 255)],
        startPoint: .top, endPoint: .bottom
    )
    static let onAmber = Color(red: 29 / 255, green: 20 / 255, blue: 6 / 255)
    /// Links, icons and secondary actions.
    static let quiet = Color(red: 185 / 255, green: 196 / 255, blue: 223 / 255)
    /// Switches and sliders, where a white knob has to stand out from the fill.
    static let control = Color(red: 101 / 255, green: 128 / 255, blue: 196 / 255)
    static let title = Color(red: 238 / 255, green: 242 / 255, blue: 252 / 255)
    static let midnight = Color(red: 24 / 255, green: 34 / 255, blue: 60 / 255)

    // Only the chipmunk is persimmon. His colors live in MercuryWell.metal.
    static let ink = Color(red: 34 / 255, green: 12 / 255, blue: 4 / 255)
    static var backdrop: some View {
        LinearGradient(stops: [
            .init(color: Color(red: 39 / 255, green: 54 / 255, blue: 88 / 255), location: 0),
            .init(color: Color(red: 28 / 255, green: 40 / 255, blue: 69 / 255), location: 0.45),
            .init(color: Color(red: 19 / 255, green: 28 / 255, blue: 51 / 255), location: 1)
        ], startPoint: .top, endPoint: .bottom)
        .overlay(EllipticalGradient(
            colors: [Color(red: 61 / 255, green: 80 / 255, blue: 128 / 255).opacity(0.75), .clear],
            center: UnitPoint(x: 0.12, y: 0.14), endRadiusFraction: 0.6
        ))
    }

    @MainActor static let portrait = Bundle.dropmunkResources.url(forResource: "Dropmunk", withExtension: "png")
        .flatMap(NSImage.init(contentsOf:))

    static func menuBarImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.addPath(DropmunkMark().path(in: rect).cgPath)
            context.fillPath(using: .evenOdd)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Dropmunk"
        return image
    }
}

/// A single outline with three cutouts stays legible in an 18-point template image.
struct DropmunkMark: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 50, y: 4))
        path.addCurve(to: CGPoint(x: 76, y: 10), control1: CGPoint(x: 65, y: 4), control2: CGPoint(x: 72, y: 12))
        path.addCurve(to: CGPoint(x: 90, y: 26), control1: CGPoint(x: 88, y: -1), control2: CGPoint(x: 99, y: 13))
        path.addCurve(to: CGPoint(x: 96, y: 50), control1: CGPoint(x: 89, y: 29), control2: CGPoint(x: 96, y: 35))
        path.addArc(center: CGPoint(x: 50, y: 50), radius: 46, startAngle: .zero, endAngle: .degrees(180), clockwise: false)
        path.addCurve(to: CGPoint(x: 10, y: 26), control1: CGPoint(x: 4, y: 35), control2: CGPoint(x: 11, y: 29))
        path.addCurve(to: CGPoint(x: 24, y: 10), control1: CGPoint(x: 1, y: 13), control2: CGPoint(x: 12, y: -1))
        path.addCurve(to: CGPoint(x: 50, y: 4), control1: CGPoint(x: 28, y: 12), control2: CGPoint(x: 35, y: 4))
        path.closeSubpath()
        for x: CGFloat in [31, 50, 69] {
            let middle = x == 50
            let cut = CGRect(x: x - 5.5, y: middle ? 14 : 19, width: 11, height: middle ? 41 : 27)
            path.addRoundedRect(in: cut, cornerSize: CGSize(width: 5.5, height: 5.5))
        }
        let scale = min(rect.width, rect.height) / 100
        return path.applying(CGAffineTransform(translationX: rect.midX - 50 * scale, y: rect.midY - 50 * scale)
            .scaledBy(x: scale, y: scale))
    }

    static var silhouette: some View {
        Self().fill(style: FillStyle(eoFill: true)).aspectRatio(1, contentMode: .fit)
    }
}

/// The portrait is a still from the live Metal well. Draw the file and pointer
/// at the same scale from the small popover to the full welcome window.
struct DropmunkPortrait: View {
    var body: some View {
        GeometryReader { proxy in
            let s = min(proxy.size.width / 400, proxy.size.height / 320)
            let size = 396 * s
            ZStack {
                if let image = DropmunkBrand.portrait {
                    Image(nsImage: image).resizable().interpolation(.high)
                        .frame(width: size, height: size)
                } else {
                    DropmunkMark.silhouette
                        .foregroundStyle(DropmunkBrand.ink)
                        .frame(width: size * 0.62, height: size * 0.62)
                }
                Canvas { context, dimensions in
                    context.scaleBy(x: dimensions.width / 400, y: dimensions.height / 320)
                    context.translateBy(x: -60, y: -62)
                    Self.drawFile(in: &context)
                }
                .frame(width: 400 * s, height: 320 * s)
            }
            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .accessibilityHidden(true)
    }

    private static func drawFile(in context: inout GraphicsContext) {
        var paper = Path()
        paper.move(to: CGPoint(x: 409, y: 140))
        paper.addQuadCurve(to: CGPoint(x: 413, y: 140), control: CGPoint(x: 411, y: 138))
        paper.addLine(to: CGPoint(x: 443, y: 174))
        paper.addLine(to: CGPoint(x: 441, y: 192))
        paper.addLine(to: CGPoint(x: 404, y: 225))
        paper.addCurve(to: CGPoint(x: 373, y: 268), control1: CGPoint(x: 393, y: 234), control2: CGPoint(x: 381, y: 247))
        paper.addCurve(to: CGPoint(x: 329, y: 242), control1: CGPoint(x: 364, y: 254), control2: CGPoint(x: 350, y: 244))
        paper.addCurve(to: CGPoint(x: 365, y: 180), control1: CGPoint(x: 333, y: 217), control2: CGPoint(x: 346, y: 196))
        paper.closeSubpath()

        let cream = Color(red: 1, green: 0.92, blue: 0.84)
        let fold = Color(red: 0.92, green: 0.62, blue: 0.42)
        context.drawLayer { layer in
            layer.addFilter(.shadow(color: DropmunkBrand.ink.opacity(0.31), radius: 7, x: 5, y: 6))
            layer.fill(paper, with: .linearGradient(Gradient(stops: [
                .init(color: .white, location: 0), .init(color: cream, location: 0.44),
                .init(color: .white, location: 0.57), .init(color: fold, location: 0.74),
                .init(color: cream, location: 1)
            ]), startPoint: CGPoint(x: 431, y: 161), endPoint: CGPoint(x: 350, y: 231)))
        }
        var corner = Path()
        corner.move(to: CGPoint(x: 443, y: 174))
        corner.addLine(to: CGPoint(x: 432, y: 183))
        corner.addLine(to: CGPoint(x: 441, y: 192))
        corner.closeSubpath()
        context.fill(corner, with: .color(cream))
        context.stroke(corner, with: .color(fold), lineWidth: 0.7)

        var lines = Path()
        lines.move(to: CGPoint(x: 399, y: 164))
        lines.addLine(to: CGPoint(x: 423, y: 192))
        lines.move(to: CGPoint(x: 391, y: 171))
        lines.addLine(to: CGPoint(x: 415, y: 199))
        lines.move(to: CGPoint(x: 383, y: 178))
        lines.addLine(to: CGPoint(x: 399, y: 197))
        context.stroke(lines, with: .color(.brown.opacity(0.64)), style: StrokeStyle(lineWidth: 2.4, lineCap: .round))

        var lip = Path()
        lip.move(to: CGPoint(x: 329, y: 242))
        lip.addCurve(to: CGPoint(x: 373, y: 268), control1: CGPoint(x: 350, y: 244), control2: CGPoint(x: 364, y: 254))
        context.stroke(lip, with: .color(cream), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))

        var pointer = Path()
        pointer.addLines([CGPoint(x: 414, y: 149), CGPoint(x: 414, y: 170), CGPoint(x: 419, y: 165), CGPoint(x: 423, y: 173),
                          CGPoint(x: 427, y: 171), CGPoint(x: 423, y: 164), CGPoint(x: 430, y: 164)])
        pointer.closeSubpath()
        context.drawLayer { layer in
            layer.addFilter(.shadow(color: .black.opacity(0.32), radius: 1.8, y: 1))
            layer.fill(pointer, with: .color(.black))
            layer.stroke(pointer, with: .color(.white), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
        }
    }
}
