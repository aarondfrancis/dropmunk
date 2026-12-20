#!/usr/bin/env swift
// Generates a multi-representation Retina TIFF background for the OS Drop macOS DMG:
//   - Directory 0:  660 x 400 at  72 DPI (sRGB)
//   - Directory 1: 1320 x 800 at 144 DPI (sRGB)
//
// Matches the 660 x 428 Finder DMG window (400pt content + 28pt title bar) with icons at
// (180, 182) and (480, 182) in top-left Finder coordinates. The mid-tone silver-slate band
// behind Finder's icon labels (y ≈ 248–272) keeps both Light Mode (black) and Dark Mode
// (white) Finder labels legible.
import AppKit
import CoreGraphics
import CoreText
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-dmg-background.swift <output.tiff>\n", stderr)
    exit(2)
}

let outputPath = CommandLine.arguments[1]
let widthPt: CGFloat = 660
let heightPt: CGFloat = 400
let appCenterX: CGFloat = 180
let applicationsCenterX: CGFloat = 480
let iconCenterYFromTop: CGFloat = 182

func srgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    return CGColor(colorSpace: cs, components: [r, g, b, a])!
}

func runTool(_ path: String, _ args: [String]) {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: path)
    proc.arguments = args
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    do {
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            fputs("error: \(path) exited with status \(proc.terminationStatus)\n", stderr)
            exit(1)
        }
    } catch {
        fputs("error: failed to run \(path): \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

/// Deterministic lightweight PRNG (SplitMix64) so fine anti-banding grain is reproducible across builds.
struct DeterministicNoise {
    private var state: UInt64 = 0x51A0_D209_9F17_C3B1

    mutating func nextByte() -> UInt8 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z = z ^ (z >> 31)
        return UInt8(truncatingIfNeeded: z >> 56)
    }
}

func renderPNG(scale: Int, to url: URL) {
    let pxW = Int(widthPt) * scale
    let pxH = Int(heightPt) * scale
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!

    // Opaque 8-bit sRGB bitmap (matches Finder's native DMG TIFF expectations)
    let bytesPerRow = pxW * 4
    var pixels = [UInt8](repeating: 0, count: bytesPerRow * pxH)
    let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue

    guard let cg = pixels.withUnsafeMutableBytes({ ptr -> CGContext? in
        CGContext(
            data: ptr.baseAddress,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: bitmapInfo
        )
    }) else {
        fatalError("Failed to allocate CGContext")
    }

    cg.setAllowsAntialiasing(true)
    cg.setShouldAntialias(true)
    cg.setAllowsFontSmoothing(true)
    cg.setShouldSmoothFonts(true)
    cg.setAllowsFontSubpixelPositioning(true)
    cg.setShouldSubpixelPositionFonts(true)

    // Draw in top-left logical point coordinates (0..660, 0..400), matching Finder & SVG!
    cg.saveGState()
    cg.translateBy(x: 0, y: CGFloat(pxH))
    cg.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))

    // 1. Vertical liquid-mercury dusk sky (C1-smooth stops, no Mach bands):
    //    - Deep obsidian graphite at top (behind icons)
    //    - Balanced mid-tone silver-slate behind Finder icon labels (y ≈ 248–272) for both Light & Dark Mode
    //    - Luminous cool silver glow along the bottom floor (y ≈ 340–400)
    let skyColors: [CGColor] = [
        srgb(0.082, 0.090, 0.112), // t = 0.00  deep obsidian top
        srgb(0.145, 0.160, 0.196), // t = 0.22  graphite slate
        srgb(0.280, 0.306, 0.362), // t = 0.44  liquid steel
        srgb(0.475, 0.508, 0.570), // t = 0.64  mid-tone silver-slate (behind Finder labels)
        srgb(0.650, 0.686, 0.746), // t = 0.82  brushed mercury silver
        srgb(0.790, 0.824, 0.874), // t = 1.00  luminous pearl floor
    ]
    let skyLocations: [CGFloat] = [0.0, 0.22, 0.44, 0.64, 0.82, 1.0]
    if let skyGrad = CGGradient(colorsSpace: cs, colors: skyColors as CFArray, locations: skyLocations) {
        cg.drawLinearGradient(
            skyGrad,
            start: CGPoint(x: 0, y: 0),
            end: CGPoint(x: 0, y: heightPt),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    // 2. Smooth eased elliptical corner vignette (no hard transition ring)
    cg.saveGState()
    cg.translateBy(x: 330, y: 230)
    cg.scaleBy(x: 490, y: 315)
    let vignetteColors: [CGColor] = [
        srgb(0.075, 0.082, 0.104, 0.00),
        srgb(0.075, 0.082, 0.104, 0.06),
        srgb(0.075, 0.082, 0.104, 0.22),
        srgb(0.075, 0.082, 0.104, 0.48),
    ]
    if let vignetteGrad = CGGradient(colorsSpace: cs, colors: vignetteColors as CFArray, locations: [0.42, 0.64, 0.83, 1.0]) {
        cg.drawRadialGradient(
            vignetteGrad,
            startCenter: .zero,
            startRadius: 0,
            endCenter: .zero,
            endRadius: 1,
            options: [.drawsAfterEndLocation]
        )
    }
    cg.restoreGState()

    // 3. Minimal fading hairline arrow between OS Drop icon and Applications folder (exact icon centerline y = 182)
    let arrowY = iconCenterYFromTop
    let x0 = appCenterX + 86 // 266
    let x1 = applicationsCenterX - 89 // 391

    cg.saveGState()
    let shaftPath = CGMutablePath()
    shaftPath.move(to: CGPoint(x: x0, y: arrowY))
    shaftPath.addLine(to: CGPoint(x: x1, y: arrowY))
    let strokedShaft = shaftPath.copy(strokingWithWidth: 1.6, lineCap: .round, lineJoin: .round, miterLimit: 4)
    cg.addPath(strokedShaft)
    cg.clip()
    let arrowColors: [CGColor] = [
        srgb(1.0, 1.0, 1.0, 0.0),
        srgb(1.0, 1.0, 1.0, 0.84),
    ]
    if let arrowGrad = CGGradient(colorsSpace: cs, colors: arrowColors as CFArray, locations: [0.0, 1.0]) {
        cg.drawLinearGradient(
            arrowGrad,
            start: CGPoint(x: x0, y: arrowY),
            end: CGPoint(x: x1, y: arrowY),
            options: []
        )
    }
    cg.restoreGState()

    cg.saveGState()
    let headPath = CGMutablePath()
    headPath.move(to: CGPoint(x: x1 - 7.0, y: arrowY - 6.5))
    headPath.addLine(to: CGPoint(x: x1, y: arrowY))
    headPath.addLine(to: CGPoint(x: x1 - 7.0, y: arrowY + 6.5))
    cg.addPath(headPath)
    cg.setStrokeColor(srgb(1.0, 1.0, 1.0, 0.84))
    cg.setLineWidth(1.6)
    cg.setLineCap(.round)
    cg.setLineJoin(.round)
    cg.strokePath()
    cg.restoreGState()

    // 4. Floor instruction caption rendered directly via CoreText (zero AppKit double-scaling!)
    //    In unflipped CG coordinates: baseline y = heightPt - 372 = 28pt from bottom edge.
    cg.restoreGState()

    cg.saveGState()
    cg.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    let captionFont = CTFontCreateUIFontForLanguage(.system, 13.0, nil)
        ?? CTFontCreateWithName("HelveticaNeue-Medium" as CFString, 13.0, nil)
    let mediumDescriptor = CTFontDescriptorCreateWithAttributes([
        kCTFontTraitsAttribute: [kCTFontWeightTrait: NSFont.Weight.medium.rawValue]
    ] as CFDictionary)
    let styledFont = CTFontCreateCopyWithAttributes(captionFont, 13.0, nil, mediumDescriptor)

    let captionAttrs: [NSAttributedString.Key: Any] = [
        .font: styledFont,
        .foregroundColor: srgb(0.115, 0.130, 0.168, 0.92),
        .kern: 0.1,
    ]
    let attrString = NSAttributedString(string: "Drag OS Drop into Applications", attributes: captionAttrs)
    let line = CTLineCreateWithAttributedString(attrString)
    let lineWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    cg.textMatrix = .identity
    cg.textPosition = CGPoint(x: (widthPt - lineWidth) / 2.0, y: heightPt - 372.0)
    CTLineDraw(line, cg)
    cg.restoreGState()

    // 5. Subtle monochrome anti-banding grain directly in the pixel buffer (±2.5 / 255)
    var noise = DeterministicNoise()
    for idx in stride(from: 0, to: pixels.count, by: 4) {
        let delta = Int(noise.nextByte() % 7) - 3
        pixels[idx] = UInt8(clamping: Int(pixels[idx]) + delta)
        pixels[idx + 1] = UInt8(clamping: Int(pixels[idx + 1]) + delta)
        pixels[idx + 2] = UInt8(clamping: Int(pixels[idx + 2]) + delta)
        pixels[idx + 3] = 255
    }

    guard let outCG = pixels.withUnsafeMutableBytes({ ptr -> CGImage? in
        guard let ctx = CGContext(
            data: ptr.baseAddress,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        return ctx.makeImage()
    }) else {
        fatalError("Failed to create CGImage")
    }

    let rep = NSBitmapImageRep(cgImage: outCG)
    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        fatalError("Failed to encode PNG")
    }
    do {
        try pngData.write(to: url)
    } catch {
        fputs("error: failed to write \(url.path): \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

let tempDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("osdrop-dmg-bg-\(UUID().uuidString)", isDirectory: true)
try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tempDir) }

let png1x = tempDir.appendingPathComponent("1x.png")
let png2x = tempDir.appendingPathComponent("2x.png")
let tiff1x = tempDir.appendingPathComponent("1x.tiff")
let tiff2x = tempDir.appendingPathComponent("2x.tiff")
let combined = tempDir.appendingPathComponent("combined.tiff")

renderPNG(scale: 1, to: png1x)
renderPNG(scale: 2, to: png2x)

// Convert PNG -> TIFF via sips and explicitly stamp 72 DPI (1x) and 144 DPI (2x),
// then combine with Directory 0 = 1x and Directory 1 = 2x + LZW compression so macOS
// Finder renders 1:1 on non-Retina and crisp 2x on Retina displays.
runTool("/usr/bin/sips", ["-s", "format", "tiff", png1x.path, "--out", tiff1x.path])
runTool("/usr/bin/sips", ["-s", "dpiWidth", "72", "-s", "dpiHeight", "72", tiff1x.path])

runTool("/usr/bin/sips", ["-s", "format", "tiff", png2x.path, "--out", tiff2x.path])
runTool("/usr/bin/sips", ["-s", "dpiWidth", "144", "-s", "dpiHeight", "144", tiff2x.path])

runTool("/usr/bin/tiffutil", ["-cat", tiff1x.path, tiff2x.path, "-out", combined.path])

let outputURL = URL(fileURLWithPath: outputPath)
try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
runTool("/usr/bin/tiffutil", ["-lzw", combined.path, "-out", outputURL.path])
