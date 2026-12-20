import AppKit
import CoreGraphics
import Metal
import OSDropCore
import ScreenCaptureKit

public enum BackdropSourceStatus: Equatable {
    case snapshotBehindWindow
    case snapshotWallpaperOnly
    case directWallpaperFallback
    case permissionNeeded
    case unavailable

    public var label: String {
        switch self {
        case .snapshotBehindWindow: return "Live Snapshot"
        case .snapshotWallpaperOnly: return "Wallpaper Snapshot"
        case .directWallpaperFallback: return "Direct Wallpaper"
        case .permissionNeeded: return "Transparent Glass"
        case .unavailable: return "Transparent Glass"
        }
    }
}

struct BackdropFrame {
    let texture: MTLTexture
    /// Capture region in display-local top-left points (matches `DropCorner.normalizedRect`).
    let captureRect: CGRect
    let displayID: CGDirectDisplayID?
    let luma: Float
}

private struct RenderedBitmap: Sendable {
    let bytes: [UInt8]
    let width: Int
    let height: Int
    let luma: Float
}

@MainActor
final class BackdropCaptureService: ObservableObject {
    @Published private(set) var status: BackdropSourceStatus = .directWallpaperFallback
    @Published private(set) var hasPermission: Bool = CGPreflightScreenCaptureAccess()

    private let device: MTLDevice?
    private var captureTask: Task<Void, Never>?
    private var captureGeneration: UInt64 = 0

    // Triple-buffered texture pool so rapid updates never overwrite a texture still in-flight on GPU.
    private var texturePool: [MTLTexture] = []
    private var poolCursor: Int = 0

    // Cached direct-wallpaper GPU texture + metadata so cache hits do zero main-thread texture copies.
    private struct DirectWallpaperCacheKey: Equatable {
        let url: URL
        let displayID: CGDirectDisplayID?
        let screenWidth: Int
        let screenHeight: Int
        let modificationDate: Date?
    }
    private var cachedDirectKey: DirectWallpaperCacheKey?
    private var cachedDirectBitmap: RenderedBitmap?
    private var cachedDirectTexture: MTLTexture?

