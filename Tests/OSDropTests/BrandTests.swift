import AVFoundation
import AppKit
import MetalKit
import XCTest
import OSDropCore
@testable import OSDrop

final class BrandTests: XCTestCase {
    @MainActor
    func testChewSoundMatchesAnimation() throws {
        let url = try XCTUnwrap(Bundle.dropmunkResources.url(forResource: "Chomp", withExtension: "wav"))
        let clip = try AVAudioPlayer(contentsOf: url)
        XCTAssertEqual(Float(clip.duration), MercuryWellView.chewDuration, accuracy: 0.001)
    }

    @MainActor
    func testAnimationFollowsTheSoundAndMutingStopsIt() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Requires Metal") }
        let view = MercuryWellView(frame: .init(x: 0, y: 0, width: 148, height: 148))
        view.setPresentation(visible: true, reduceMotion: false)
        defer { view.setPresentation(visible: false, reduceMotion: false) }
        let sound = FakeChew()
        view.chewSound = sound
        XCTAssertEqual(sound.log, [], "The speakers should sleep until there's a file")
        view.setUploading(true, progress: 0)
        XCTAssertEqual(sound.log, ["wake"])
        sound.state = .awake
        view.advanceAnimation(by: 0.1)
        XCTAssertEqual(sound.log, ["wake", "play"])
        XCTAssertEqual(sound.playedFrom, 0.1, accuracy: 0.001)
        let started = view.animationState.tuck
        sound.state = .playing(0.02)
        view.advanceAnimation(by: 0.01)
        XCTAssertEqual(view.animationState.tuck, started, accuracy: 0.001, "A late start shouldn't take back a bite")
        sound.state = .playing(MercuryWellView.chewDuration / 2)
        view.advanceAnimation(by: 0.01)
        XCTAssertEqual(view.animationState.tuck, 0.5, accuracy: 0.001)

        sound.log = []
        view.chewSound = nil
        XCTAssertEqual(sound.log, ["stop"])
        view.advanceAnimation(by: 0.1)
        XCTAssertGreaterThan(view.animationState.tuck, 0, "Muting shouldn't cut the animation")

