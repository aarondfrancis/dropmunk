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

@MainActor
protocol MercuryWellInteractionDelegate: AnyObject {
    @discardableResult
    func mercuryView(_ view: MercuryWellView, didReceive items: [DroppedFileItem]) -> Bool
    func mercuryViewDidRequestSettings(from view: MercuryWellView)
    func mercuryViewDidBeginDragMove(_ view: MercuryWellView)
    func mercuryView(_ view: MercuryWellView, didMoveTo origin: CGPoint)
    func mercuryViewDidEndDragMove(_ view: MercuryWellView)
    func mercuryViewDragEntered(_ view: MercuryWellView)
    func mercuryViewDragExited(_ view: MercuryWellView)
    func mercuryViewDragEnded(_ view: MercuryWellView)
    func mercuryView(_ view: MercuryWellView, hoverChanged hovered: Bool)
}

@MainActor
final class MercuryWellView: MTKView, MTKViewDelegate {
    weak var interactionDelegate: MercuryWellInteractionDelegate?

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
    var gravity: Float = 1.0 { didSet { requestStaticFrame() } }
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

    private var isPresented = false
    private var reduceMotion = false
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
        isPaused = true
        delegate = self

        registerForDraggedTypes([.fileURL, .tiff, .png])
        setupMetalPipeline()
    }

    private static func makePipelineState(device: MTLDevice, from library: MTLLibrary) -> MTLRenderPipelineState? {
        guard let vert = library.makeFunction(name: "mercury_vertex"),
              let frag = library.makeFunction(name: "mercury_fragment") else {
            return nil
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vert
        desc.fragmentFunction = frag
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        desc.colorAttachments[0].isBlendingEnabled = false

        do {
            return try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            NSLog("OSDrop: Pipeline compilation failed for library: \(error)")
            return nil
        }
    }

    /// The SwiftPM accessor traps if a packaged app lacks the generated
    /// resource bundle. A shipped app always uses Contents/Resources.
    private static var shaderSource: String? {
        let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
        guard let url = bundle.url(forResource: "MercuryWell", withExtension: "metal") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    private static func pipeline(device: MTLDevice, fromSource: Bool) -> MTLRenderPipelineState? {
        let library: MTLLibrary?
        if fromSource {
            guard let source = shaderSource else { return nil }
            library = try? device.makeLibrary(source: source, options: nil)
        } else {
            library = try? device.makeDefaultLibrary(bundle: Bundle.main)
        }
        guard let library else { return nil }
        return makePipelineState(device: device, from: library)
    }

    static func checkPackagedShaders() -> Bool {
        guard Bundle.main.bundleURL.pathExtension == "app", let source = shaderSource,
              source.contains("mercury_vertex"), source.contains("mercury_fragment") else { return false }
        guard let device = MTLCreateSystemDefaultDevice() else {
            print("No Metal device available. Verified packaged shader resources only.")
            return true
        }
        guard pipeline(device: device, fromSource: true) != nil else { return false }
        if Bundle.main.url(forResource: "default", withExtension: "metallib") != nil {
            guard pipeline(device: device, fromSource: false) != nil else { return false }
            print("Verified the precompiled Metal pipeline.")
        }
        print("Verified the bundled source pipeline.")
        return true
    }

    private func setupMetalPipeline() {
        guard let device else { return }
        commandQueue = device.makeCommandQueue()
        pipelineState = Self.pipeline(device: device, fromSource: false) ?? Self.pipeline(device: device, fromSource: true)
        guard pipelineState != nil else {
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
            guard backdropTexture != nil else { return }
            backdropTexture = nil
            prevBackdropTexture = nil
            backdropDisplayID = nil
            captureRect = nil
            prevCaptureRect = nil
            backdropBlend = 1.0
            if isPresented {
                // Present glass during the swipe, even if the well was asleep.
                isPaused = true
                enableSetNeedsDisplay = false
                draw()
                updateFrameRateMode()
            }
            return
        }
        let sameDisplay = (backdropDisplayID == frame.displayID)
        let sameCaptureSize = captureRect.map {
            abs($0.width - frame.captureRect.width) < 1 && abs($0.height - frame.captureRect.height) < 1
        } ?? false
        if let existing = backdropTexture, existing !== frame.texture, sameDisplay, sameCaptureSize, frame.crossfade, !reduceMotion {
            prevBackdropTexture = existing
            prevCaptureRect = captureRect
            backdropBlend = 0.0
        } else {
            prevBackdropTexture = nil
            prevCaptureRect = nil
            backdropBlend = 1.0
            // Live captures supply their own cadence. One redraw is enough.
            sBgLuma = frame.luma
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
        pulseVal = reduceMotion ? 0 : 1.0
        targetUpload = 0.0
        updateFrameRateMode()
    }

    func triggerErrorFlash() {
        errorVal = reduceMotion ? 0 : 1.0
        targetUpload = 0.0
        updateFrameRateMode()
    }

    func setPresentation(visible: Bool, reduceMotion: Bool) {
        let presented = visible && pipelineState != nil
        guard presented != isPresented || self.reduceMotion != reduceMotion else { return }
        isPresented = presented
        self.reduceMotion = reduceMotion
        if !isPresented || reduceMotion {
            prevBackdropTexture = nil
            prevCaptureRect = nil
            backdropBlend = 1
            pulseVal = 0
            errorVal = 0
            sError = 0
        }
        updateFrameRateMode()
    }

    func requestStaticFrame() {
        if isPresented && isPaused { needsDisplay = true }
    }

    private var animationFrameRate: Int? {
        guard isPresented, !reduceMotion else { return nil }
        let moving = abs(sHover - targetHover) > 0.01 || abs(sDrag - targetDrag) > 0.01
            || abs(sUpload - targetUpload) > 0.01 || (targetUpload > 0 && abs(sProgress - targetProgress) > 0.01)
            || simd_distance_squared(sCursor, cursorTarget) > 0.0001
            || pulseVal > 0 || errorVal > 0 || sError > 0.01 || didDragWindow || backdropBlend < 1
            || (backdropTexture != nil && abs(sBgLuma - targetBgLuma) > 0.01)
        if moving { return 120 }
        // A stationary pointer can sleep. Keep the drop target and upload ring alive.
        return targetDrag > 0 || targetUpload > 0 ? 30 : nil
    }

    private func updateFrameRateMode() {
        guard let desired = animationFrameRate else {
            if !isPaused { isPaused = true }
            if enableSetNeedsDisplay != isPresented { enableSetNeedsDisplay = isPresented }
            requestStaticFrame()
            return
        }
        if preferredFramesPerSecond != desired { preferredFramesPerSecond = desired }
        if isPaused {
            lastFrameTime = CACurrentMediaTime()
            enableSetNeedsDisplay = false
            isPaused = false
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
        interactionDelegate?.mercuryView(self, hoverChanged: true)
        updateFrameRateMode()
    }

    override func mouseMoved(with event: NSEvent) {
        updateCursor(fromWindowPoint: event.locationInWindow)
        updateFrameRateMode()
    }

    override func mouseExited(with event: NSEvent) {
        targetHover = 0.0
        cursorTarget = SIMD2<Float>(0, 0)
        interactionDelegate?.mercuryView(self, hoverChanged: false)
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
            interactionDelegate?.mercuryViewDidBeginDragMove(self)
            updateFrameRateMode()
        }
        if didDragWindow {
            interactionDelegate?.mercuryView(self, didMoveTo: CGPoint(x: orig.x + dx, y: orig.y + dy))
        }
    }

    override func mouseUp(with event: NSEvent) {
        if didDragWindow {
            didDragWindow = false
            interactionDelegate?.mercuryViewDidEndDragMove(self)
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
        guard sender.draggingSourceOperationMask.contains(.copy) else {
            return false
        }
        let pb = sender.draggingPasteboard
        if pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) {
            return true
        }
        return pb.availableType(from: [.png, .tiff]) != nil
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard hasSupportedDropContent(sender) else {
            endDropHover(ended: false)
            return []
        }
        if targetDrag == 0 { interactionDelegate?.mercuryViewDragEntered(self) }
        targetDrag = 1.0
        updateCursor(fromWindowPoint: sender.draggingLocation)
        updateFrameRateMode()
        return .copy
    }

    private func endDropHover(ended: Bool) {
        defer { if ended { interactionDelegate?.mercuryViewDragEnded(self) } }
        guard targetDrag > 0 else { return }
        targetDrag = 0
        cursorTarget = .zero
        interactionDelegate?.mercuryViewDragExited(self)
        updateFrameRateMode()
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        endDropHover(ended: false)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        endDropHover(ended: true)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        endDropHover(ended: true)
        guard hasSupportedDropContent(sender) else { return false }
        let pb = sender.draggingPasteboard
        var items: [DroppedFileItem] = []

        if let fileURLs = pb.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL], !fileURLs.isEmpty {
            items = fileURLs.map(DroppedFileItem.file)
        } else if let data = pb.data(forType: .png) {
            items = [.png(data)]
        } else if let tiff = pb.data(forType: .tiff),
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) {
            items = [.png(png)]
        }

        guard !items.isEmpty else { return false }
        return interactionDelegate?.mercuryView(self, didReceive: items) ?? false
    }

    // MARK: - MTKViewDelegate

    nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        MainActor.assumeIsolated { requestStaticFrame() }
    }

    nonisolated func draw(in view: MTKView) {
        MainActor.assumeIsolated {
            renderFrame()
        }
    }

    func advanceAnimation(by elapsed: Float) {
        // An on-demand frame lands exactly on the targets and never schedules itself.
        let dt: Float = isPaused ? 0 : elapsed
        simClock += dt * ambientSpeed

        if pulseVal > 0 {
            pulseVal = max(0, pulseVal - dt * 1.12)
        }
        if errorVal > 0 {
            errorVal = max(0, errorVal - dt * 0.45)
        }

        let rate: Float = enableSetNeedsDisplay ? 1 : 1.0 - exp(-dt * 10.5)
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
        if !isPaused { updateFrameRateMode() }
    }

    private func renderFrame() {
        guard isPresented, let pipelineState,
              let commandQueue,
              let drawable = currentDrawable,
              let passDesc = currentRenderPassDescriptor else { return }

        let now = CACurrentMediaTime()
        advanceAnimation(by: Float(min(0.1, max(0.001, now - lastFrameTime))))
        lastFrameTime = now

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
