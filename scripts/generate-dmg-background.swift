#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-dmg-background.swift <output.tiff>\n", stderr)
    exit(2)
}

let outputPath = CommandLine.arguments[1]
let widthPt: CGFloat = 660
let heightPt: CGFloat = 428

func renderBitmap(scale: Int) -> NSBitmapImageRep {
    let pxW = Int(widthPt) * scale
    let pxH = Int(heightPt) * scale

    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pxW,
        pixelsHigh: pxH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        fatalError("Failed to create bitmap image rep")
    }
    rep.size = NSSize(width: widthPt, height: heightPt)

    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
        fatalError("Failed to create NSGraphicsContext")
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext
    cg.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    cg.setAllowsAntialiasing(true)
    cg.setShouldAntialias(true)

    let cs = CGColorSpaceCreateDeviceRGB()

    // Deep graphite-obsidian radial background matching Mercury Well
    let bgColors = [
        CGColor(colorSpace: cs, components: [0.115, 0.122, 0.138, 1.0])!,
        CGColor(colorSpace: cs, components: [0.068, 0.072, 0.084, 1.0])!,
        CGColor(colorSpace: cs, components: [0.045, 0.047, 0.056, 1.0])!
    ] as CFArray
    if let bgGrad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 0.55, 1.0]) {
        cg.drawRadialGradient(
            bgGrad,
            startCenter: CGPoint(x: widthPt * 0.5, y: heightPt * 0.62),
            startRadius: 10,
            endCenter: CGPoint(x: widthPt * 0.5, y: heightPt * 0.5),
            endRadius: widthPt * 0.72,
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    // Subtle concentric mercury halo behind the app icon slot (left: x=180, Finder y=182 -> CG y=heightPt-182=246)
    let leftCenter = CGPoint(x: 180, y: heightPt - 182)
    let rightCenter = CGPoint(x: 480, y: heightPt - 182)

    let haloColors = [
        CGColor(colorSpace: cs, components: [0.76, 0.84, 0.96, 0.14])!,
        CGColor(colorSpace: cs, components: [0.65, 0.72, 0.85, 0.04])!,
        CGColor(colorSpace: cs, components: [0.55, 0.60, 0.72, 0.0])!
    ] as CFArray
    if let halo = CGGradient(colorsSpace: cs, colors: haloColors, locations: [0.0, 0.55, 1.0]) {
        cg.drawRadialGradient(
            halo,
            startCenter: leftCenter,
            startRadius: 34,
            endCenter: leftCenter,
            endRadius: 118,
            options: []
        )
    }

    // Subtle dashed glass drop-target circle around Applications slot
    cg.saveGState()
    let targetRect = CGRect(x: rightCenter.x - 66, y: rightCenter.y - 66, width: 132, height: 132)
    cg.setStrokeColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.10])!)
    cg.setLineWidth(1.25)
    cg.setLineDash(phase: 0, lengths: [5, 5])
    cg.strokeEllipse(in: targetRect)
    cg.restoreGState()

    // Sleek silver mercury drag arrow between (276, 246) and (384, 246)
    let arrowY = heightPt - 182
    let startX: CGFloat = 282
    let endX: CGFloat = 376

    cg.saveGState()
    let shaftPath = CGMutablePath()
    shaftPath.move(to: CGPoint(x: startX, y: arrowY))
    shaftPath.addLine(to: CGPoint(x: endX, y: arrowY))
    cg.addPath(shaftPath)
    cg.setStrokeColor(CGColor(colorSpace: cs, components: [0.88, 0.91, 0.97, 0.42])!)
    cg.setLineWidth(2.0)
    cg.setLineCap(.round)
    cg.strokePath()

    let headPath = CGMutablePath()
    headPath.move(to: CGPoint(x: endX - 11, y: arrowY + 9))
    headPath.addLine(to: CGPoint(x: endX, y: arrowY))
    headPath.addLine(to: CGPoint(x: endX - 11, y: arrowY - 9))
    cg.addPath(headPath)
    cg.setStrokeColor(CGColor(colorSpace: cs, components: [0.92, 0.95, 1.0, 0.62])!)
    cg.setLineWidth(2.2)
    cg.setLineCap(.round)
    cg.setLineJoin(.round)
    cg.strokePath()
    cg.restoreGState()

    // Subtle top title & bottom instruction caption
    let titleAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
        .foregroundColor: NSColor(calibratedWhite: 0.94, alpha: 0.88)
    ]
    let title = NSAttributedString(string: "OS Drop", attributes: titleAttrs)
    let titleSize = title.size()
    title.draw(at: NSPoint(x: (widthPt - titleSize.width) / 2, y: heightPt - 54))

    let subAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12, weight: .regular),
        .foregroundColor: NSColor(calibratedWhite: 0.78, alpha: 0.56)
    ]
    let subtitle = NSAttributedString(string: "Drag OS Drop into Applications to install", attributes: subAttrs)
    let subSize = subtitle.size()
    subtitle.draw(at: NSPoint(x: (widthPt - subSize.width) / 2, y: 42))

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let rep1x = renderBitmap(scale: 1)
let rep2x = renderBitmap(scale: 2)

let image = NSImage(size: NSSize(width: widthPt, height: heightPt))
image.addRepresentation(rep1x)
image.addRepresentation(rep2x)

guard let tiffData = image.tiffRepresentation(using: .lzw, factor: 0) else {
    fputs("Failed to encode multi-representation TIFF\n", stderr)
    exit(1)
}

let outputURL = URL(fileURLWithPath: outputPath)
try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try tiffData.write(to: outputURL)
