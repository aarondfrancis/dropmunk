import Accelerate
import AppKit
import SwiftUI
import XCTest
import OSDropCore
@testable import OSDrop

/// Check that the real views stay legible, then optionally export store captures.
/// Nothing here reads the user's drop history, Keychain, or desktop pixels.
final class GalleryTests: XCTestCase {
    /// Optional offline capture using the app's Metal pipeline and HUD.
    @MainActor
    func testChewPreview() throws {
        guard let path = ProcessInfo.processInfo.environment["DROPMUNK_CHEW_DIR"] else { return }
        _ = NSApplication.shared
        let shader = try WellSnapshot(side: 832)
        let cursor = NSCursor.arrow.image
        for frame in 0..<264 {
            try autoreleasepool {
                let t = CGFloat(frame) / 60
                func ease(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
                    let f = min(1, max(0, (t - a) / (b - a)))
                    return f * f * (3 - 2 * f)
                }
                let drag = ease(0.42, 1.13)
                let progress = ease(1.2, 3.29)
                let upload = ease(1.2, 1.38) - ease(3.3, 3.6)
                let state = MercuryUniforms(
                    cursor: SIMD2(-0.93, -0.81) * Float(1 - drag),
                    time: Float(t), phase: Float(t * 3),
                    drag: Float(ease(0.83, 1.13) - ease(1.2, 1.4)),
                    upload: Float(upload), progress: Float(progress),
                    pulse: t < 3.3 ? 0 : max(0, 1 - Float(t - 3.3) * 1.12),
                    watching: Float(ease(0.34, 0.65) - ease(0.88, 1.12)),
                    tuck: t < 1.2 ? 0 : max(0, 1 - Float(t - 1.2) / MercuryWellView.chewDuration)
                )
                let face = try shader.image(state)
                let x = 17 + 227 * drag
                let y = 306 - 47 * drag - 54 * sin(drag * .pi)
                let scene = ZStack {
                    GalleryWallpaper(dark: true)
                    Image(decorative: face, scale: 2).position(x: 260, y: 192)
                    if t < 1.2 {
                        Image(systemName: "doc.fill").font(.system(size: 54)).foregroundStyle(.white)
                            .overlay {
                                Text("PDF").font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(.white).padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(.red, in: RoundedRectangle(cornerRadius: 4)).offset(y: 8)
                            }.shadow(color: .black.opacity(0.4), radius: 5, y: 4)
                            .position(x: x + 9, y: y + 14).opacity(ease(0.35, 0.51))
                        WhisperPillView(text: "Drop to Inbox", meta: "", kind: .drag(allowed: true), corner: .topRight)
                            .position(x: 260, y: 385).opacity(ease(0.47, 0.72))
                    } else if t < 3.3 {
                        WhisperPillView(text: "Coffee shop.pdf", meta: "\(Int(progress * 100))%",
                                        kind: .uploading, corner: .topRight).position(x: 260, y: 385)
                    } else {
                        WhisperPillView(text: "Upload successful", meta: "Inbox",
                                        kind: .success, corner: .topRight)
                            .opacity(1 - ease(3.96, 4.22)).position(x: 260, y: 385)
                    }
                    Image(nsImage: cursor).opacity(ease(0.35, 0.51) - ease(1.2, 1.32)).position(x: x, y: y)
                }.frame(width: 520, height: 436)
                try save(scene, to: URL(fileURLWithPath: path).appendingPathComponent("\(frame).png"))
            }
        }
    }

