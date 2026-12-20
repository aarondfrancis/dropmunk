import AppKit
import CoreGraphics
import Metal
import OSDropCore
@preconcurrency import ScreenCaptureKit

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
    /// Set `false` for high-frequency live drag updates so moving edges track crisply with zero crossfade lag.
    let crossfade: Bool
}

private struct RenderedBitmap: Sendable {
    let data: Data
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let luma: Float
}

/// Thread-safe reference counter tracking `MTLTexture` instances currently in-flight on GPU command buffers.
/// Prevents `MTLTexture.replace` from ever overwriting a texture still being sampled by Metal.
final class TextureInFlightTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [ObjectIdentifier: Int] = [:]

    func retain(_ textures: [MTLTexture]) -> [ObjectIdentifier] {
        var ids: [ObjectIdentifier] = []
        ids.reserveCapacity(textures.count)
        lock.lock()
        for tex in textures {
            let id = ObjectIdentifier(tex)
            counts[id, default: 0] += 1
            ids.append(id)
        }
        lock.unlock()
        return ids
    }

    func release(_ ids: [ObjectIdentifier]) {
        lock.lock()
        for id in ids {
            if let current = counts[id] {
                if current <= 1 {
                    counts.removeValue(forKey: id)
                } else {
                    counts[id] = current - 1
                }
            }
        }
        lock.unlock()
    }

    func isInFlight(_ texture: MTLTexture) -> Bool {
        lock.lock()
        let busy = (counts[ObjectIdentifier(texture)] ?? 0) > 0
        lock.unlock()
        return busy
    }
}

protocol ScreenshotCapturing: Actor {
    func invalidate()
    func capture(displayID: CGDirectDisplayID?, captureRect: CGRect, backingScale: CGFloat, wallpaperOnly: Bool) async -> CGImage?
}

/// Actor isolating ScreenCaptureKit's non-Sendable `SCContentFilter` and caching it briefly
/// for Screen-blend (`wallpaperOnly == false`) so live window-drag frames skip `SCShareableContent` IPC.
/// Wallpaper-only captures never cache filters (so newly opened windows are always excluded).
private actor ScreenshotFilterSession: ScreenshotCapturing {
    private struct CachedFilter {
        let displayID: CGDirectDisplayID
        let filter: SCContentFilter
        let createdAt: CFTimeInterval
    }

    private var cached: CachedFilter?
    private var invalidationEpoch: UInt64 = 0
    private let ttlSeconds: CFTimeInterval = 2.5

    func invalidate() {
        invalidationEpoch &+= 1
        cached = nil
    }

    func capture(
        displayID: CGDirectDisplayID?,
        captureRect: CGRect,
        backingScale: CGFloat,
        wallpaperOnly: Bool
    ) async -> CGImage? {
        guard let displayID else { return nil }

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

        // Wallpaper-only mode must enumerate current windows every time so newly opened windows are excluded.
        if wallpaperOnly {
            guard let freshFilter = await buildFilter(displayID: displayID, wallpaperOnly: true) else {
                return nil
            }
            do {
                return try await SCScreenshotManager.captureImage(contentFilter: freshFilter, configuration: cfg)
            } catch {
                NSLog("OSDrop: Wallpaper snapshot failed: \(error.localizedDescription)")
                return nil
            }
        }

        let now = CFAbsoluteTimeGetCurrent()
        if let entry = cached,
           entry.displayID == displayID,
           (now - entry.createdAt) < ttlSeconds {
            if let img = try? await SCScreenshotManager.captureImage(contentFilter: entry.filter, configuration: cfg) {
                return img
            }
            if cached?.filter === entry.filter { cached = nil }
        }

        guard !Task.isCancelled else { return nil }
        let buildEpoch = invalidationEpoch
        guard let freshFilter = await buildFilter(displayID: displayID, wallpaperOnly: false) else {
            return nil
        }
        // Guard against actor reentrancy: only cache if invalidate() did not run while awaiting shareable content.
        guard !Task.isCancelled else { return nil }
        if invalidationEpoch == buildEpoch {
            cached = CachedFilter(
                displayID: displayID,
                filter: freshFilter,
                createdAt: CFAbsoluteTimeGetCurrent()
            )
        }

        do {
            return try await SCScreenshotManager.captureImage(contentFilter: freshFilter, configuration: cfg)
        } catch {
            if invalidationEpoch == buildEpoch, cached?.filter === freshFilter {
                cached = nil
            }
            NSLog("OSDrop: Snapshot capture failed: \(error.localizedDescription)")
            return nil
        }
    }

    private func buildFilter(displayID: CGDirectDisplayID, wallpaperOnly: Bool) async -> SCContentFilter? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
                return nil
            }

            let draggingLayer = Int(CGWindowLevelForKey(.draggingWindow))
            if wallpaperOnly {
                let nonWallpaperWindows = content.windows.filter { win in
                    if win.owningApplication?.processID == ownPID { return true }
                    return win.windowLayer >= 0
                }
                return SCContentFilter(display: scDisplay, excludingWindows: nonWallpaperWindows)
            } else {
                // Exclude OS Drop's own windows + macOS drag-ghost / floating overlay layers.
                let excluded = content.windows.filter { win in
                    if win.owningApplication?.processID == ownPID { return true }
                    if win.windowLayer >= draggingLayer { return true }
                    return false
                }
                return SCContentFilter(display: scDisplay, excludingWindows: excluded)
            }
        } catch {
            NSLog("OSDrop: Shareable content lookup failed: \(error.localizedDescription)")
            return nil
        }
    }
}

