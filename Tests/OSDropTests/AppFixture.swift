import AppKit
import os
import XCTest
@testable import OSDrop
import OSDropCore

/// A display that needs no hardware. AppKit still lays out real windows in its frame.
final class FakeScreen: NSScreen {
    private let id: CGDirectDisplayID
    private let area: CGRect
    private let scale: CGFloat

    init(id: CGDirectDisplayID, frame: CGRect, scale: CGFloat = 2) {
        self.id = id
        area = frame
        self.scale = scale
        super.init()
    }

    override var frame: NSRect { area }
    // Leave space for a menu bar.
    override var visibleFrame: NSRect { CGRect(x: area.minX, y: area.minY, width: area.width, height: area.height - 25) }
    override var backingScaleFactor: CGFloat { scale }
    override var deviceDescription: [NSDeviceDescriptionKey: Any] { [.init("NSScreenNumber"): id] }
    var center: CGPoint { CGPoint(x: area.midX, y: area.midY) }
}

/// Records uploads for one test. Its unique host keeps concurrent and late requests apart.
final class UploadReceiver: Sendable {
    private struct State {
        var paths: [String] = []
        var held: [HeldUpload] = []
        var holding: Bool
    }

    let host = "\(UUID().uuidString.lowercased()).example.com"
    private let state: OSAllocatedUnfairLock<State>

    init(holding: Bool = false) {
        state = OSAllocatedUnfairLock(uncheckedState: State(holding: holding))
        HeldUpload.receivers.withLock { $0[host] = self }
    }

    var paths: [String] { state.withLock { $0.paths } }
    func url(_ path: String) -> String { "https://\(host)\(path)" }

    func release() {
        let held = state.withLockUnchecked { state in
            state.holding = false
            defer { state.held.removeAll() }
            return state.held
        }
        held.forEach { $0.finish() }
    }

    func remove() { HeldUpload.receivers.withLock { $0[host] = nil } }

    fileprivate func receive(_ upload: HeldUpload) {
        let hold = state.withLockUnchecked { state in
            state.paths.append(upload.request.url?.path ?? "")
            if state.holding { state.held.append(upload) }
            return state.holding
        }
        if !hold { upload.finish() }
    }
}

final class HeldUpload: URLProtocol, @unchecked Sendable {
    fileprivate static let receivers = OSAllocatedUnfairLock(initialState: [String: UploadReceiver]())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let receiver = Self.receivers.withLock({ $0[request.url?.host ?? ""] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        receiver.receive(self)
    }

    fileprivate func finish() {
        let url = request.url!
        let response = HTTPURLResponse(url: url, statusCode: url.path == "/fail" ? 500 : 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class AppFixture {
    let app: AppDelegate
    let prefs: DropPreferences
    let receiver: UploadReceiver
    private(set) var announcements: [String] = []

    init(
        _ test: XCTestCase, path: String = "/drops", holding: Bool = false,
        makeView: @escaping @MainActor (CGRect) -> MercuryWellView = { MercuryWellView(frame: $0) }
    ) throws {
        _ = NSApplication.shared
        let suite = "OSDrop.access.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let receiver = UploadReceiver(holding: holding)
        test.addTeardownBlock {
            receiver.remove()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let prefs = DropPreferences(defaults: defaults, keychain: InMemorySecretStore(), historyDirectory: dir)
        prefs.widgetSize = 116
        prefs.cornerInset = 0
        try prefs.saveWebhook(name: "Files", endpoint: receiver.url(path), signingKey: "")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeldUpload.self]
        var announce: @MainActor (String) -> Void = { _ in }
        app = AppDelegate(
            preferences: prefs, uploader: DropUploader(configuration: config), pasteboard: .withUniqueName()
        ) { id, screen in
            let well = DisplayWell(
                displayID: id, screen: screen, preferences: prefs, wallpaperSource: { _ in nil }, makeView: makeView
            )
            well.panel.alphaValue = 0
            well.panel.ignoresMouseEvents = true
            well.hud.alphaValue = 0
            well.announce = { announce($0) }
            return well
        }
        self.prefs = prefs
        self.receiver = receiver
        announce = { [weak self] in self?.announcements.append($0) }
    }

    func close() {
        receiver.release()
        app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
    }

    func wait(_ message: String, until done: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(done(), message, file: file, line: line)
    }
}
