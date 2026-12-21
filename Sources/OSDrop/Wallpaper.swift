import AppKit
import ImageIO
import Metal

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}

/// All AppKit lookups happen on the main actor, and only for a resting desktop well.
struct WallpaperSource: Equatable, Sendable {
    enum Scaling: Sendable {
        case fill, fit, stretch
    }

    let url: URL
    let scaling: Scaling
    var fillColor: SIMD3<Float>?

    @MainActor
    static func current(on screen: NSScreen) -> Self? {
        let workspace = NSWorkspace.shared
        guard let url = workspace.desktopImageURL(for: screen), url.isFileURL,
              let options = workspace.desktopImageOptions(for: screen) else { return nil }
        let raw = (options[.imageScaling] as? NSNumber)?.uintValue
            ?? NSImageScaling.scaleProportionallyUpOrDown.rawValue
        let scaling: Scaling
        switch NSImageScaling(rawValue: raw) {
        case .scaleProportionallyUpOrDown:
            scaling = (options[.allowClipping] as? NSNumber)?.boolValue == true ? .fill : .fit
        case .scaleAxesIndependently:
            scaling = .stretch
        default:
            return nil
        }
        let color = (options[.fillColor] as? NSColor)?.usingColorSpace(.sRGB)
        return Self(url: url, scaling: scaling, fillColor: color.map {
            SIMD3(Float($0.redComponent), Float($0.greenComponent), Float($0.blueComponent))
        })
    }

    func imageRect(size: CGSize, in screen: CGRect) -> CGRect {
        if scaling == .stretch { return screen }
        let x = screen.width / size.width
        let y = screen.height / size.height
        let scale = scaling == .fill ? max(x, y) : min(x, y)
        let width = size.width * scale
        let height = size.height * scale
        return CGRect(x: screen.midX - width / 2, y: screen.midY - height / 2, width: width, height: height)
    }
}

struct WallpaperRequest: Equatable, Sendable {
    let source: WallpaperSource
    let screenFrame: CGRect
    let windowFrame: CGRect
    let backingScale: CGFloat
}

struct WallpaperFrame {
    let texture: MTLTexture
    let displayID: CGDirectDisplayID
    let windowFrame: CGRect
    let luma: Float
}

struct WallpaperBitmap: Sendable {
    let bytes: Data
    let width: Int
    let height: Int
    let luma: Float

    func makeTexture(device: MTLDevice) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        desc.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        bytes.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                withBytes: base, bytesPerRow: width * 4)
            }
        }
        return texture
    }
}

protocol WallpaperLoading: Actor {
    func load(_ request: WallpaperRequest) async -> WallpaperBitmap?
}

/// Keep one well-sized crop per display so lowering the well after a file drag
/// doesn't require another decode of the original wallpaper.
actor WallpaperLoader: WallpaperLoading {
    private var cached: (request: WallpaperRequest, target: URL, modified: Date, size: Int, bitmap: WallpaperBitmap)?

    func load(_ request: WallpaperRequest) -> WallpaperBitmap? {
        guard !Task.isCancelled, request.source.url.isFileURL else { return nil }
        // macOS can provide a symlink to the current system wallpaper. Inspect and
        // decode its target, even if NSWorkspace returns the same URL after a change.
        var url = request.source.url.resolvingSymlinksInPath()
        url.removeAllCachedResourceValues()
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
              values.isRegularFile == true else {
            cached = nil
            return nil
        }
        if let cached, cached.request == request, cached.target == url,
           cached.modified == values.contentModificationDate, cached.size == values.fileSize {
            return cached.bitmap
        }
        cached = nil
        guard let bitmap = Self.decode(request, at: url), !Task.isCancelled else { return nil }
        if let modified = values.contentModificationDate, let size = values.fileSize {
            cached = (request, url, modified, size, bitmap)
        }
        return bitmap
    }

    private static func decode(_ request: WallpaperRequest, at url: URL) -> WallpaperBitmap? {
        let screen = request.screenFrame
        let frame = request.windowFrame
        guard screen.contains(frame), !frame.isEmpty,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let imageWidth = properties[kCGImagePropertyPixelWidth] as? Int, imageWidth > 0,
              let imageHeight = properties[kCGImagePropertyPixelHeight] as? Int, imageHeight > 0 else { return nil }

        // Preserve the original aspect ratio even when the thumbnail rounds its
        // dimensions. EXIF orientations 5 through 8 swap the two axes.
        let rotated = (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
        let size = rotated ? CGSize(width: imageHeight, height: imageWidth) : CGSize(width: imageWidth, height: imageHeight)
        let imageRect = request.source.imageRect(size: size, in: screen)
        if request.source.fillColor == nil && !imageRect.insetBy(dx: -0.5, dy: -0.5).contains(frame) {
            // Skip the decode entirely when the well extends into an unknown letterbox color.
            return nil
        }

        let scale = min(2, request.backingScale)
        let maxSide = min(4096, max(size.width, size.height), max(imageRect.width, imageRect.height) * scale)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxSide.rounded(.up)),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard !Task.isCancelled,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              !Task.isCancelled else { return nil }
        let width = Int((frame.width * scale).rounded())
        let height = Int((frame.height * scale).rounded())
        guard (1...1024).contains(width), (1...1024).contains(height),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = Data(count: width * height * 4)
        let luma: Float? = bytes.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return nil }
            // Both AppKit and the bitmap context use a bottom-left origin.
            context.scaleBy(x: CGFloat(width) / frame.width, y: CGFloat(height) / frame.height)
            context.translateBy(x: -frame.minX, y: -frame.minY)
            if let rgb = request.source.fillColor {
                context.setFillColor(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1)
                context.fill(frame)
            }
            context.interpolationQuality = .high
            context.draw(image, in: imageRect)
            let pixels = raw.bindMemory(to: UInt8.self)
            // Files with an alpha channel can still have a fully opaque crop.
            if request.source.fillColor == nil,
               stride(from: 3, to: pixels.count, by: 4).contains(where: { pixels[$0] < 255 }) { return nil }
            var sum: Float = 0
            for row in 0..<10 {
                for col in 0..<10 {
                    let offset = ((row * height / 10) * width + col * width / 10) * 4
                    sum += 0.299 * Float(pixels[offset + 2]) + 0.587 * Float(pixels[offset + 1])
                        + 0.114 * Float(pixels[offset])
                }
            }
            return sum / 25_500
        }
        guard let luma else { return nil }
        return WallpaperBitmap(bytes: bytes, width: width, height: height, luma: luma)
    }
}