@MainActor
final class BackdropCaptureService: ObservableObject {
    @Published private(set) var status: BackdropSourceStatus = .directWallpaperFallback
    @Published private(set) var hasPermission: Bool

    private let device: MTLDevice?
    private let screenshotSession: any ScreenshotCapturing
    private let checkPermission: () -> Bool
    private let wallpaperURL: (NSScreen) -> URL?

    private var discreteTask: Task<Void, Never>?
    private var liveTask: Task<Void, Never>?
    private var captureGeneration: UInt64 = 0
    private var activeLiveLoopID: UInt64 = 0
    private var consecutiveLiveFailures: Int = 0

    // Latest-wins pipelined live capture state (never cancels an in-flight frame during a drag!)
    private struct LiveRequest {
        let screenFrame: CGRect
        let displayID: CGDirectDisplayID?
        let backingScale: CGFloat
        let windowFrame: CGRect
        let generation: UInt64
    }
    private var isLiveCaptureInFlight = false
    private var pendingLiveRequest: LiveRequest?

    // GPU-synchronized texture pool: only overwrites textures not bound on screen and not in-flight on GPU.
    private var texturePool: [MTLTexture] = []
    private let maxPooledTextures = 6

    // Cached direct-wallpaper GPU texture + metadata so cache hits do zero main-thread texture copies.
    private struct DirectWallpaperCacheKey: Equatable {
        let url: URL
        let displayID: CGDirectDisplayID?
        let screenWidth: Int
        let screenHeight: Int
        let backingScale: CGFloat
        let modificationDate: Date?
    }
    private var cachedDirectKey: DirectWallpaperCacheKey?
    private var cachedDirectBitmap: RenderedBitmap?
    private var cachedDirectTexture: MTLTexture?

    var onBackdropUpdated: ((BackdropFrame?) -> Void)?
    /// Hook wired to `MercuryWellView.isTextureInUse(_:)` to prevent overwriting GPU-active or crossfade textures.
    var isTextureBusy: ((MTLTexture) -> Bool)?

