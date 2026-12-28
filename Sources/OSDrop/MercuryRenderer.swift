import AppKit
import Metal
import MetalKit
import OSDropCore

struct MercuryUniforms {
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
    var hasWallpaper: Float = 0
    var watching: Float = 0
    var tuck: Float = 0
    var feedback: Float = 0
    var centerOffset: SIMD2<Float> = .zero
    var awake: Float = 0
}

@MainActor
protocol MercuryWellInteractionDelegate: AnyObject {
    @discardableResult
    func mercuryView(_ view: MercuryWellView, didReceive items: [DroppedFileItem], choosingDestination: Bool) -> Bool
    func mercuryViewDidRequestSettings(from view: MercuryWellView)
    func mercuryViewDidBeginDragMove(_ view: MercuryWellView)
    func mercuryView(_ view: MercuryWellView, didMoveTo origin: CGPoint)
    func mercuryViewDidEndDragMove(_ view: MercuryWellView)
    func mercuryViewDragEntered(_ view: MercuryWellView, choosingDestination: Bool)
    func mercuryViewDragExited(_ view: MercuryWellView)
    func mercuryViewDragEnded(_ view: MercuryWellView)
    func mercuryView(_ view: MercuryWellView, hoverChanged hovered: Bool)
    func mercuryView(_ view: MercuryWellView, perform action: WellAction)
}

@MainActor
final class MercuryWellView: MTKView, MTKViewDelegate {
    weak var interactionDelegate: MercuryWellInteractionDelegate?

    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private(set) var wallpaper: WallpaperFrame?
    private var placeholderTexture: MTLTexture?
    private let makePipeline: @MainActor (MTLDevice) -> MTLRenderPipelineState?
    private(set) var fallback: FallbackWell?

    // Target physics state
    var gravity: Float = 1.0 { didSet { requestStaticFrame() } }
    var ambientSpeed: Float = 1.0
    var desktopBounds: CGRect = .zero {
        didSet { if desktopBounds != oldValue { requestStaticFrame() } }
    }