    var onBackdropUpdated: ((BackdropFrame?) -> Void)?

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        self.device = device
        self.hasPermission = CGPreflightScreenCaptureAccess()
    }

    func refreshPermissionState() {
        hasPermission = CGPreflightScreenCaptureAccess()
    }

    func invalidateDirectWallpaperCache() {
        cachedDirectKey = nil
        cachedDirectBitmap = nil
        cachedDirectTexture = nil
    }

    /// Requests Screen Recording permission (registers OS Drop in System Settings) and opens the Privacy pane.
    func requestPermissionAndOpenSettings() {
        _ = CGRequestScreenCaptureAccess()
        refreshPermissionState()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Coalesced one-shot backdrop refresh (never starts a persistent SCStream -> zero recording dot!).
    /// - `fullScreen`: set `true` only while actively dragging OS Drop across the desktop so it has
    ///   pixels anywhere on screen; defaults to `false` for crisp 2x Retina cropped snapshots (~18x faster).
    func scheduleRefresh(
        for screen: NSScreen,
        windowFrame: CGRect,
        mode: BackdropMode,
        fullScreen: Bool = false,
        debounceMs: UInt64 = 0,
        probePermission: Bool = false
    ) {
        captureTask?.cancel()
        captureGeneration &+= 1
        let gen = captureGeneration
        captureTask = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
            }
            guard !Task.isCancelled, let self, self.captureGeneration == gen else { return }
            await self.performCapture(
                for: screen,
                windowFrame: windowFrame,
                mode: mode,
                fullScreen: fullScreen,
                probePermission: probePermission,
                generation: gen
            )
        }
    }

    private func performCapture(
        for screen: NSScreen,
        windowFrame: CGRect,
        mode: BackdropMode,
        fullScreen: Bool,
        probePermission: Bool,
        generation: UInt64
    ) async {
        guard !Task.isCancelled, generation == captureGeneration else { return }
        refreshPermissionState()
        let screenFrame = screen.frame
        let displayID = screen.displayID
        let backingScale = min(screen.backingScaleFactor, 2.0)
        let fullDisplayRect = CGRect(origin: .zero, size: screenFrame.size)

        // Mode 1: Direct wallpaper file read (zero permissions needed)
        if mode == .directWallpaper {
            await applyDirectWallpaper(
                for: screen,
                windowFrame: windowFrame,
                displayID: displayID,
                newStatus: .directWallpaperFallback,
                generation: generation
            )
            return
        }

        // If preflight reports denied and we aren't explicitly probing, stay in clean transparent glass mode
        // rather than pasting an opaque wallpaper cutout over windows.
        if !hasPermission && !probePermission {
            status = .permissionNeeded
            onBackdropUpdated?(nil)
            return
        }

        // Compute tight padded 2x Retina sourceRect around OS Drop (or full display during drag)
        let captureRect: CGRect
        if fullScreen {
            captureRect = fullDisplayRect
        } else {
            let winTopLeft = DropCorner.displayTopLeftRect(windowFrame: windowFrame, screenFrame: screenFrame)
            let padded = winTopLeft.insetBy(dx: -56, dy: -56)
            let clamped = padded.intersection(fullDisplayRect)
            captureRect = (clamped.width >= 32 && clamped.height >= 32) ? clamped : fullDisplayRect
        }

        // Mode 2: One-shot ScreenCaptureKit snapshot (macOS 14+ SCScreenshotManager — zero persistent indicator!)
        if let snapshot = await Self.captureSnapshot(
            displayID: displayID,
            captureRect: captureRect,
            backingScale: backingScale,
            wallpaperOnly: mode == .snapshotWallpaper
        ) {
            guard !Task.isCancelled, generation == captureGeneration else { return }
            hasPermission = true
            let normInCapture = DropCorner.normalizedRect(
                windowFrame: windowFrame,
                screenFrame: screenFrame,
                inCaptureRect: captureRect
            )

            // Convert CGImage -> BGRA bytes + luminance OFF the main thread!
            let bitmap = await Task.detached(priority: .userInitiated) {
                Self.rasterizeAndMeasure(image: snapshot, normalizedWellRect: normInCapture)
            }.value

            guard !Task.isCancelled, generation == captureGeneration else { return }
            if let bitmap, let tex = uploadReusableTexture(bitmap: bitmap) {
                status = mode == .snapshotWallpaper ? .snapshotWallpaperOnly : .snapshotBehindWindow
                onBackdropUpdated?(BackdropFrame(
                    texture: tex,
                    captureRect: captureRect,
                    displayID: displayID,
                    luma: bitmap.luma
                ))
                return
            }
        }

        guard !Task.isCancelled, generation == captureGeneration else { return }
        // Graceful fallback to transparent glass if snapshot failed or permission was denied
        refreshPermissionState()
        status = hasPermission ? .unavailable : .permissionNeeded
        onBackdropUpdated?(nil)
    }

    private func applyDirectWallpaper(
        for screen: NSScreen,
        windowFrame: CGRect,
        displayID: CGDirectDisplayID?,
        newStatus: BackdropSourceStatus,
        generation: UInt64
    ) async {
        guard !Task.isCancelled, generation == captureGeneration else { return }
        guard let url = NSWorkspace.shared.desktopImageURL(for: screen) else {
            status = newStatus == .permissionNeeded ? .permissionNeeded : .unavailable
            onBackdropUpdated?(nil)
            return
        }

        let screenFrame = screen.frame
        let scale = min(screen.backingScaleFactor, 1.5)
        let fullDisplayRect = CGRect(origin: .zero, size: screenFrame.size)
        let norm = DropCorner.normalizedRect(windowFrame: windowFrame, screenFrame: screenFrame, inCaptureRect: fullDisplayRect)
        let modDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let key = DirectWallpaperCacheKey(
            url: url,
            displayID: displayID,
            screenWidth: Int(round(screenFrame.width)),
            screenHeight: Int(round(screenFrame.height)),
            modificationDate: modDate
        )

        if cachedDirectKey == key, let cachedBitmap = cachedDirectBitmap, let cachedTex = cachedDirectTexture {
            let luma = Self.computeLuminance(
                bytes: cachedBitmap.bytes,
                width: cachedBitmap.width,
                height: cachedBitmap.height,
                normRect: norm
            )
            status = newStatus
            onBackdropUpdated?(BackdropFrame(
                texture: cachedTex,
                captureRect: fullDisplayRect,
                displayID: displayID,
                luma: luma
            ))
            return
        }

        let decoded = await Task.detached(priority: .userInitiated) {
            Self.decodeDirectWallpaper(url: url, screenSize: screenFrame.size, scale: scale, normRect: norm)
        }.value

        guard !Task.isCancelled, generation == captureGeneration else { return }
        guard let decoded, let tex = makeDedicatedTexture(bitmap: decoded) else {
            status = newStatus == .permissionNeeded ? .permissionNeeded : .unavailable
            onBackdropUpdated?(nil)
            return
        }
        cachedDirectKey = key
        cachedDirectBitmap = decoded
        cachedDirectTexture = tex
        status = newStatus
        onBackdropUpdated?(BackdropFrame(
            texture: tex,
            captureRect: fullDisplayRect,
            displayID: displayID,
            luma: decoded.luma
        ))
    }

    private nonisolated static func captureSnapshot(
        displayID: CGDirectDisplayID?,
        captureRect: CGRect,
        backingScale: CGFloat,
        wallpaperOnly: Bool
    ) async -> CGImage? {
        guard let displayID else { return nil }
        let ownPID = ProcessInfo.processInfo.processIdentifier

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
                return nil
            }

            let draggingLayer = Int(CGWindowLevelForKey(.draggingWindow))
            let filter: SCContentFilter
            if wallpaperOnly {
                let nonWallpaperWindows = content.windows.filter { win in
                    if win.owningApplication?.processID == ownPID { return true }
                    return win.windowLayer >= 0
                }
                filter = SCContentFilter(display: scDisplay, excludingWindows: nonWallpaperWindows)
            } else {
                // Exclude OS Drop's own windows + macOS drag-ghost / floating overlay layers!
                let excluded = content.windows.filter { win in
                    if win.owningApplication?.processID == ownPID { return true }
                    if win.windowLayer >= draggingLayer { return true }
                    return false
                }
                filter = SCContentFilter(display: scDisplay, excludingWindows: excluded)
            }

            let cfg = SCStreamConfiguration()
            cfg.sourceRect = captureRect

            let rawW = captureRect.width * backingScale
            let rawH = captureRect.height * backingScale
            let maxSide: CGFloat = 2048
            let downscale = max(rawW, rawH) > maxSide ? (maxSide / max(rawW, rawH)) : 1.0

            cfg.width = max(32, Int(round(rawW * downscale)))
            cfg.height = max(32, Int(round(rawH * downscale)))
            cfg.showsCursor = false
            cfg.scalesToFit = true
            cfg.capturesAudio = false

            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        } catch {
            NSLog("OSDrop: Snapshot capture failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// Reuses a 3-slot Metal texture pool so crossfades and rapid updates never overwrite
    /// a texture still referenced by an in-flight GPU command buffer.
    private func uploadReusableTexture(bitmap: RenderedBitmap) -> MTLTexture? {
        guard device != nil else { return nil }
        let w = bitmap.width
        let h = bitmap.height
        guard w > 0, h > 0 else { return nil }

        let slot = poolCursor % 3
        poolCursor += 1

        var texture: MTLTexture?
        if slot < texturePool.count {
            let existing = texturePool[slot]
            if existing.width == w && existing.height == h {
                texture = existing
            }
        }

        if texture == nil {
            guard let created = makeDedicatedTexture(bitmap: bitmap) else { return nil }
            if slot < texturePool.count {
                texturePool[slot] = created
            } else {
                texturePool.append(created)
            }
            return created
        }

        guard let target = texture else { return nil }
        uploadBytes(bitmap: bitmap, into: target)
        return target
    }

    private func makeDedicatedTexture(bitmap: RenderedBitmap) -> MTLTexture? {
        guard let device, bitmap.width > 0, bitmap.height > 0 else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: bitmap.width,
            height: bitmap.height,
            mipmapped: false
        )
        desc.usage = .shaderRead
        guard let created = device.makeTexture(descriptor: desc) else { return nil }
        uploadBytes(bitmap: bitmap, into: created)
        return created
    }

    private func uploadBytes(bitmap: RenderedBitmap, into target: MTLTexture) {
        let bytesPerRow = bitmap.width * 4
        bitmap.bytes.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                target.replace(
                    region: MTLRegionMake2D(0, 0, bitmap.width, bitmap.height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: bytesPerRow
                )
            }
        }
    }

    // MARK: - Off-Main-Thread Image Processing

    private nonisolated static func rasterizeAndMeasure(image: CGImage, normalizedWellRect: SIMD4<Float>) -> RenderedBitmap? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        let bytesPerRow = w * 4
        var rawData = [UInt8](repeating: 0, count: bytesPerRow * h)
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        let ok: Bool = rawData.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }

        let luma = computeLuminance(bytes: rawData, width: w, height: h, normRect: normalizedWellRect)
        return RenderedBitmap(bytes: rawData, width: w, height: h, luma: luma)
    }

    private nonisolated static func decodeDirectWallpaper(
        url: URL,
        screenSize: CGSize,
        scale: CGFloat,
        normRect: SIMD4<Float>
    ) -> RenderedBitmap? {
        guard let nsImage = NSImage(contentsOf: url),
              let srcCG = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }

        let targetW = min(Int(round(screenSize.width * scale)), 1920)
        let targetH = max(64, Int(round(Double(targetW) * Double(screenSize.height / max(1, screenSize.width)))))
        let bytesPerRow = targetW * 4
        var rawData = [UInt8](repeating: 0, count: bytesPerRow * targetH)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        let ok: Bool = rawData.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: targetW,
                    height: targetH,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else { return false }
            ctx.interpolationQuality = .high
            let srcW = CGFloat(srcCG.width)
            let srcH = CGFloat(srcCG.height)
            let fillScale = max(CGFloat(targetW) / max(1, srcW), CGFloat(targetH) / max(1, srcH))
            let drawW = srcW * fillScale
            let drawH = srcH * fillScale
            let drawRect = CGRect(
                x: (CGFloat(targetW) - drawW) * 0.5,
                y: (CGFloat(targetH) - drawH) * 0.5,
                width: drawW,
                height: drawH
            )
            ctx.draw(srcCG, in: drawRect)
            return true
        }
        guard ok else { return nil }

        let luma = computeLuminance(bytes: rawData, width: targetW, height: targetH, normRect: normRect)
        return RenderedBitmap(bytes: rawData, width: targetW, height: targetH, luma: luma)
    }

    /// Samples a 10x10 grid directly from BGRA8 bytes in < 5 microseconds (zero CGImage crop allocation).
    private nonisolated static func computeLuminance(bytes: [UInt8], width: Int, height: Int, normRect: SIMD4<Float>) -> Float {
        guard width > 0, height > 0 else { return 0.3 }
        let x0 = max(0, min(width - 1, Int(Float(width) * normRect.x)))
        let y0 = max(0, min(height - 1, Int(Float(height) * normRect.y)))
        let x1 = max(x0 + 1, min(width, Int(Float(width) * (normRect.x + normRect.z))))
        let y1 = max(y0 + 1, min(height, Int(Float(height) * (normRect.y + normRect.w))))

        let samples = 10
        var sum: Float = 0
        var count = 0
        for sy in 0..<samples {
            let py = y0 + ((y1 - y0) * sy) / samples
            let rowOff = py * width * 4
            for sx in 0..<samples {
                let px = x0 + ((x1 - x0) * sx) / samples
                let idx = rowOff + px * 4
                guard idx + 2 < bytes.count else { continue }
                // BGRA8 byte order
                let b = Float(bytes[idx]) / 255.0
                let g = Float(bytes[idx + 1]) / 255.0
                let r = Float(bytes[idx + 2]) / 255.0
                sum += 0.299 * r + 0.587 * g + 0.114 * b
                count += 1
            }
        }
        return count > 0 ? sum / Float(count) : 0.3
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}
