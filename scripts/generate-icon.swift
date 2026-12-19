#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-icon.swift <output-iconset-dir>\n", stderr)
    exit(1)
}

let iconsetURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

func renderMasterIcon(size: Int) -> CGImage {
    let s = CGFloat(size)
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // macOS Sonoma/Sequoia icon safe inset (~10% padding) + continuous squircle corner radius
    let pad = s * 0.098
    let tileRect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let cornerR = tileRect.width * 0.225
    let tilePath = CGPath(roundedRect: tileRect, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)

    // Outer ambient shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.018), blur: s * 0.04, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.45))
    ctx.addPath(tilePath)
    ctx.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle for internal obsidian glass shading
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()

    // Subtle smoked-graphite backdrop gradient
    let bgGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 0.18, green: 0.20, blue: 0.25, alpha: 1),
            CGColor(red: 0.10, green: 0.11, blue: 0.15, alpha: 1),
            CGColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 1)
        ] as CFArray,
        locations: [0.0, 0.52, 1.0]
    )!
    ctx.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: tileRect.minX, y: tileRect.maxY),
        end: CGPoint(x: tileRect.maxX, y: tileRect.minY),
        options: []
    )

    // Soft top-left studio sheen across obsidian glass
    let topSheen = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 0.72, green: 0.79, blue: 0.94, alpha: 0.20),
            CGColor(red: 0.72, green: 0.79, blue: 0.94, alpha: 0.0)
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        topSheen,
        startCenter: CGPoint(x: s * 0.28, y: s * 0.78),
        startRadius: 0,
        endCenter: CGPoint(x: s * 0.28, y: s * 0.78),
        endRadius: s * 0.52,
        options: []
    )

    let center = CGPoint(x: s * 0.5, y: s * 0.5)
    let wellR = tileRect.width * 0.325

    // Subtle outer concave dip ring
    let dipGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 0.02, green: 0.025, blue: 0.038, alpha: 0.92),
            CGColor(red: 0.05, green: 0.06, blue: 0.09, alpha: 0.85),
            CGColor(red: 0.22, green: 0.25, blue: 0.32, alpha: 0.35),
            CGColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 0.0)
        ] as CFArray,
        locations: [0.0, 0.55, 0.82, 1.0]
    )!
    ctx.drawRadialGradient(
        dipGrad,
        startCenter: center,
        startRadius: 0,
        endCenter: center,
        endRadius: wellR * 1.26,
        options: []
    )

    // Inverted bottom-right silver inner-wall catchlight (signature Mercury Well concave cue!)
    ctx.saveGState()
    let catchCenter = CGPoint(x: center.x + wellR * 0.14, y: center.y - wellR * 0.14)
    let catchGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 0.92, green: 0.96, blue: 1.0, alpha: 0.92),
            CGColor(red: 0.68, green: 0.78, blue: 0.95, alpha: 0.32),
            CGColor(red: 0.5, green: 0.6, blue: 0.8, alpha: 0.0)
        ] as CFArray,
        locations: [0.0, 0.45, 1.0]
    )!
    // Clip to a crisp meniscus ring band
    let ringOuter = CGPath(ellipseIn: CGRect(x: center.x - wellR * 1.03, y: center.y - wellR * 1.03, width: wellR * 2.06, height: wellR * 2.06), transform: nil)
    let ringInner = CGPath(ellipseIn: CGRect(x: center.x - wellR * 0.91, y: center.y - wellR * 0.91, width: wellR * 1.82, height: wellR * 1.82), transform: nil)
    let ringBand = CGMutablePath()
    ringBand.addPath(ringOuter)
    ringBand.addPath(ringInner)
    ctx.addPath(ringBand)
    ctx.clip(using: .evenOdd)

    // Base faint meniscus ring
    ctx.setFillColor(CGColor(red: 0.80, green: 0.86, blue: 0.96, alpha: 0.24))
    ctx.fill(tileRect)

    // Bright bottom-right inner catchlight arc
    ctx.drawRadialGradient(
        catchGrad,
        startCenter: CGPoint(x: center.x + wellR * 0.66, y: center.y - wellR * 0.66),
        startRadius: 0,
        endCenter: catchCenter,
        endRadius: wellR * 1.25,
        options: []
    )
    ctx.restoreGState()

    // Deep pitch-black liquid mercury core inside the concave basin
    let coreGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 0.008, green: 0.010, blue: 0.016, alpha: 1.0),
            CGColor(red: 0.014, green: 0.017, blue: 0.026, alpha: 0.96),
            CGColor(red: 0.06, green: 0.075, blue: 0.11, alpha: 0.0)
        ] as CFArray,
        locations: [0.0, 0.68, 1.0]
    )!
    ctx.drawRadialGradient(
        coreGrad,
        startCenter: center,
        startRadius: 0,
        endCenter: center,
        endRadius: wellR * 0.88,
        options: []
    )

    // Subtle 1px inner glass hairline along squircle rim
    ctx.addPath(tilePath)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
    ctx.setLineWidth(max(1.5, s * 0.004))
    ctx.strokePath()

    ctx.restoreGState()
    return ctx.makeImage()!
}

let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (filename, px) in sizes {
    let img = renderMasterIcon(size: px)
    let rep = NSBitmapImageRep(cgImage: img)
    guard let png = rep.representation(using: .png, properties: [:]) else {
        fputs("Failed to encode \(filename)\n", stderr)
        exit(1)
    }
    try png.write(to: iconsetURL.appendingPathComponent(filename))
}