    init(
        device: MTLDevice? = MTLCreateSystemDefaultDevice(),
        screenshotSession: any ScreenshotCapturing = ScreenshotFilterSession(),
        checkPermission: @escaping () -> Bool = CGPreflightScreenCaptureAccess,
        wallpaperURL: @escaping (NSScreen) -> URL? = { NSWorkspace.shared.desktopImageURL(for: $0) }
    ) {
        self.device = device
        self.screenshotSession = screenshotSession
        self.checkPermission = checkPermission
        self.wallpaperURL = wallpaperURL
        self.hasPermission = checkPermission()
    }

    func refreshPermissionState() {
        let allowed = checkPermission()
        if hasPermission != allowed { hasPermission = allowed }
    }

    private func setStatus(_ value: BackdropSourceStatus) {
        if status != value { status = value }
    }

    func invalidateDirectWallpaperCache() {
        cachedDirectKey = nil
        cachedDirectBitmap = nil
        cachedDirectTexture = nil
    }

    func invalidateFilterCache() {
        Task {
            await screenshotSession.invalidate()
        }
    }

    /// Requests Screen Recording permission (registers OS Drop in System Settings) and opens the Privacy pane.
    func requestPermissionAndOpenSettings() {
        _ = CGRequestScreenCaptureAccess()
        refreshPermissionState()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// High-throughput, non-cancelling live backdrop refresh used while windows move behind OS Drop.
    /// Keeps one capture in flight and coalesces rapid events into a single latest pending frame
    /// with zero 140ms crossfade lag and a cached `SCContentFilter`.
    func requestLiveUpdate(
        for screen: NSScreen,
        windowFrame: CGRect,
        mode: BackdropMode
    ) {
        guard mode == .snapshotAll, hasPermission else { return }

        // Cancel any pending debounced discrete task so it doesn't stomp live updates.
        discreteTask?.cancel()
        discreteTask = nil

        let req = LiveRequest(
            screenFrame: screen.frame,
            displayID: screen.displayID,
            backingScale: min(screen.backingScaleFactor, 2.0),
            windowFrame: windowFrame,
            generation: captureGeneration
        )

        if isLiveCaptureInFlight {
            pendingLiveRequest = req
            return
        }

        startLiveLoop(initial: req)
    }

    private func startLiveLoop(initial: LiveRequest) {
        activeLiveLoopID &+= 1
        let loopID = activeLiveLoopID
        isLiveCaptureInFlight = true
        liveTask = Task { [weak self] in
            guard let self else { return }
            var current: LiveRequest? = initial
            while let req = current {
                guard !Task.isCancelled,
                      loopID == self.activeLiveLoopID,
                      req.generation == self.captureGeneration else {
                    break
                }
                await self.executeLiveFrame(req, loopID: loopID)
                guard !Task.isCancelled, loopID == self.activeLiveLoopID else {
                    break
                }
                if let next = self.pendingLiveRequest, next.generation == self.captureGeneration {
                    self.pendingLiveRequest = nil
                    current = next
                } else {
                    current = nil
                }
            }
            // Only the active loop owns clearing in-flight state; cancelled older loops must never clobber a newer loop.
            if loopID == self.activeLiveLoopID {
                self.isLiveCaptureInFlight = false
                self.liveTask = nil
            }
        }
    }

    private func executeLiveFrame(_ req: LiveRequest, loopID: UInt64) async {
        let fullDisplayRect = CGRect(origin: .zero, size: req.screenFrame.size)
        let winTopLeft = DropCorner.displayTopLeftRect(windowFrame: req.windowFrame, screenFrame: req.screenFrame)
        let padded = winTopLeft.insetBy(dx: -56, dy: -56)
        let clamped = padded.intersection(fullDisplayRect)
        let captureRect = (clamped.width >= 32 && clamped.height >= 32) ? clamped : fullDisplayRect

        guard let snapshot = await screenshotSession.capture(
            displayID: req.displayID,
            captureRect: captureRect,
            backingScale: req.backingScale,
            wallpaperOnly: false
        ) else {
            guard !Task.isCancelled, loopID == activeLiveLoopID, req.generation == captureGeneration else { return }
            refreshPermissionState()
            if !hasPermission {
                pendingLiveRequest = nil
                consecutiveLiveFailures = 0
                setStatus(.permissionNeeded)
                onBackdropUpdated?(nil)
            } else {
                consecutiveLiveFailures += 1
                if consecutiveLiveFailures >= 3 {
                    pendingLiveRequest = nil
                    setStatus(.unavailable)
                    onBackdropUpdated?(nil)
                }
            }
            return
        }

        guard !Task.isCancelled, loopID == activeLiveLoopID, req.generation == captureGeneration else { return }
        consecutiveLiveFailures = 0
        let normInCapture = DropCorner.normalizedRect(
            windowFrame: req.windowFrame,
            screenFrame: req.screenFrame,
            inCaptureRect: captureRect
        )

        let bitmap = await Task.detached(priority: .high) {
            Self.extractOrRasterize(image: snapshot, normalizedWellRect: normInCapture)
        }.value

        guard !Task.isCancelled, loopID == activeLiveLoopID, req.generation == captureGeneration else { return }
        if let bitmap, let tex = uploadReusableTexture(bitmap: bitmap, live: true) {
            setStatus(.snapshotBehindWindow)
            onBackdropUpdated?(BackdropFrame(
                texture: tex,
                captureRect: captureRect,
                displayID: req.displayID,
                luma: bitmap.luma,
                crossfade: false
            ))
        }
    }

    func clearForSpaceChange() {
        cancelPendingCaptures()
        invalidateDirectWallpaperCache()
        invalidateFilterCache()
        onBackdropUpdated?(nil)
    }

    func cancelPendingCaptures() {
        discreteTask?.cancel()
        discreteTask = nil
        liveTask?.cancel()
        liveTask = nil
        activeLiveLoopID &+= 1
        captureGeneration &+= 1
        isLiveCaptureInFlight = false
        pendingLiveRequest = nil
        consecutiveLiveFailures = 0
    }

    /// Coalesced one-shot backdrop refresh for discrete transitions (Space/app switch, corner jump, drag start/end).
    /// - `fullScreen`: set `true` only while actively dragging OS Drop across the desktop so it has
    ///   pixels anywhere on screen; defaults to `false` for crisp 2x Retina cropped snapshots.
    func scheduleRefresh(
        for screen: NSScreen,
        windowFrame: CGRect,
        mode: BackdropMode,
        fullScreen: Bool = false,
        debounceMs: UInt64 = 0,
        probePermission: Bool = false,
        crossfade: Bool = true
    ) {
        cancelPendingCaptures()
        let gen = captureGeneration
        discreteTask = Task { [weak self] in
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
                crossfade: crossfade && !fullScreen,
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
        crossfade: Bool,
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
                crossfade: crossfade,
                generation: generation
            )
            return
        }

        // If preflight reports denied and we aren't explicitly probing, stay in clean transparent glass mode
        // rather than pasting an opaque wallpaper cutout over windows.
        if !hasPermission && !probePermission {
            setStatus(.permissionNeeded)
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
        if let snapshot = await screenshotSession.capture(
            displayID: displayID,
            captureRect: captureRect,
            backingScale: backingScale,
            wallpaperOnly: mode == .snapshotWallpaper
        ) {
            guard !Task.isCancelled, generation == captureGeneration else { return }
            if !hasPermission { hasPermission = true }
            let normInCapture = DropCorner.normalizedRect(
                windowFrame: windowFrame,
                screenFrame: screenFrame,
                inCaptureRect: captureRect
            )

            let bitmap = await Task.detached(priority: .userInitiated) {
                Self.extractOrRasterize(image: snapshot, normalizedWellRect: normInCapture)
            }.value

            guard !Task.isCancelled, generation == captureGeneration else { return }
            if let bitmap, let tex = uploadReusableTexture(bitmap: bitmap) {
                setStatus(mode == .snapshotWallpaper ? .snapshotWallpaperOnly : .snapshotBehindWindow)
                onBackdropUpdated?(BackdropFrame(
                    texture: tex,
                    captureRect: captureRect,
                    displayID: displayID,
                    luma: bitmap.luma,
                    crossfade: crossfade
                ))
                return
            }
        }

        guard !Task.isCancelled, generation == captureGeneration else { return }
        // Graceful fallback to transparent glass if snapshot failed or permission was denied
        refreshPermissionState()
        setStatus(hasPermission ? .unavailable : .permissionNeeded)
        onBackdropUpdated?(nil)
    }

    private func applyDirectWallpaper(
        for screen: NSScreen,
        windowFrame: CGRect,
        displayID: CGDirectDisplayID?,
        crossfade: Bool,
        generation: UInt64
    ) async {
        guard !Task.isCancelled, generation == captureGeneration else { return }
        guard let url = wallpaperURL(screen) else {
            setStatus(.unavailable)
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
            backingScale: scale,
            modificationDate: modDate
        )

        if cachedDirectKey == key, let cachedBitmap = cachedDirectBitmap, let cachedTex = cachedDirectTexture {
            let luma = Self.computeLuminance(
                data: cachedBitmap.data,
                width: cachedBitmap.width,
                height: cachedBitmap.height,
                bytesPerRow: cachedBitmap.bytesPerRow,
                normRect: norm
            )
            setStatus(.directWallpaperFallback)
            onBackdropUpdated?(BackdropFrame(
                texture: cachedTex,
                captureRect: fullDisplayRect,
                displayID: displayID,
                luma: luma,
                crossfade: crossfade
            ))
            return
        }

        let decoded = await Task.detached(priority: .userInitiated) {
            Self.decodeDirectWallpaper(url: url, screenSize: screenFrame.size, scale: scale, normRect: norm)
        }.value

        guard !Task.isCancelled, generation == captureGeneration else { return }
        guard let decoded, let tex = makeDedicatedTexture(bitmap: decoded) else {
            setStatus(.unavailable)
            onBackdropUpdated?(nil)
            return
        }
        cachedDirectKey = key
        cachedDirectBitmap = decoded
        cachedDirectTexture = tex
        setStatus(.directWallpaperFallback)
        onBackdropUpdated?(BackdropFrame(
            texture: tex,
            captureRect: fullDisplayRect,
            displayID: displayID,
            luma: decoded.luma,
            crossfade: crossfade
        ))
    }

    /// Reuses an idle `MTLTexture` from the pool ONLY when it is neither currently bound on screen
    /// (current or crossfade previous) nor in-flight on any uncompleted GPU command buffer.
    private func uploadReusableTexture(bitmap: RenderedBitmap, live: Bool = false) -> MTLTexture? {
        guard device != nil else { return nil }
        let w = bitmap.width
        let h = bitmap.height
        guard w > 0, h > 0 else { return nil }

        // Prune idle textures of stale dimensions (e.g. after transitioning between full-screen drag and cropped).
        texturePool.removeAll { tex in
            (tex.width != w || tex.height != h) && !(isTextureBusy?(tex) ?? false)
        }

        if let reusable = texturePool.first(where: { tex in
            tex.width == w && tex.height == h && !(isTextureBusy?(tex) ?? false)
        }) {
            uploadBytes(bitmap: bitmap, into: reusable)
            return reusable
        }

        // Skip an intermediate live frame under GPU pressure. A final still
        // must be displayed even if the previous buffers have not retired yet.
        if live && texturePool.count >= maxPooledTextures { return nil }
        guard let created = makeDedicatedTexture(bitmap: bitmap) else { return nil }
        if texturePool.count < maxPooledTextures {
            texturePool.append(created)
        }
        return created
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
        bitmap.data.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                target.replace(
                    region: MTLRegionMake2D(0, 0, bitmap.width, bitmap.height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: bitmap.bytesPerRow
                )
            }
        }
    }

