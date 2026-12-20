import AppKit
import Metal
import MetalKit
import OSDropCore

struct MercuryUniforms {
    var rect: SIMD4<Float> = SIMD4<Float>(0, 0, 1, 1)
    var prevRect: SIMD4<Float> = SIMD4<Float>(0, 0, 1, 1)
    var cursor: SIMD2<Float> = SIMD2<Float>(0, 0)
    var time: Float = 0
    var phase: Float = 0
    var hover: Float = 0
    var drag: Float = 0
    var upload: Float = 0
    var progress: Float = 0
    var pulse: Float = 0
    var error: Float = 0
    var gravity: Float = 1.0
    var bgLuma: Float = 0.3
    var hasTexture: Float = 0
    var blend: Float = 1.0
}

struct DroppedFileItem {
    let url: URL
    let displayFilename: String
    let ownsTemporaryDirectory: URL?
}

@MainActor
protocol MercuryWellInteractionDelegate: AnyObject {
    @discardableResult
    func mercuryViewDidReceiveFiles(_ items: [DroppedFileItem]) -> Bool
    func mercuryViewDidRequestSettings(from view: NSView)
    func mercuryViewDidBeginDragMove()
    func mercuryViewDidMove(to origin: CGPoint)
    func mercuryViewDidEndDragMove()
    func mercuryViewDragEntered()
    func mercuryViewDragExited()
    func mercuryViewHoverChanged(_ hovered: Bool)
}

@MainActor
final class MercuryWellView: MTKView, MTKViewDelegate {
    weak var interactionDelegate: MercuryWellInteractionDelegate?