    /// Ordinary runs check legibility and write nothing. Set DROPMUNK_GALLERY_DIR to export too.
    @MainActor
    func testExportGallery() throws {
        _ = NSApplication.shared
        let prefs = try galleryPreferences()
        let controller = SettingsController(preferences: prefs, uploader: DropUploader())
        let screen = FakeScreen(id: 9001, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let well = DisplayWell(displayID: 9001, screen: screen, preferences: prefs, wallpaperSource: { _ in nil })
        defer { well.remove() }
        for scale in [CGFloat(1), 2] {
            try checkLegibility(controller, well: well, scale: scale)
        }

        guard let path = ProcessInfo.processInfo.environment["DROPMUNK_GALLERY_DIR"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let shader = try WellSnapshot(side: 512)
        let normal = try pickerImage(controller.destinationChoices, down: 0)
        let selected = try pickerImage(controller.destinationChoices, down: 2)
        let arrow = NSCursor.arrow.image
        for (name, tab) in [("destination", SettingsController.Tab.destination), ("drops", .recent), ("appearance", .appearance)] {
            controller.selectedTab = tab
            let settings = try capture(
                SettingsPopoverView(controller: controller, well: well).environment(\.controlActiveState, .key),
                size: CGSize(width: PopoverTheme.width, height: PopoverTheme.height), appearance: .darkAqua
            )
            let state = tab == .recent ? MercuryUniforms(upload: 1, progress: 0.68) : MercuryUniforms()
            let portrait = try shader.image(state)
            for dark in [false, true] {
                let scene = ZStack {
                    GalleryWallpaper(dark: dark)
                    Image(nsImage: settings)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.17)))
                        .shadow(color: .black.opacity(0.35), radius: 20, y: 8)
                        .position(x: 210, y: 304)
                    Image(decorative: portrait, scale: 1).resizable()
                        .frame(width: 206, height: 206).position(x: 495, y: 157)
                }.frame(width: 604, height: 608)
                try save(scene, to: directory.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
            }
        }
        try save(WelcomeView(choose: { _ in }, dismiss: {}), to: directory.appendingPathComponent("welcome.png"))
        let awake = try shader.image(MercuryUniforms(drag: 1))
        for dark in [false, true] {
            let scene = ZStack {
                GalleryWallpaper(dark: dark)
                Image(decorative: awake, scale: 1).resizable()
                    .frame(width: 192, height: 192).position(x: 180, y: 95)
                Image(nsImage: selected).position(x: 180, y: 237)
                Image(nsImage: arrow).position(x: 169, y: 228)
            }.frame(width: 360, height: 362)
            try save(scene, to: directory.appendingPathComponent("choose-\(dark ? "dark" : "light").png"), scale: 3)
        }
        try renderDemo(shader, normal: normal, selected: selected, in: directory)
    }

    @MainActor
    private func galleryPreferences() throws -> DropPreferences {
        let suite = "Dropmunk.gallery.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let prefs = DropPreferences(defaults: defaults, keychain: InMemorySecretStore())
        let home = "https://home.example.com"
        let account = OSAccountSnapshot(
            userName: "Alex", userEmail: "alex@example.com", workspaceName: "HomeOS",
            destinations: [
                .init(id: "inbox", name: "Inbox", endpoint: home + "/api/drops", maxBytes: 104_857_600),
                .init(id: "finance.receipts", name: "Receipts", endpoint: home + "/api/drops/finance.receipts", maxBytes: 10_485_760)
            ], defaultDestinationID: "inbox", userID: "42"
        )
        try prefs.saveOAuthConnection(.init(baseURL: home, accessToken: "demo", revocationEndpoint: "", account: account))
        try prefs.saveWebhook(name: "Photo archive", endpoint: "https://images.example.com/drop", signingKey: "")
        try prefs.saveWebhook(name: "Project files", endpoint: "https://files.example.com/drop", signingKey: "")
        let examples: [(String, Int64, Int, TimeInterval)] = [
            ("Sunset.jpg", 1_429_000, 2, 7800), ("Project notes.md", 4200, 3, 4260),
            ("Dashboard.png", 457_000, 0, 2160), ("Train ticket.pdf", 882_000, 1, 1140),
            ("Coffee shop.pdf", 236_000, 1, 122), ("Interview.mov", 39_600_000, 3, 4)
        ]
        for (file, bytes, target, age) in examples {
            let destination = prefs.destinations[target]
            prefs.addOrUpdateDrop(DropRecord(
                filename: file, byteSize: bytes, fileExtension: (file as NSString).pathExtension,
                routeLabel: destination.name, timestamp: Date().addingTimeInterval(-age),
                status: age == 4 ? .uploading : .delivered, sourceLabel: destination.source
            ))
        }
        return prefs
    }