        view.triggerErrorFlash()
        view.chewSound = sound
        view.setUploading(true, progress: 0)
        view.triggerErrorFlash()
        XCTAssertEqual(sound.log, ["stop", "wake", "stop"])
        sound.log = []
        view.setUploading(true, progress: 0.5, resuming: true)
        view.triggerSuccessPulse()
        view.setPresentation(visible: true, reduceMotion: true)
        view.setUploading(true, progress: 0)
        XCTAssertEqual(sound.log, [])
    }

    /// Bluetooth headphones can take longer to wake than the whole clip lasts.
    @MainActor
    func testFirstBiteWaitsForSlowSpeakers() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Requires Metal") }
        let view = MercuryWellView(frame: .init(x: 0, y: 0, width: 148, height: 148))
        view.setPresentation(visible: true, reduceMotion: false)
        defer { view.setPresentation(visible: false, reduceMotion: false) }
        let sound = FakeChew()
        view.chewSound = sound
        let drag = DropDrag()
        drag.draggingPasteboard.clearContents()
        drag.draggingPasteboard.writeObjects([URL(fileURLWithPath: "/tmp/a.pdf") as NSURL])
        XCTAssertEqual(view.draggingEntered(drag), .copy)
        XCTAssertEqual(sound.log, ["wake"], "Dragging should wake the speakers before the drop")
        view.draggingExited(drag)
        XCTAssertEqual(sound.log, ["wake", "stop"])

        sound.log = []
        view.setUploading(true, progress: 0)
        sound.state = .waking
        for _ in 0..<15 { view.advanceAnimation(by: 0.1) }
        XCTAssertEqual(view.animationState.tuck, 1 - 0.2 / MercuryWellView.chewDuration, accuracy: 0.001)
        view.triggerSuccessPulse()
        sound.state = .awake
        view.advanceAnimation(by: 0.01)
        XCTAssertEqual(sound.log, ["wake", "play"])
        XCTAssertEqual(sound.playedFrom, 0.21, accuracy: 0.001, "He shouldn't miss a bite")

        view.triggerErrorFlash()
        view.setUploading(true, progress: 0)
        sound.state = .waking
        for _ in 0..<45 { view.advanceAnimation(by: 0.1) }
        XCTAssertEqual(view.animationState.tuck, 0, "He shouldn't wait forever")
        view.triggerErrorFlash()
        view.setUploading(true, progress: 0)
        sound.state = .unavailable
        for _ in 0..<22 { view.advanceAnimation(by: 0.1) }
        XCTAssertEqual(view.animationState.tuck, 0, "Without a sound there's nothing to wait for")
    }

    @MainActor
    func testChewingSoundsAreOptInOnEveryDisplay() throws {
        let fixture = try AppFixture(self)
        defer { fixture.close() }
        let app = fixture.app
        var made = 0
        app.makeChewSound = { made += 1; return FakeChew() }
        app.setupPopover()
        app.reconcileDisplays(NSScreen.screens)
        guard !app.wells.isEmpty else { throw XCTSkip("Requires a display") }
        XCTAssertTrue(app.wells.allSatisfy { $0.view.chewSound == nil })
        fixture.prefs.chewingSounds = true
        app.settingsController.onRendererSettingsChanged?()
        app.settingsController.onRendererSettingsChanged?()
        XCTAssertTrue(app.wells.allSatisfy { $0.view.chewSound != nil })
        XCTAssertEqual(made, app.wells.count, "Other settings shouldn't replace the player")
        fixture.prefs.chewingSounds = false
        app.settingsController.onRendererSettingsChanged?()
        XCTAssertTrue(app.wells.allSatisfy { $0.view.chewSound == nil })
    }

    /// The app and the icon builder use one transparent render. Regenerate it
    /// explicitly on a Metal Mac. Ordinary tests and CI never modify assets,
    /// but they do fail when the shader no longer matches the shipped render.
    @MainActor
    func testMascotPortrait() throws {
        let output = ProcessInfo.processInfo.environment["DROPMUNK_ARTWORK_DIR"]
        let snapshot = try WellSnapshot(side: 1024)
        let portrait = try snapshot.image(MercuryUniforms(drag: 1))
        let bitmap = NSBitmapImageRep(cgImage: portrait)
        let center = snapshot.side / 2
        let forehead = try XCTUnwrap(bitmap.colorAt(x: center, y: center))
        XCTAssertGreaterThan(forehead.redComponent - forehead.blueComponent, 0.45)
        XCTAssertGreaterThan(forehead.alphaComponent, 0.8)
        XCTAssertEqual(bitmap.colorAt(x: 0, y: 0)?.alphaComponent, 0)
        if let output {
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: output).appendingPathComponent("Dropmunk.png"), options: .atomic)
            return
        }

        let url = try XCTUnwrap(Bundle.dropmunkResources.url(forResource: "Dropmunk", withExtension: "png"))
        let shipped = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url))?.cgImage)
        XCTAssertEqual(shipped.width, snapshot.side)
        XCTAssertEqual(shipped.height, snapshot.side)
        let expected = try thumbnail(shipped)
        let drift = try difference(expected, thumbnail(portrait))
        // A sleepy face is the smallest change that must count as drift.
        let asleep = try difference(expected, thumbnail(snapshot.image(MercuryUniforms())))
        let message = "Dropmunk.png no longer matches the shader. Regenerate it as the README describes."
        XCTAssertLessThan(drift.mean, 0.5, message)
        XCTAssertLessThan(drift.worst, 6, message)
        XCTAssertGreaterThan(asleep.worst, 6, "The comparison should notice a different expression")
    }

    /// Averaging blocks of pixels hides small GPU differences at the edges.
    private func thumbnail(_ image: CGImage) throws -> [UInt8] {
        let side = 64
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        return bytes
    }

    /// Differences per channel, alpha included, out of 255.
    private func difference(_ a: [UInt8], _ b: [UInt8]) -> (mean: Double, worst: Int) {
        let deltas = zip(a, b).map { abs(Int($0) - Int($1)) }
        return (Double(deltas.reduce(0, +)) / Double(deltas.count), deltas.max() ?? 0)
    }

    @MainActor
    func testMenuMarkUsesTransparentStripesAndShipsWithPortrait() throws {
        let image = DropmunkBrand.menuBarImage()
        XCTAssertEqual(image.size, NSSize(width: 18, height: 18))
        XCTAssertTrue(image.isTemplate)
        let pixels = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        let y = pixels.pixelsHigh / 3
        let alpha = try (0..<pixels.pixelsWide).map { try XCTUnwrap(pixels.colorAt(x: $0, y: y)).alphaComponent }
        let transitions = zip(alpha, alpha.dropFirst()).filter { $0 > 0.5 && $1 < 0.5 }
        XCTAssertEqual(transitions.count, 4, "Three transparent stripes and the outside edge")
        XCTAssertNotNil(DropmunkBrand.portrait)
    }

    @MainActor
    func testWelcomeAppearsOnceAndSkipsPreviouslyConfiguredInstalls() throws {
        let suite = "Dropmunk.welcome." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = InMemorySecretStore()
        let prefs = DropPreferences(defaults: defaults, keychain: keychain)
        XCTAssertTrue(WelcomeWindow.takeLaunchHint(for: prefs, defaults: defaults))
        let reopened = DropPreferences(defaults: defaults, keychain: keychain)
        XCTAssertFalse(WelcomeWindow.takeLaunchHint(for: reopened, defaults: defaults))

        defaults.removePersistentDomain(forName: suite)
        defaults.set("https://example.com/file", forKey: "osdrop.endpointURL")
        let migrated = DropPreferences(defaults: defaults, keychain: keychain)
        XCTAssertFalse(WelcomeWindow.takeLaunchHint(for: migrated, defaults: defaults))
        try migrated.removeWebhook(XCTUnwrap(migrated.webhookConnections.first?.id))
        XCTAssertFalse(WelcomeWindow.takeLaunchHint(for: migrated, defaults: defaults))
    }

    @MainActor
    func testFileGazeSleepsOnAStationaryDragAndClearsOnRelease() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Requires Metal") }
        _ = NSApplication.shared
        let panel = DropPanel(frame: NSRect(x: 0, y: 0, width: 148, height: 148))
        let well = panel.mercuryView
        well.setPresentation(visible: true, reduceMotion: false)
        defer { well.setPresentation(visible: false, reduceMotion: false) }
        let point = CGPoint(x: panel.frame.midX - 450, y: panel.frame.midY + 450)
        well.watchFile(at: point)
        XCTAssertFalse(well.isPaused)
        for _ in 0..<7 { well.advanceAnimation(by: 0.1) }
        XCTAssertGreaterThan(well.animationState.watching, 0.99)
        XCTAssertEqual(well.animationState.cursor.x, -0.707, accuracy: 0.01)
        XCTAssertEqual(well.animationState.cursor.y, 0.707, accuracy: 0.01)
        XCTAssertTrue(well.isPaused)
        well.watchFile(at: CGPoint(x: point.x + 1, y: point.y + 1))
        XCTAssertTrue(well.isPaused, "A pixel at the far end of the display shouldn't start the display link")
        well.watchFile(at: CGPoint(x: panel.frame.maxX + 300, y: panel.frame.midY))
        for _ in 0..<7 { well.advanceAnimation(by: 0.1) }
        XCTAssertGreaterThan(well.animationState.cursor.x, 0.99)
        well.finishFileDrag()
        for _ in 0..<7 { well.advanceAnimation(by: 0.1) }
        XCTAssertEqual(well.animationState.watching, 0, accuracy: 0.001)
        XCTAssertTrue(well.isPaused)

        well.setPresentation(visible: true, reduceMotion: true)
        well.watchFile(at: point)
        well.advanceAnimation(by: 0.1)
        XCTAssertEqual(well.animationState.watching, 0)
        XCTAssertEqual(well.animationState.cursor, .zero)
        well.triggerSuccessPulse()
        XCTAssertEqual(well.animationState.pulse, 0)
        XCTAssertTrue(well.isPaused)
    }

    @MainActor
    func testPaperTucksOncePerUploadAndNeverOnResumeOrWithReducedMotion() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Requires Metal") }
        let view = MercuryWellView(frame: .init(x: 0, y: 0, width: 148, height: 148))
        view.setPresentation(visible: true, reduceMotion: false)
        defer { view.setPresentation(visible: false, reduceMotion: false) }
        view.setUploading(true, progress: 0.08)
        view.advanceAnimation(by: 0.05)
        let first = view.animationState.tuck
        XCTAssertGreaterThan(first, 0)
        XCTAssertLessThan(first, 1)
        view.setUploading(true, progress: 0.09)
        XCTAssertEqual(view.animationState.tuck, first)
        view.triggerSuccessPulse()
        view.advanceAnimation(by: 0.45)
        XCTAssertGreaterThan(view.animationState.tuck, 0, "Fast uploads should finish chewing")
        view.advanceAnimation(by: MercuryWellView.chewDuration)
        XCTAssertEqual(view.animationState.tuck, 0)
        view.triggerSuccessPulse()

        view.setUploading(true, progress: 0.09, resuming: true)
        XCTAssertEqual(view.animationState.tuck, 0)
        XCTAssertEqual(view.animationState.progress, 0.09, accuracy: 0.001)
        view.triggerErrorFlash()
        view.setUploading(true, progress: 0.08)
        XCTAssertEqual(view.animationState.tuck, 1)
        view.setPresentation(visible: true, reduceMotion: true)
        XCTAssertEqual(view.animationState.tuck, 0)
        view.triggerSuccessPulse()
        view.setUploading(true, progress: 0.08)
        XCTAssertEqual(view.animationState.tuck, 0)
        XCTAssertTrue(view.isPaused)
    }

    /// Choose Files and Retry start an upload without a drag to wake him up first.
    @MainActor
    func testUploadWithoutADragEasesIn() throws {
        let snapshot = try WellSnapshot(side: 128)
        let view = MercuryWellView(frame: .init(x: 0, y: 0, width: 148, height: 148))
        view.desktopBounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let panel = NSPanel(contentRect: CGRect(x: 1052, y: 652, width: 148, height: 148),
                            styleMask: .borderless, backing: .buffered, defer: true)
        panel.contentView = view
        view.setPresentation(visible: true, reduceMotion: false)
        defer {
            view.setPresentation(visible: false, reduceMotion: false)
            panel.contentView = nil
        }
        let resting = view.animationState
        XCTAssertGreaterThan(resting.centerOffset.x, 0.1)
        view.setUploading(true, progress: 0)
        let start = view.animationState
        XCTAssertEqual(start.tuck, 1)
        XCTAssertEqual(start.centerOffset, resting.centerOffset, "He shouldn't jump to the center")
        let change = zip(try snapshot.draw(0, start), try snapshot.draw(0, resting)).map { abs(Int($0) - Int($1)) }.max()
        XCTAssertLessThan(try XCTUnwrap(change), 26, "He shouldn't turn orange in one frame")
        for _ in 0..<15 { view.advanceAnimation(by: 1 / 60) }
        XCTAssertEqual(view.animationState.centerOffset, .zero)
    }

    @MainActor
    func testFaceStaysUntilTheUploadMessageFades() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Requires Metal") }
        let snapshot = try WellSnapshot(side: 128)
        let view = MercuryWellView(frame: .init(x: 0, y: 0, width: 148, height: 148))
        view.setPresentation(visible: true, reduceMotion: false)
        defer { view.setPresentation(visible: false, reduceMotion: false) }
        func orange() throws -> Int {
            let pixels = try snapshot.draw(0, view.animationState)
            return stride(from: 0, to: pixels.count, by: 4).filter {
                abs(Int(pixels[$0]) - Int(pixels[$0 + 2])) > 60 && pixels[$0 + 3] > 200
            }.count
        }
        func run(_ seconds: Float) { for _ in 0..<Int(seconds * 60) { view.advanceAnimation(by: 1 / 60) } }
        XCTAssertEqual(try orange(), 0)
        view.setFeedback(true)
        view.setUploading(true, progress: 1)
        run(0.5)
        view.triggerSuccessPulse()
        run(4)
        XCTAssertEqual(view.animationState.tuck, 0)
        XCTAssertEqual(view.animationState.pulse, 0)
        XCTAssertGreaterThan(try orange(), 2000, "The message is still up")
        XCTAssertTrue(view.isPaused, "Holding still shouldn't cost frames")

        view.setFeedback(false)
        XCTAssertFalse(view.isPaused)
        run(0.1)
        XCTAssertEqual(view.animationState.feedback, 0.55, accuracy: 0.05)
        run(0.15)
        XCTAssertEqual(try orange(), 0)
        XCTAssertTrue(view.isPaused)
    }

    @MainActor
    func testSlowSpeakersDontDropHimMidBite() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Requires Metal") }
        let f = try AppFixture(self, holding: true)
        defer { f.close() }
        f.app.reconcileDisplays([FakeScreen(id: 504, frame: CGRect(x: 0, y: 0, width: 1400, height: 900))])
        let well = try XCTUnwrap(f.app.wells.first)
        let view = well.view
        XCTAssertTrue(f.app.mercuryView(view, didReceive: [.png(Data([1]))]))
        try await f.wait("Upload started") { f.receiver.paths.count == 1 }
        f.receiver.release()
        try await f.wait("Upload finished") { well.hud.current?.kind == .success }
        // Restart the chew here so real frames can't finish it first. Keep the result up.
        view.setPresentation(visible: true, reduceMotion: false)
        let sound = FakeChew()
        view.chewSound = sound
        view.setUploading(false, progress: 0)
        view.setUploading(true, progress: 1)
        sound.state = .waking
        view.triggerSuccessPulse()
        for _ in 0..<20 { view.advanceAnimation(by: 0.1) }
        well.hud.hide(immediate: true)
        XCTAssertEqual(well.hud.feedback, .none)
        XCTAssertTrue(view.isChewing)
        XCTAssertEqual(well.panel.level, .floating, "Let him finish chewing")
        for _ in 0..<50 { view.advanceAnimation(by: 0.1) }
        XCTAssertFalse(view.isChewing)
        try await f.wait("He should settle after the last bite") {
            well.panel.level.rawValue < NSWindow.Level.normal.rawValue
        }
    }

    @MainActor
    func testRejectedSecondDropPreservesUploadFeedback() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Requires Metal") }
        let f = try AppFixture(self, holding: true)
        defer { f.close() }
        f.app.reconcileDisplays([FakeScreen(id: 503, frame: CGRect(x: 0, y: 0, width: 1400, height: 900))])
        let well = try XCTUnwrap(f.app.wells.first)
        let view = well.view
        view.setPresentation(visible: true, reduceMotion: false)
        let sound = FakeChew()
        view.chewSound = sound
        XCTAssertTrue(f.app.mercuryView(view, didReceive: [.png(Data([1]))]))
        try await f.wait("First upload started") { f.receiver.paths.count == 1 }
        // Restart the tuck because real frames can finish it while we await the receiver.
        view.setUploading(false, progress: 0)
        view.setUploading(true, progress: 0.25)
        view.advanceAnimation(by: 0.05)
        let first = view.animationState
        XCTAssertGreaterThan(first.tuck, 0)
        XCTAssertLessThan(first.tuck, 1)
        XCTAssertEqual(sound.log.last, "wake")
        sound.log = []

        XCTAssertFalse(f.app.mercuryView(view, didReceive: [.png(Data())]))
        XCTAssertEqual(well.hud.current?.kind, .error)
        XCTAssertEqual(view.accessibilityValue() as? String, "Uploading, 25%")
        XCTAssertEqual(view.animationState.tuck, first.tuck)
        view.setUploading(true, progress: 0.5)
        XCTAssertEqual(view.accessibilityValue() as? String, "Uploading, 50%")
        XCTAssertEqual(view.animationState.progress, first.progress)
        XCTAssertEqual(view.animationState.tuck, first.tuck)
        view.advanceAnimation(by: 0.05)
        XCTAssertGreaterThan(view.animationState.progress, first.progress)
        XCTAssertGreaterThan(view.animationState.error, 0)
        XCTAssertEqual(sound.log, [], "A rejected drop shouldn't stop or restart the sound")

        f.receiver.release()
        try await f.wait("Original upload finished") { well.hud.current?.kind == .success }
        XCTAssertEqual(f.receiver.paths.count, 1)
        XCTAssertEqual(view.accessibilityValue() as? String, "Last drop sent")
    }

    @MainActor
    func testFeedbackNeverBleedsIntoTheNextBatch() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Requires Metal") }
        let view = MercuryWellView(frame: .init(x: 0, y: 0, width: 148, height: 148))
        view.setPresentation(visible: true, reduceMotion: false)
        defer { view.setPresentation(visible: false, reduceMotion: false) }
        view.setUploading(true, progress: 0.64)
        view.advanceAnimation(by: 0.1)
        view.triggerSuccessPulse()
        view.advanceAnimation(by: 0.1)
        XCTAssertEqual(view.animationState.progress, 1, "The ring should fade out full")
        XCTAssertGreaterThan(view.animationState.pulse, 0)
        view.setUploading(true, progress: 0.1)
        XCTAssertEqual(view.animationState.pulse, 0)
        XCTAssertLessThan(view.animationState.progress, 0.11)
        view.triggerErrorFlash()
        view.advanceAnimation(by: 0.1)
        XCTAssertGreaterThan(view.animationState.error, 0)
        view.setUploading(true, progress: 0.2)
        XCTAssertEqual(view.animationState.error, 0)
    }
}

@MainActor
private final class FakeChew: ChewSound {
    var state = ChewSoundState.asleep
    var log: [String] = []
    var playedFrom: Float = -1
    func wake() { log.append("wake") }
    func play(from seconds: Float) {
        log.append("play")
        playedFrom = seconds
        state = .playing(seconds)
    }
    func stop() {
        log.append("stop")
        state = .asleep
    }
}
