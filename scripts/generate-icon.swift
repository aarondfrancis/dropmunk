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

// Use the committed portrait so CI can package icons even on Macs without a GPU.
// To refresh the portrait after changing MercuryWell.metal, see README.md.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let portraitURL = root.appendingPathComponent("Sources/OSDrop/Resources/Dropmunk.png")
guard let source = CGImageSourceCreateWithURL(portraitURL as CFURL, nil),
      let portrait = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
    fputs("Cannot read the Dropmunk portrait at \(portraitURL.path)\n", stderr)
    exit(1)
}

func renderMasterIcon(size: Int) -> CGImage {
    let s = CGFloat(size)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high

    let bounds = CGRect(x: 0, y: 0, width: s, height: s)
    let padding = (s * 0.098).rounded()
    let tile = bounds.insetBy(dx: padding, dy: padding)
    let corner = tile.width * 0.225
    let outline = CGPath(roundedRect: tile, cornerWidth: corner, cornerHeight: corner, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.016), blur: s * 0.034,
                  color: CGColor(gray: 0, alpha: 0.36))
    ctx.addPath(outline)
    ctx.setFillColor(CGColor(red: 0.92, green: 0.27, blue: 0.02, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.addPath(outline)
    ctx.clip()
    let backdrop = CGGradient(colorsSpace: cs, colors: [
        CGColor(red: 1, green: 0.56, blue: 0.205, alpha: 1),
        CGColor(red: 1, green: 0.36, blue: 0.063, alpha: 1),
        CGColor(red: 0.96, green: 0.245, blue: 0.025, alpha: 1)
    ] as CFArray, locations: [0, 0.53, 1])!
    ctx.drawLinearGradient(backdrop, start: CGPoint(x: tile.minX, y: tile.maxY),
                           end: CGPoint(x: tile.maxX, y: tile.minY), options: [])
    let inset = size < 64 ? -0.055 * s : 0
    ctx.draw(portrait, in: bounds.insetBy(dx: inset, dy: inset))

    ctx.addPath(outline)
    ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.36))
    ctx.setLineWidth(s * 0.005)
    ctx.strokePath()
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