    /// Dropmunk always uses its midnight palette, so a light system must not change
    /// its text. Each sampled region needs text at 4.5:1 contrast.
    @MainActor
    private func checkLegibility(_ controller: SettingsController, well: DisplayWell, scale: CGFloat) throws {
        defer { controller.selectedTab = .destination }
        let size = CGSize(width: PopoverTheme.width, height: PopoverTheme.height)
        // The Updates tab checks for a release when it appears, so leave it out.
        for tab in [SettingsController.Tab.destination, .recent, .appearance] {
            controller.selectedTab = tab
            try checkAppearances("\(tab.rawValue) settings at \(scale)×", size: size, scale: scale, regions: [
                "header": CGRect(x: 0, y: 0, width: size.width, height: 44),
                "tabs": CGRect(x: 0, y: 44, width: size.width, height: 28),
                "content": CGRect(x: 0, y: 86, width: size.width, height: size.height - 122),
                "Quit": CGRect(x: size.width - 44, y: size.height - 34, width: 36, height: 34),
                "footer hint": CGRect(x: 0, y: size.height - 34, width: 200, height: 34)
            ]) {
                SettingsPopoverView(controller: controller, well: well).environment(\.controlActiveState, .key)
            }
        }
        try checkAppearances("Welcome at \(scale)×", size: CGSize(width: 520, height: 644), scale: scale, regions: [
            "title": CGRect(x: 100, y: 364, width: 320, height: 40),
            "introduction": CGRect(x: 80, y: 410, width: 360, height: 45),
            "main button": CGRect(x: 185, y: 482, width: 150, height: 40),
            "other choices": CGRect(x: 120, y: 540, width: 280, height: 22),
            "footer": CGRect(x: 0, y: 604, width: 520, height: 30)
        ]) { WelcomeView(choose: { _ in }, dismiss: {}) }

        // These float over the desktop, so check them against both wallpapers.
        let choices = controller.destinationChoices
        for dark in [false, true] {
            let picker = try pickerImage(choices, down: 2, appearance: dark ? .darkAqua : .aqua, scale: scale)
            let inset = DestinationStackLayout.inset, step = DestinationStackLayout.height + DestinationStackLayout.gap
            var names: [String: CGRect] = [:], sources: [String: CGRect] = [:]
            for (index, choice) in choices.enumerated() {
                // Check each end of the row, so a legible source can't hide an illegible name.
                let y = inset + CGFloat(index) * step + 4, height = DestinationStackLayout.height - 8
                names[choice.title + " name"] = CGRect(x: inset + 33, y: y, width: 30, height: height)
                sources[choice.title + " source"] = CGRect(x: picker.size.width - inset - 52, y: y, width: 40, height: height)
            }
            let scene = ZStack { GalleryWallpaper(dark: dark); Image(nsImage: picker) }
                .frame(width: picker.size.width, height: picker.size.height)
            let name = "Destination picker on a \(dark ? "dark" : "light") desktop at \(scale)×"
            let pixels = try Pixels(rendered(scene, scale: scale), size: picker.size, scale: scale)
            checkContrast(pixels, in: names, name: name)
            checkContrast(pixels, in: sources, name: name)
        }
    }

    @MainActor
    private func checkAppearances(
        _ name: String, size: CGSize, scale: CGFloat, regions: [String: CGRect],
        view: () -> some View
    ) throws {
        let images = try [NSAppearance.Name.aqua, .darkAqua].map { appearance in
            let image = try capture(view(), size: size, appearance: appearance, scale: scale)
            let bitmap = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            let pixels = try Pixels(bitmap, size: size, scale: scale)
            checkContrast(pixels, in: regions, name: "\(name) in \(appearance.rawValue)")
            return pixels
        }
        XCTAssertLessThan(images[0].changedShare(from: images[1]), 0.005,
                          "\(name) should look the same in a light system appearance")
    }

    private func checkContrast(_ pixels: Pixels, in regions: [String: CGRect], minimum: Float = 4.5, name: String) {
        for (region, rect) in regions {
            XCTAssertGreaterThan(pixels.legibleShare(in: rect, minimum: minimum), 0.01, "\(name): \(region) has no legible text")
        }
    }