    private static let tempImageDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss-SSS"
        return formatter
    }()

    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var backdropTexture: MTLTexture?
    private var prevBackdropTexture: MTLTexture?
    private var backdropDisplayID: CGDirectDisplayID?
    private var captureRect: CGRect?
    private var prevCaptureRect: CGRect?
    private var backdropBlend: Float = 1.0
    private var placeholderTexture: MTLTexture?
    private let inFlightTracker = TextureInFlightTracker()

    // Target physics state
    var gravity: Float = 1.0
    var ambientSpeed: Float = 1.0
    private var targetBgLuma: Float = 0.3
    private var sBgLuma: Float = 0.3

    private var targetHover: Float = 0
    private var targetDrag: Float = 0
    private var targetUpload: Float = 0
    private var targetProgress: Float = 0
    private var pulseVal: Float = 0
    private var errorVal: Float = 0
    private var cursorTarget = SIMD2<Float>(0, 0)

    // Smoothed physics state
    private var sHover: Float = 0
    private var sDrag: Float = 0
    private var sUpload: Float = 0
    private var sProgress: Float = 0
    private var sError: Float = 0
    private var sCursor = SIMD2<Float>(0, 0)
    private var simClock: Float = 0
    private var simPhase: Float = 0
    private var lastFrameTime: CFTimeInterval = CACurrentMediaTime()
    private var lastLiveBackdropTime: CFTimeInterval = 0

    private var trackingArea: NSTrackingArea?
    private var dragStartScreenPoint: CGPoint?
    private var dragStartWindowOrigin: CGPoint?
    private var didDragWindow = false

    init(frame: CGRect) {
        let mtlDevice = MTLCreateSystemDefaultDevice()
        super.init(frame: frame, device: mtlDevice)
        commonInit()
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
        self.device = MTLCreateSystemDefaultDevice()
        commonInit()
    }

    private func commonInit() {
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        colorPixelFormat = .bgra8Unorm
        framebufferOnly = true
        enableSetNeedsDisplay = false
        isPaused = false
        preferredFramesPerSecond = 24
        delegate = self

        registerForDraggedTypes([.fileURL, .tiff, .png])
        setupMetalPipeline()
    }

    private func makePipelineState(device: MTLDevice, from library: MTLLibrary) -> MTLRenderPipelineState? {
        guard let vert = library.makeFunction(name: "mercury_vertex"),
              let frag = library.makeFunction(name: "mercury_fragment") else {
            return nil
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vert
        desc.fragmentFunction = frag
        desc.colorAttachments[0].pixelFormat = colorPixelFormat
        desc.colorAttachments[0].isBlendingEnabled = false

        do {
            return try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            NSLog("OSDrop: Pipeline compilation failed for library: \(error)")
            return nil
        }
    }

    private func setupMetalPipeline() {
        guard let device = self.device else { return }
        self.commandQueue = device.makeCommandQueue()

        // Try precompiled default.metallib first, then fall back to compiling bundled MercuryWell.metal
        // at runtime (protects against host/SDK Metal version mismatches), then Bundle.module for `swift run`.
        var builtPipeline: MTLRenderPipelineState?

        if let defaultLib = try? device.makeDefaultLibrary(bundle: Bundle.main) {
            builtPipeline = makePipelineState(device: device, from: defaultLib)
        }

        if builtPipeline == nil,
           let bundledShaderURL = Bundle.main.url(forResource: "MercuryWell", withExtension: "metal"),
           let src = try? String(contentsOf: bundledShaderURL, encoding: .utf8),
           let compiled = try? device.makeLibrary(source: src, options: nil) {
            builtPipeline = makePipelineState(device: device, from: compiled)
        }

        if builtPipeline == nil,
           Bundle.main.bundleURL.pathExtension != "app",
           let spmShaderURL = Bundle.module.url(forResource: "MercuryWell", withExtension: "metal"),
           let src = try? String(contentsOf: spmShaderURL, encoding: .utf8),
           let compiled = try? device.makeLibrary(source: src, options: nil) {
            builtPipeline = makePipelineState(device: device, from: compiled)
        }

        if let builtPipeline {
            pipelineState = builtPipeline
        } else {
            NSLog("OSDrop: Failed to create MercuryWell Metal render pipeline from all sources")
            return
        }

        // 1x1 placeholder texture so texture slot 0 is always bound before first snapshot arrives
        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: 1,
            height: 1,
            mipmapped: false
        )
        texDesc.usage = .shaderRead
        if let tex = device.makeTexture(descriptor: texDesc) {
            var px: [UInt8] = [32, 24, 20, 255]
            tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
            placeholderTexture = tex
        }
    }

    func isTextureInUse(_ texture: MTLTexture) -> Bool {
        if texture === backdropTexture || texture === prevBackdropTexture {
            return true
        }
        return inFlightTracker.isInFlight(texture)
    }

    func applyBackdropFrame(_ frame: BackdropFrame?) {
        guard let frame else {
            backdropTexture = nil
            prevBackdropTexture = nil
            backdropDisplayID = nil
            captureRect = nil
            prevCaptureRect = nil
            backdropBlend = 1.0
            updateFrameRateMode()
            return
        }
        let sameDisplay = (backdropDisplayID == frame.displayID)
        let sameCaptureSize = captureRect.map {
            abs($0.width - frame.captureRect.width) < 1 && abs($0.height - frame.captureRect.height) < 1
        } ?? false
        if let existing = backdropTexture, sameDisplay, sameCaptureSize, frame.crossfade {
            prevBackdropTexture = existing
            prevCaptureRect = captureRect
            backdropBlend = 0.0
        } else {
            prevBackdropTexture = nil
            prevCaptureRect = nil
            backdropBlend = 1.0
            if backdropTexture == nil || !sameDisplay {
                sBgLuma = frame.luma
            }
        }
        if !frame.crossfade {
            lastLiveBackdropTime = CACurrentMediaTime()
        }
        backdropTexture = frame.texture
        backdropDisplayID = frame.displayID
        captureRect = frame.captureRect
        targetBgLuma = frame.luma
        updateFrameRateMode()
    }

    func setUploading(_ active: Bool, progress: Double) {
        targetUpload = active ? 1.0 : 0.0
        targetProgress = Float(max(0.0, min(1.0, progress)))
        updateFrameRateMode()
    }

    func triggerSuccessPulse() {
        pulseVal = 1.0
        targetUpload = 0.0
        updateFrameRateMode()
    }

    func triggerErrorFlash() {
        errorVal = 1.0
        targetUpload = 0.0
        updateFrameRateMode()
    }

    private func updateFrameRateMode() {
        let recentlyUpdatedLive = (CACurrentMediaTime() - lastLiveBackdropTime) < 0.35
        let isActive = targetHover > 0.01 || targetDrag > 0.01 || targetUpload > 0.01
            || pulseVal > 0.01 || errorVal > 0.01 || didDragWindow
            || backdropBlend < 0.995 || recentlyUpdatedLive
            || sHover > 0.02 || sDrag > 0.02 || sUpload > 0.02
        let desired = isActive ? 120 : 24
        if preferredFramesPerSecond != desired {
            preferredFramesPerSecond = desired
        }
    }

    // MARK: - Tracking Areas & Pointer Interaction

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let dist = hypot(local.x - center.x, local.y - center.y)
        // Responsive circular hit zone slightly larger than the visible meniscus well
        return dist <= bounds.width * 0.44 ? self : nil
    }

    override func mouseEntered(with event: NSEvent) {
        targetHover = 1.0
        updateCursor(fromWindowPoint: event.locationInWindow)
        interactionDelegate?.mercuryViewHoverChanged(true)
        updateFrameRateMode()
    }

    override func mouseMoved(with event: NSEvent) {
        updateCursor(fromWindowPoint: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        targetHover = 0.0
        cursorTarget = SIMD2<Float>(0, 0)
        interactionDelegate?.mercuryViewHoverChanged(false)
        updateFrameRateMode()
    }

    override func rightMouseDown(with event: NSEvent) {
        interactionDelegate?.mercuryViewDidRequestSettings(from: self)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            interactionDelegate?.mercuryViewDidRequestSettings(from: self)
            return
        }
        guard let win = window else { return }
        dragStartScreenPoint = NSEvent.mouseLocation
        dragStartWindowOrigin = win.frame.origin
        didDragWindow = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startPt = dragStartScreenPoint, let orig = dragStartWindowOrigin else { return }
        let cur = NSEvent.mouseLocation
        let dx = cur.x - startPt.x
        let dy = cur.y - startPt.y
        if !didDragWindow && hypot(dx, dy) > 4 {
            didDragWindow = true
            interactionDelegate?.mercuryViewDidBeginDragMove()
            updateFrameRateMode()
        }
        if didDragWindow {
            interactionDelegate?.mercuryViewDidMove(to: CGPoint(x: orig.x + dx, y: orig.y + dy))
        }
    }

    override func mouseUp(with event: NSEvent) {
        if didDragWindow {
            didDragWindow = false
            interactionDelegate?.mercuryViewDidEndDragMove()
            updateFrameRateMode()
        }
        dragStartScreenPoint = nil
        dragStartWindowOrigin = nil
    }

    private func updateCursor(fromWindowPoint pt: CGPoint) {
        let local = convert(pt, from: nil)
        guard bounds.width > 0, bounds.height > 0 else { return }
        let nx = Float((local.x - bounds.midX) / (bounds.width * 0.5))
        let ny = Float((local.y - bounds.midY) / (bounds.height * 0.5))
        cursorTarget = SIMD2<Float>(max(-1.2, min(1.2, nx)), max(-1.2, min(1.2, ny)))
    }

    // MARK: - Native macOS Drag & Drop Destination

    private func hasSupportedDropContent(_ sender: NSDraggingInfo) -> Bool {
        guard sender.draggingSourceOperationMask.contains(.copy) || sender.draggingSourceOperationMask == .every else {
            return false
        }
        let pb = sender.draggingPasteboard
        if pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) {
            return true
        }
        return pb.availableType(from: [.png, .tiff]) != nil
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard hasSupportedDropContent(sender) else { return [] }
        targetDrag = 1.0
        updateCursor(fromWindowPoint: sender.draggingLocation)
        interactionDelegate?.mercuryViewDragEntered()
        updateFrameRateMode()
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard hasSupportedDropContent(sender) else { return [] }
        targetDrag = 1.0
        updateCursor(fromWindowPoint: sender.draggingLocation)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        targetDrag = 0.0
        cursorTarget = SIMD2<Float>(0, 0)
        interactionDelegate?.mercuryViewDragExited()
        updateFrameRateMode()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        targetDrag = 0.0
        cursorTarget = SIMD2<Float>(0, 0)
        updateFrameRateMode()

        let pb = sender.draggingPasteboard
        var items: [DroppedFileItem] = []

        if let fileURLs = pb.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL], !fileURLs.isEmpty {
            items = fileURLs.map {
                DroppedFileItem(url: $0, displayFilename: $0.lastPathComponent, ownsTemporaryDirectory: nil)
            }
        } else if let pngData = pb.data(forType: .png) {
            if let tmp = writeTempImage(pngData, ext: "png") {
                items = [tmp]
            }
        } else if let tiffData = pb.data(forType: .tiff),
                  let rep = NSBitmapImageRep(data: tiffData),
                  let pngData = rep.representation(using: .png, properties: [:]) {
            if let tmp = writeTempImage(pngData, ext: "png") {
                items = [tmp]
            }
        }

        guard !items.isEmpty else {
            interactionDelegate?.mercuryViewDragExited()
            return false
        }

        let accepted = interactionDelegate?.mercuryViewDidReceiveFiles(items) ?? false
        if !accepted {
            for item in items {
                if let dir = item.ownsTemporaryDirectory {
                    try? FileManager.default.removeItem(at: dir)
                }
            }
            interactionDelegate?.mercuryViewDragExited()
        }
        return accepted
    }

    private func writeTempImage(_ data: Data, ext: String) -> DroppedFileItem? {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osdrop-img-\(UUID().uuidString)", isDirectory: true)
        let name = "dropped-image-\(Self.tempImageDateFormatter.string(from: Date())).\(ext)"
        let url = dir.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return DroppedFileItem(url: url, displayFilename: name, ownsTemporaryDirectory: dir)
        } catch {
            try? FileManager.default.removeItem(at: dir)
            return nil
        }
    }

    // MARK: - MTKViewDelegate

    nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    nonisolated func draw(in view: MTKView) {
        MainActor.assumeIsolated {
            renderFrame()
        }
    }

    private func renderFrame() {
        guard let pipelineState,
              let commandQueue,
              let drawable = currentDrawable,
              let passDesc = currentRenderPassDescriptor else { return }

        let now = CACurrentMediaTime()
        let dt = Float(min(0.05, max(0.001, now - lastFrameTime)))
        lastFrameTime = now

        simClock += dt * ambientSpeed

        if pulseVal > 0 {
            pulseVal = max(0, pulseVal - dt * 1.12)
        }
        if errorVal > 0 {
            errorVal = max(0, errorVal - dt * 0.45)
        }

        let rate = 1.0 - exp(-dt * 10.5)
        sHover += (targetHover - sHover) * rate
        sDrag += (targetDrag - sDrag) * rate
        sUpload += (targetUpload - sUpload) * rate
        sProgress = targetUpload > 0.01 ? (sProgress + (targetProgress - sProgress) * rate) : (sProgress * (1.0 - rate))
        sError += (errorVal - sError) * rate
        sCursor += (cursorTarget - sCursor) * rate

        if backdropBlend < 1.0 {
            // Smooth 140ms liquid crossfade between backdrop snapshots
            backdropBlend = min(1.0, backdropBlend + dt / 0.14)
            if backdropBlend >= 1.0 {
                prevBackdropTexture = nil
                prevCaptureRect = nil
            }
        }
        sBgLuma += (targetBgLuma - sBgLuma) * rate

        simPhase += dt * (0.55 + 0.9 * sHover + 2.4 * sDrag + 4.1 * sUpload) * ambientSpeed
        updateFrameRateMode()

        // Always track exact live window frame mapped cleanly into current & previous capture rects!
        var curNormRect = SIMD4<Float>(0, 0, 1, 1)
        var prevNormRect = SIMD4<Float>(0, 0, 1, 1)
        var matchesDisplay = true
        if let win = window, let screen = win.screen {
            if let texDisplay = backdropDisplayID, let screenDisplay = screen.displayID, texDisplay != screenDisplay {
                matchesDisplay = false
            }
            curNormRect = DropCorner.normalizedRect(
                windowFrame: win.frame,
                screenFrame: screen.frame,
                inCaptureRect: captureRect
            )
            prevNormRect = DropCorner.normalizedRect(
                windowFrame: win.frame,
                screenFrame: screen.frame,
                inCaptureRect: prevCaptureRect ?? captureRect
            )
        }

        var uniforms = MercuryUniforms(
            rect: curNormRect,
            prevRect: prevNormRect,
            cursor: sCursor,
            time: simClock,
            phase: simPhase,
            hover: sHover,
            drag: sDrag,
            upload: sUpload,
            progress: sProgress,
            pulse: pulseVal,
            error: sError,
            gravity: gravity,
            bgLuma: sBgLuma,
            hasTexture: (backdropTexture != nil && matchesDisplay) ? 1.0 : 0.0,
            blend: backdropBlend
        )

        guard let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: passDesc) else { return }

        enc.setRenderPipelineState(pipelineState)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<MercuryUniforms>.stride, index: 0)
        var boundTextures: [MTLTexture] = []
        if let tex = backdropTexture ?? placeholderTexture {
            enc.setFragmentTexture(tex, index: 0)
            if tex !== placeholderTexture {
                boundTextures.append(tex)
            }
        }
        if let prevTex = prevBackdropTexture ?? backdropTexture ?? placeholderTexture {
            enc.setFragmentTexture(prevTex, index: 1)
            if prevTex !== placeholderTexture, prevTex !== backdropTexture {
                boundTextures.append(prevTex)
            }
        }
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()

        if !boundTextures.isEmpty {
            let tracker = inFlightTracker
            let ids = tracker.retain(boundTextures)
            cmd.addCompletedHandler { _ in
                tracker.release(ids)
            }
        }

        cmd.present(drawable)
        cmd.commit()
    }
}