    // MARK: - Off-Main-Thread Image Processing

    /// Fast path for sRGB premultiplied/opaque 32-bit BGRA8 images; falls back to sRGB CoreGraphics
    /// conversion whenever color space (e.g. Display P3) or alpha semantics differ.
    private nonisolated static func extractOrRasterize(image: CGImage, normalizedWellRect: SIMD4<Float>) -> RenderedBitmap? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }

        let byteOrder = image.bitmapInfo.intersection(.byteOrderMask)
        let alpha = image.alphaInfo
        let isSRGB = (image.colorSpace == nil || image.colorSpace?.name == CGColorSpace.sRGB)
        let isCompatibleBGRA = isSRGB
            && image.bitsPerPixel == 32
            && image.bitsPerComponent == 8
            && byteOrder == .byteOrder32Little
            && (alpha == .premultipliedFirst || alpha == .noneSkipFirst)

        if isCompatibleBGRA,
           let cfData = image.dataProvider?.data {
            let bpr = image.bytesPerRow
            let data = cfData as Data
            if bpr >= w * 4 && data.count >= bpr * h {
                let luma = computeLuminance(data: data, width: w, height: h, bytesPerRow: bpr, normRect: normalizedWellRect)
                return RenderedBitmap(data: data, width: w, height: h, bytesPerRow: bpr, luma: luma)
            }
        }

        return rasterizeAndMeasure(image: image, normalizedWellRect: normalizedWellRect)
    }

    private nonisolated static func rasterizeAndMeasure(image: CGImage, normalizedWellRect: SIMD4<Float>) -> RenderedBitmap? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        let bytesPerRow = w * 4
        var rawData = Data(count: bytesPerRow * h)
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

        let luma = computeLuminance(data: rawData, width: w, height: h, bytesPerRow: bytesPerRow, normRect: normalizedWellRect)
        return RenderedBitmap(data: rawData, width: w, height: h, bytesPerRow: bytesPerRow, luma: luma)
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

        let pixelScale = min(scale, 1920 / max(1, screenSize.width, screenSize.height))
        let targetW = max(64, Int(round(screenSize.width * pixelScale)))
        let targetH = max(64, Int(round(screenSize.height * pixelScale)))
        let bytesPerRow = targetW * 4
        var rawData = Data(count: bytesPerRow * targetH)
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

        let luma = computeLuminance(data: rawData, width: targetW, height: targetH, bytesPerRow: bytesPerRow, normRect: normRect)
        return RenderedBitmap(data: rawData, width: targetW, height: targetH, bytesPerRow: bytesPerRow, luma: luma)
    }

    /// Samples a 10x10 grid directly from BGRA8 bytes in < 5 microseconds (zero CGImage crop allocation).
    private nonisolated static func computeLuminance(
        data: Data,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        normRect: SIMD4<Float>
    ) -> Float {
        guard width > 0, height > 0 else { return 0.3 }
        let x0 = max(0, min(width - 1, Int(Float(width) * normRect.x)))
        let y0 = max(0, min(height - 1, Int(Float(height) * normRect.y)))
        let x1 = max(x0 + 1, min(width, Int(Float(width) * (normRect.x + normRect.z))))
        let y1 = max(y0 + 1, min(height, Int(Float(height) * (normRect.y + normRect.w))))

        return data.withUnsafeBytes { rawBuf -> Float in
            let bytes = rawBuf.bindMemory(to: UInt8.self)
            let samples = 10
            var sum: Float = 0
            var count = 0
            for sy in 0..<samples {
                let py = y0 + ((y1 - y0) * sy) / samples
                let rowOff = py * bytesPerRow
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
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}