    @MainActor
    private func pickerImage(
        _ choices: [DestinationChoice], down: Int, appearance: NSAppearance.Name? = nil, scale: CGFloat = 2
    ) throws -> NSImage {
        let picker = DestinationPicker(
            choices: choices, anchor: CGRect(x: 180, y: 330, width: 180, height: 180),
            visibleFrame: CGRect(x: 0, y: 0, width: 600, height: 600)
        )
        picker.announce = { _ in }
        if let appearance { picker.appearance = NSAppearance(named: appearance) }
        for _ in 0..<down {
            picker.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: picker.windowNumber,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 125
            )))
        }
        return try capture(XCTUnwrap(picker.contentView), scale: scale)
    }

    @MainActor
    private func renderDemo(_ shader: WellSnapshot, normal: NSImage, selected: NSImage, in directory: URL) throws {
        let cursor = NSCursor.arrow.image
        let frames = directory.appendingPathComponent("frames")
        try FileManager.default.createDirectory(at: frames, withIntermediateDirectories: true)
        for frame in 0..<130 {
            try autoreleasepool {
                func ease(_ start: Int, _ end: Int) -> CGFloat {
                    let t = min(1, max(0, CGFloat(frame - start) / CGFloat(end - start)))
                    return t * t * (3 - 2 * t)
                }
                let drag = ease(0, 32)
                let pick = ease(45, 58)
                let upload = ease(68, 74) - ease(98, 103)
                let progress = ease(68, 99)
                let state = MercuryUniforms(
                    cursor: SIMD2(-0.85, -0.52) * Float(1 - drag),
                    time: Float(frame) / 20, drag: Float(ease(22, 31) - ease(66, 73)),
                    upload: Float(upload), progress: Float(progress),
                    pulse: frame < 100 ? 0 : Float(1 - ease(100, 122)),
                    watching: Float(1 - ease(22, 31) + ease(123, 129)), tuck: frame < 68 ? 0 : max(0, 1 - Float(frame - 68) / (20 * MercuryWellView.chewDuration))
                )
                let face = try shader.image(state)
                let x = 23 + 208 * drag - 42 * pick
                let y = 201 - 81 * drag + 104 * pick - sin(drag * .pi) * 44
                let scene = ZStack {
                    GalleryWallpaper(dark: true)
                    Image(decorative: face, scale: 1).resizable()
                        .frame(width: 192, height: 192).position(x: 200, y: 95)
                    if frame < 44 {
                        if frame < 26 {
                            WhisperPillView(text: "Drop to Inbox", meta: "",
                                            kind: .watching(showsShortcut: true), corner: .topRight)
                                .position(x: 200, y: 223)
                        } else {
                            WhisperPillView(text: "Release to choose a destination", meta: "",
                                            kind: .drag(allowed: true), corner: .topRight)
                                .position(x: 200, y: 204)
                        }
                        Image(systemName: "doc.fill")
                            .font(.system(size: 34)).foregroundStyle(.white)
                            .overlay {
                                Text("PDF").font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.white).padding(.horizontal, 4).padding(.vertical, 1)
                                    .background(.red, in: RoundedRectangle(cornerRadius: 3))
                                    .offset(y: 5)
                            }
                            .shadow(color: .black.opacity(0.38), radius: 3, y: 3)
                            .position(x: x + 9, y: y + 10)
                    } else if frame < 68 {
                        Image(nsImage: frame < 57 ? normal : selected).position(x: 200, y: 237)
                    } else if frame < 100 {
                        WhisperPillView(text: "Coffee shop.pdf", meta: "\(Int(progress * 100))%",
                                        kind: .uploading, corner: .topRight)
                            .position(x: 200, y: 215)
                    } else {
                        WhisperPillView(text: "Upload successful", meta: "Receipts · HomeOS",
                                        kind: .success, corner: .topRight)
                            .opacity(1 - ease(120, 129)).position(x: 200, y: 215)
                    }
                    Image(nsImage: cursor).opacity(1 - ease(68, 73)).position(x: x, y: y)
                }.frame(width: 400, height: 330)
                try save(scene, to: frames.appendingPathComponent("\(frame).png"))
            }
        }
    }

    /// Lay out in an offscreen window, which supplies the appearance. It is never shown.
    @MainActor
    private func capture(_ view: some View, size: CGSize, appearance: NSAppearance.Name, scale: CGFloat = 2) throws -> NSImage {
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size),
                            styleMask: .borderless, backing: .buffered, defer: false)
        panel.appearance = NSAppearance(named: appearance)
        let content = NSHostingView(rootView: view.environment(\.displayScale, scale))
        panel.contentView = content
        return try capture(content, scale: scale)
    }

    @MainActor
    private func capture(_ view: NSView, scale: CGFloat) throws -> NSImage {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        // Render directly at the requested resolution. Resampling changes small glyphs' contrast.
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * scale), pixelsHigh: Int(view.bounds.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(rep)
        return image
    }

    @MainActor
    private func save(_ view: some View, to url: URL, scale: CGFloat = 2) throws {
        let bitmap = NSBitmapImageRep(cgImage: try rendered(view, scale: scale))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }

    @MainActor
    private func rendered(_ view: some View, scale: CGFloat = 2) throws -> CGImage {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        return try XCTUnwrap(renderer.cgImage)
    }
}