    private var targetHover: Float = 0
    private var targetDrag: Float = 0
    private var targetWatching: Float = 0
    private var choosingDestination = false
    var dropModifiers: () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }
    private var targetUpload: Float = 0
    private var targetProgress: Float = 0
    private var targetFeedback: Float = 0
    private var targetAwake: Float = 0
    private var tuckVal: Float = 0 {
        didSet { if tuckVal == 0, oldValue > 0 { onChewEnd?() } }
    }
    var isChewing: Bool { tuckVal > 0 }
    var onChewEnd: (() -> Void)?
    static let chewDuration: Float = 2.1
    /// Nil when Chewing Sounds is off. Turning it off also cuts the current bite.
    var chewSound: (any ChewSound)? {
        didSet {
            guard oldValue !== chewSound else { return }
            oldValue?.stop()
            soundRequested = false
            updateSound()
        }
    }
    private var soundRequested = false
    /// He can hold the page, mouth open, while slow speakers wake up.
    private static let firstBite: Float = 0.2
    private static let longestHold: Float = 2
    private var holdLeft: Float = 0

    private func cancelChew() {
        tuckVal = 0
        stopSound()
    }

    private func stopSound() {
        if soundRequested { chewSound?.stop() }
        soundRequested = false
    }

    /// Wake the speakers as soon as a file moves so they're ready by the drop.
    private func updateSound() {
        let needed = isPresented && !reduceMotion && (targetWatching > 0 || targetDrag > 0 || tuckVal > 0)
        if !needed {
            stopSound()
        } else if !soundRequested, let chewSound {
            soundRequested = true
            chewSound.wake()
        }
    }

    private func advanceChew(by dt: Float) {
        guard tuckVal > 0 else { return }
        let chewed = (1 - tuckVal) * Self.chewDuration
        var next = chewed + dt
        switch chewSound?.state {
        case .playing(let seconds):
            // Follow the sound even if frames were skipped, but never take back a bite.
            next = max(chewed, seconds)
        case .awake:
            chewSound?.play(from: next)
        case .waking where holdLeft > 0 && next > Self.firstBite:
            holdLeft -= dt
            next = max(chewed, Self.firstBite)
        default:
            break
        }
        tuckVal = max(0, 1 - next / Self.chewDuration)
        // The clip is over. A drag already under way wakes the speakers again.
        if tuckVal == 0 { stopSound() }
    }
    private var pulseVal: Float = 0
    private var errorVal: Float = 0
    private var cursorTarget = SIMD2<Float>(0, 0)

    // Smoothed physics state
    private var sHover: Float = 0
    private var sDrag: Float = 0
    private var sWatching: Float = 0
    private var sUpload: Float = 0
    private var sProgress: Float = 0
    private var sError: Float = 0
    private var sFeedback: Float = 0
    private var sAwake: Float = 0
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

    private enum LastDrop { case none, sent, failed }
    private var lastDrop = LastDrop.none
    /// Without animation an error can't fade, so hold it as long as its message.
    var errorHold: Duration = .seconds(4)
    private var errorReset: Task<Void, Never>?

    init(
        frame: CGRect, metalDevice: MTLDevice? = MTLCreateSystemDefaultDevice(),
        makePipeline: @escaping @MainActor (MTLDevice) -> MTLRenderPipelineState? = { MercuryWellView.defaultPipeline(device: $0) }
    ) {
        self.makePipeline = makePipeline
        super.init(frame: frame, device: metalDevice)
        commonInit()
    }

    required init(coder: NSCoder) {
        makePipeline = { MercuryWellView.defaultPipeline(device: $0) }
        super.init(coder: coder)
        self.device = MTLCreateSystemDefaultDevice()
        commonInit()
    }

    deinit { errorReset?.cancel() }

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
        if pipelineState == nil || commandQueue == nil { installFallback() }
        setupAccessibility()
    }

    static func defaultPipeline(device: MTLDevice) -> MTLRenderPipelineState? {
        pipeline(device: device, fromSource: false) ?? pipeline(device: device, fromSource: true)
    }

    private func installFallback() {
        pipelineState = nil
        let view = FallbackWell(frame: bounds)
        view.autoresizingMask = [.width, .height]
        view.artwork = { [weak self] in
            guard let self else { return .zero }
            let active = self.targetDrag > 0 || self.targetUpload > 0 || self.errorVal > 0
            let offset = active ? SIMD2<Float>.zero : self.restingOffset
            return self.bounds.offsetBy(dx: CGFloat(offset.x) * self.bounds.midX, dy: CGFloat(offset.y) * self.bounds.midY)
        }
        addSubview(view)
        fallback = view
    }

    // MARK: - Accessibility

    private func setupAccessibility() {
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Dropmunk")
        setAccessibilityHelp("Opens Settings. Use the actions menu to choose files to send.")
        setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: "Choose Files…") { [weak self] in self?.request(.chooseFiles) ?? false },
            NSAccessibilityCustomAction(name: "Open Settings") { [weak self] in self?.request(.openSettings) ?? false }
        ])
    }

    private func request(_ action: WellAction) -> Bool {
        guard let interactionDelegate else { return false }
        interactionDelegate.mercuryView(self, perform: action)
        return true
    }

    override func accessibilityPerformPress() -> Bool { request(.openSettings) }

    override func accessibilityValue() -> Any? {
        if targetUpload > 0 { return "Uploading, \(Int((targetProgress * 100).rounded()))%" }
        switch lastDrop {
        case .none: return "Ready"
        case .sent: return "Last drop sent"
        case .failed: return "Last drop failed"
        }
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

    private static var shaderSource: String? {
        guard let url = Bundle.dropmunkResources.url(forResource: "MercuryWell", withExtension: "metal") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    static func pipeline(device: MTLDevice, fromSource: Bool) -> MTLRenderPipelineState? {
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
        pipelineState = makePipeline(device)
        guard pipelineState != nil else {
            NSLog("OSDrop: Failed to create MercuryWell Metal render pipeline from all sources")
            return
        }

        // Metal requires a valid texture binding even when the Glass branch ignores it.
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

    func applyWallpaper(_ frame: WallpaperFrame?) {
        guard frame != nil || wallpaper != nil else { return }
        wallpaper = frame
        if frame == nil, isPresented {
            // Replace the old desktop before the panel moves or rises above a window.
            isPaused = true
            enableSetNeedsDisplay = false
            draw()
        }
        updateFrameRateMode()
    }

    func setUploading(_ active: Bool, progress: Double, resuming: Bool = false) {
        targetProgress = Float(max(0.0, min(1.0, progress)))
        if active && targetUpload == 0 {
            // A new batch can start immediately after the last one's feedback.
            pulseVal = 0
            clearError()
            // Moving an existing upload to a different display shouldn't replay the drop.
            sProgress = resuming ? targetProgress : 0
            cancelChew()
            if isPresented && !reduceMotion && !resuming {
                tuckVal = 1
                holdLeft = Self.longestHold
            }
        } else if !active {
            cancelChew()
        }
        targetUpload = active ? 1.0 : 0.0
        updateFrameRateMode()
    }

    /// He stays awake as long as the upload message, then they fade out together.
    func setFeedback(_ showing: Bool) {
        targetFeedback = showing ? 1 : 0
        updateFrameRateMode()
    }

    /// Shows his face where he rests. Glass is too faint to find over a window.
    func setAwake(_ awake: Bool) {
        targetAwake = awake ? 1 : 0
        updateFrameRateMode()
    }

    func triggerSuccessPulse() {
        // A fast upload can finish before the last bite. Keep chewing.
        clearError()
        lastDrop = .sent
        pulseVal = reduceMotion || fallback != nil ? 0 : 1.0
        sProgress = 1
        targetUpload = 0.0
        updateFrameRateMode()
    }

    func triggerDropRejection() {
        // A rejected drop never joined the queue. Keep the current batch playing.
        if targetUpload > 0 {
            flashError()
        } else {
            triggerErrorFlash()
        }
    }

    func triggerErrorFlash() {
        cancelChew()
        pulseVal = 0
        lastDrop = .failed
        targetUpload = 0.0
        flashError()
    }

    private func flashError() {
        clearError()
        errorVal = 1
        if reduceMotion || fallback != nil {
            errorReset = Task { [weak self, errorHold] in
                do { try await Task.sleep(for: errorHold) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.clearError()
                self.updateFrameRateMode()
            }
        }
        updateFrameRateMode()
    }

    private func clearError() {
        errorReset?.cancel()
        errorReset = nil
        errorVal = 0
        sError = 0
    }

    func setPresentation(visible: Bool, reduceMotion: Bool) {
        let presented = visible && pipelineState != nil
        guard presented != isPresented || self.reduceMotion != reduceMotion else { return }
        isPresented = presented
        self.reduceMotion = reduceMotion
        if !isPresented || reduceMotion {
            if targetWatching > 0 && targetDrag == 0 { cursorTarget = .zero }
            targetWatching = 0
            sWatching = 0
            cancelChew()
            pulseVal = 0
            clearError()
        }
        updateFrameRateMode()
    }

    func requestStaticFrame() {
        if let fallback {
            fallback.state = .init(
                active: targetDrag > 0, failed: errorVal > 0,
                progress: targetUpload > 0 ? Double(targetProgress) : nil
            )
            fallback.needsDisplay = true
            return
        }
        if isPresented && isPaused { needsDisplay = true }
    }

    private var animationFrameRate: Int? {
        guard isPresented, !reduceMotion else { return nil }
        let moving = abs(sHover - targetHover) > 0.01 || abs(sDrag - targetDrag) > 0.01
            || abs(sWatching - targetWatching) > 0.01 || sFeedback != targetFeedback || sAwake != targetAwake
            || abs(sUpload - targetUpload) > 0.01 || (targetUpload > 0 && abs(sProgress - targetProgress) > 0.01)
            || simd_distance_squared(sCursor, cursorTarget) > 0.0001
            || tuckVal > 0 || pulseVal > 0 || errorVal > 0 || sError > 0.01 || didDragWindow
        if moving { return 120 }
        // A stationary pointer can sleep. Keep the drop target and upload ring alive.
        return targetDrag > 0 || targetUpload > 0 ? 30 : nil
    }

    private func updateFrameRateMode() {
        updateSound()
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

    /// Use the transparent animation margin near the desktop edges. Both the
    /// resting artwork and the popover arrow follow the center of this rect.
    func restingFrame(for panel: CGRect) -> CGRect {
        guard !panel.isEmpty, !desktopBounds.isEmpty else { return panel }
        func shift(_ gap: CGFloat) -> CGFloat {
            // Taper to zero at the default 24 pt inset and leave room for hover.
            min(panel.width * 0.15, max(0, (24 - gap) / 2))
        }
        let dx = shift(desktopBounds.maxX - panel.maxX) - shift(panel.minX - desktopBounds.minX)
        let dy = shift(desktopBounds.maxY - panel.maxY) - shift(panel.minY - desktopBounds.minY)
        return panel.insetBy(dx: abs(dx), dy: abs(dy)).offsetBy(dx: dx, dy: dy)
    }

    private var restingOffset: SIMD2<Float> {
        guard let panel = window?.frame, !panel.isEmpty else { return .zero }
        let rest = restingFrame(for: panel)
        // Shader coordinates run from -1 to 1 across the panel.
        return SIMD2(Float(2 * (rest.midX - panel.midX) / panel.width),
                     Float(2 * (rest.midY - panel.midY) / panel.height))
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        let dx = local.x - bounds.midX
        let dy = local.y - bounds.midY
        // Retain the full centered drop target as well as the resting ears.
        if hypot(dx, dy) <= max(22, bounds.width * 0.44) { return self }
        let offset = restingOffset
        return hypot(dx - CGFloat(offset.x) * bounds.midX, dy - CGFloat(offset.y) * bounds.midY)
            <= bounds.width * 0.32 ? self : nil
    }

    override func mouseEntered(with event: NSEvent) {
        targetHover = 1.0
        updateCursor(fromWindowPoint: event.locationInWindow)
        interactionDelegate?.mercuryView(self, hoverChanged: true)
        updateFrameRateMode()
    }

    override func mouseMoved(with event: NSEvent) {
        guard !reduceMotion else { return }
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

    /// The existing file-drag monitor supplies screen coordinates. Once the file
    /// enters this well, AppKit's draggingUpdated provides the precise position.
    func watchFile(at point: CGPoint?) {
        guard let point, !reduceMotion, let window, bounds.width > 0 else {
            guard targetWatching != 0 else { return }
            targetWatching = 0
            if targetDrag == 0 { cursorTarget = .zero }
            updateFrameRateMode()
            return
        }
        guard targetDrag == 0 else { return }
        let center = window.frame
        let offset = SIMD2<Float>(Float(point.x - center.midX), Float(point.y - center.midY))
        let gaze = offset / max(Float(bounds.width * 0.5), simd_length(offset))
        // Ignore subpixel eye movements and avoid waking a settled view.
        guard targetWatching == 0 || simd_distance_squared(gaze, cursorTarget) > 0.0004 else { return }
        targetWatching = 1
        cursorTarget = gaze
        updateFrameRateMode()
    }

    /// The drag source can disappear while the pointer is over the target. End
    /// visual tracking even if AppKit didn't deliver a matching draggingExited.
    func finishFileDrag() {
        guard targetWatching > 0 || targetDrag > 0 else { return }
        targetWatching = 0
        targetDrag = 0
        cursorTarget = .zero
        updateFrameRateMode()
    }

    private func updateCursor(fromWindowPoint pt: CGPoint) {
        let local = convert(pt, from: nil)
        guard bounds.width > 0, bounds.height > 0 else { return }
        let offset = targetDrag > 0 ? SIMD2<Float>.zero : restingOffset
        let nx = Float((local.x - bounds.midX) / (bounds.width * 0.5)) - offset.x
        let ny = Float((local.y - bounds.midY) / (bounds.height * 0.5)) - offset.y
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
        let option = dropModifiers().contains(.option)
        if targetDrag == 0 || choosingDestination != option {
            choosingDestination = option
            interactionDelegate?.mercuryViewDragEntered(self, choosingDestination: option)
        } else if reduceMotion {
            return .copy
        }
        targetDrag = 1.0
        updateCursor(fromWindowPoint: sender.draggingLocation)
        updateFrameRateMode()
        return .copy
    }

    private func endDropHover(ended: Bool) {
        defer {
            if ended {
                choosingDestination = false
                finishFileDrag()
                interactionDelegate?.mercuryViewDragEnded(self)
            }
        }
        guard targetDrag > 0 else { return }
        targetDrag = 0
        choosingDestination = false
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
        // Capture the last preview as well as a late Option press at mouse-up.
        let choose = choosingDestination || dropModifiers().contains(.option)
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
        return interactionDelegate?.mercuryView(self, didReceive: items, choosingDestination: choose) ?? false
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

        advanceChew(by: dt)
        if pulseVal > 0 {
            pulseVal = max(0, pulseVal - dt * 1.12)
        }
        if errorVal > 0 {
            errorVal = max(0, errorVal - dt * 0.45)
        }

        let rate: Float = enableSetNeedsDisplay ? 1 : 1.0 - exp(-dt * 10.5)
        sHover += (targetHover - sHover) * rate
        sDrag += (targetDrag - sDrag) * rate
        sWatching += (targetWatching - sWatching) * rate
        sUpload += (targetUpload - sUpload) * rate
        if targetUpload > 0 { sProgress += (targetProgress - sProgress) * rate }
        sError += (errorVal - sError) * rate
        // Linear here and eased in the shader, to match the pill's own fade.
        let step = enableSetNeedsDisplay ? 1 : dt / Float(WhisperHUDPanel.fadeOut)
        sFeedback += min(step, max(-step, targetFeedback - sFeedback))
        sAwake += min(step, max(-step, targetAwake - sAwake))
        sCursor += (cursorTarget - sCursor) * rate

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

        // A crop is valid only at the exact position where it was prepared.
        let current = wallpaper.flatMap { frame in
            frame.displayID == window?.screen?.displayID && frame.windowFrame == window?.frame ? frame : nil
        }
        var uniforms = animationState
        uniforms.bgLuma = current?.luma ?? 0.3
        uniforms.hasWallpaper = current == nil ? 0 : 1

        guard let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: passDesc) else { return }

        enc.setRenderPipelineState(pipelineState)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<MercuryUniforms>.stride, index: 0)
        // Wallpaper textures are immutable. The command buffer retains its own binding.
        enc.setFragmentTexture(current?.texture ?? placeholderTexture, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()

        cmd.present(drawable)
        cmd.commit()
    }

    var animationState: MercuryUniforms {
        // Recenter as a file approaches so the progress ring and pulse fit.
        let chewing = min(1, tuckVal * 9, (1 - tuckVal) * Self.chewDuration / 0.2)
        let activity = max(sWatching, min(1, sDrag + sUpload + chewing), min(1, max(pulseVal, sError) * 5),
                           sFeedback * sFeedback * (3 - 2 * sFeedback))
        return MercuryUniforms(
            cursor: reduceMotion ? .zero : sCursor,
            time: simClock,
            phase: simPhase,
            hover: sHover,
            drag: sDrag,
            upload: sUpload,
            progress: sProgress,
            pulse: pulseVal,
            error: sError,
            gravity: gravity,
            watching: sWatching,
            tuck: tuckVal,
            feedback: sFeedback,
            centerOffset: restingOffset * (1 - activity),
            awake: sAwake
        )
    }
}