/// Relative luminance at the captured resolution, from the top-left corner.
private struct Pixels {
    private var luminance: [Float]
    private let width: Int
    private let scale: CGFloat

    init(_ image: CGImage, size: CGSize, scale: CGFloat) throws {
        let width = Int(size.width * scale), height = Int(size.height * scale)
        XCTAssertEqual(image.width, width)
        XCTAssertEqual(image.height, height)
        self.scale = scale
        self.width = width
        luminance = [Float](repeating: 0, count: width * height)
        try luminance.withUnsafeMutableBytes { buffer in
            let format = CGImageAlphaInfo.none.rawValue | CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 32, bytesPerRow: width * 4,
                space: XCTUnwrap(CGColorSpace(name: CGColorSpace.linearGray)), bitmapInfo: format
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    func changedShare(from other: Pixels) -> Double {
        let changes = vDSP.absolute(vDSP.subtract(luminance, other.luminance))
        return share(of: changes) { $0 > 0.05 }
    }

    /// The share of a region with enough WCAG contrast against its median, the background.
    func legibleShare(in rect: CGRect, minimum: Float) -> Double {
        var values: [Float] = []
        for y in Int(rect.minY * scale)..<Int(rect.maxY * scale) {
            values += luminance[(y * width + Int(rect.minX * scale))..<(y * width + Int(rect.maxX * scale))]
        }
        vDSP.sort(&values, sortOrder: .ascending)
        let background = values[values.count / 2] + 0.05
        return share(of: values) { ($0 + 0.05) / background >= minimum }
            + share(of: vDSP.multiply(-1, values)) { background / (0.05 - $0) >= minimum }
    }

    /// Count by binary search, because a loop over every pixel is slow in debug builds.
    /// The test must hold for every value above the first one that passes.
    private func share(of values: [Float], where passes: (Float) -> Bool) -> Double {
        var sorted = values
        vDSP.sort(&sorted, sortOrder: .ascending)
        var low = 0, high = sorted.count
        while low < high {
            let middle = (low + high) / 2
            if passes(sorted[middle]) { high = middle } else { low = middle + 1 }
        }
        return Double(sorted.count - low) / Double(sorted.count)
    }
}

private struct GalleryWallpaper: View {
    let dark: Bool

    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let colors = dark
                ? [0x13152F, 0x5351AB, 0x376ACD, 0x69BBE1, 0xAD88F3, 0x573BD5, 0x291F79, 0x111631]
                : [0xFFEBCE, 0xFFAB77, 0xFF7955, 0xFFB6A2, 0xEBABCB, 0x9B9EEA, 0x768DE5, 0x3C48BA]
            let palette = colors.map {
                Color(red: Double($0 >> 16) / 255, green: Double(($0 >> 8) & 255) / 255, blue: Double($0 & 255) / 255)
            }
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .linearGradient(
                Gradient(colors: [palette[0], palette[1]]), startPoint: CGPoint(x: w * 0.75, y: 0),
                endPoint: CGPoint(x: w * 0.35, y: h * 0.9)))
            for i in 0..<6 {
                let t = CGFloat(i) / 5
                var path = Path()
                path.move(to: CGPoint(x: 0, y: h * (0.32 + 0.64 * t)))
                path.addCurve(to: CGPoint(x: w, y: h * (0.28 + 0.5 * t)),
                              control1: CGPoint(x: w * 0.40, y: h * (0.95 - 0.08 * t)),
                              control2: CGPoint(x: w * 0.68, y: h * (0.28 + 0.34 * t)))
                path.addLine(to: CGPoint(x: w, y: h))
                path.addLine(to: CGPoint(x: 0, y: h))
                path.closeSubpath()
                context.fill(path, with: .linearGradient(
                    Gradient(colors: [palette[i + 1], palette[i + 2]]),
                    startPoint: CGPoint(x: w, y: 0), endPoint: CGPoint(x: 0, y: h)))
            }
        }
    }
}
