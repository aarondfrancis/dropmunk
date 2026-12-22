import AppKit
import OSDropCore
import SwiftUI
import XCTest
@testable import OSDrop

/// Drives the real views with key, mouse and accessibility events.
final class S3InterfaceTests: XCTestCase {
    // MARK: Editor

    @MainActor
    func testPastingAnR2URLFillsTheBucketAndSaves() async throws {
        let ui = try S3Screen()
        defer { ui.close() }
        var finished = false
        let window = ui.showEditor { finished = true }
        try ui.choose("Cloudflare R2", replacing: "Amazon S3", in: window)
        try await ui.eventually { ui.field("r2.cloudflarestorage", in: window) != nil }
        try ui.enter("Photos", into: "Screenshots", in: window)
        try ui.enter("https://account.r2.cloudflarestorage.com/photos", into: "r2.cloudflarestorage", in: window)
        try await ui.eventually { ui.field("my-files", in: window)?.stringValue == "photos" }
        XCTAssertEqual(ui.field("r2.cloudflarestorage", in: window)?.stringValue, "https://account.r2.cloudflarestorage.com")
        try ui.enter("ACCESSKEY", into: "Access key ID", in: window)
        try ui.enter("secretValue", into: "Secret access key", in: window)
        try await ui.eventually { ui.isEnabled("Save", in: window) == true }
        try ui.activate("Save", in: window)
        try await ui.eventually { finished }

        let saved = try XCTUnwrap(ui.prefs.s3Connections.first)
        XCTAssertEqual(saved.name, "Photos")
        let settings = try XCTUnwrap(ui.prefs.s3Settings(for: saved.id))
        XCTAssertEqual(settings.provider, .r2)
        XCTAssertEqual(settings.region, "auto")
        XCTAssertEqual(settings.endpoint, "https://account.r2.cloudflarestorage.com")
        XCTAssertEqual(settings.bucket, "photos")
        XCTAssertEqual(settings.accessKey, "ACCESSKEY")
        XCTAssertEqual(settings.secretKey, "secretValue")
    }

    @MainActor
    func testConflictingBucketStaysOpenAndExplainsTheProblem() async throws {
        let ui = try S3Screen()
        defer { ui.close() }
        var original = ui.storage()
        original.provider = .r2
        original.region = "auto"
        original.endpoint = "https://account.r2.cloudflarestorage.com"
        let id = try ui.prefs.saveS3(name: "Photos", settings: original)
        var finished = false
        let window = ui.showEditor(id) { finished = true }
        try ui.enter("https://account.r2.cloudflarestorage.com/other", into: "r2.cloudflarestorage", in: window)
        try ui.activate("Save", in: window)
        try await ui.eventually { ui.labels(in: window).contains { $0.contains("The URL points to “other”") } }
        XCTAssertFalse(finished)
        XCTAssertEqual(ui.field("my-files", in: window)?.stringValue, "photos")
        XCTAssertEqual(ui.prefs.s3Settings(for: id), original)
    }

    @MainActor
    func testChangingProviderClearsKeysAndCancelKeepsTheOriginal() async throws {
        let ui = try S3Screen()
        defer { ui.close() }
        let original = ui.storage()
        let id = try ui.prefs.saveS3(name: "Photos", settings: original)
        var finished = false
        let window = ui.showEditor(id) { finished = true }
        XCTAssertEqual(ui.field("Access key ID", in: window)?.stringValue, original.accessKey)
        try ui.choose("Backblaze B2", replacing: "Amazon S3", in: window)
        try await ui.eventually { ui.field("Access key ID", in: window)?.stringValue == "" }
        XCTAssertEqual(ui.field("Secret access key", in: window)?.stringValue, "")
        XCTAssertEqual(ui.field("us-west-004", in: window)?.stringValue, "us-west-004")
        XCTAssertEqual(ui.isEnabled("Save", in: window), false)
        XCTAssertTrue(try ui.sendKey("\u{1b}", code: 53, to: window))
        try await ui.eventually { finished }
        XCTAssertEqual(ui.prefs.s3Settings(for: id), original)
        XCTAssertEqual(ui.prefs.s3Connections.map(\.name), ["Photos"])
    }

    @MainActor
    func testDuplicateSavesASecondDestination() async throws {
        let ui = try S3Screen()
        defer { ui.close() }
        let original = ui.storage()
        let id = try ui.prefs.saveS3(name: "Photos", settings: original)
        var finished = false
        let window = ui.showEditor(id, duplicate: true) { finished = true }
        XCTAssertEqual(ui.field("Screenshots", in: window)?.stringValue, "")
        XCTAssertEqual(ui.isEnabled("Save", in: window), false)
        try ui.enter("Archive", into: "Screenshots", in: window)
        try ui.enter("archive", into: "my-files", in: window)
        try await ui.eventually { ui.isEnabled("Save", in: window) == true }
        XCTAssertTrue(try ui.sendKey("\r", code: 36, to: window))
        try await ui.eventually { finished }
        XCTAssertEqual(ui.prefs.s3Connections.map(\.name), ["Photos", "Archive"])
        XCTAssertEqual(ui.prefs.s3Settings(for: id), original)
        let copy = try XCTUnwrap(ui.prefs.s3Connections.last)
        XCTAssertNotEqual(copy.id, id)
        XCTAssertEqual(ui.prefs.s3Settings(for: copy.id)?.bucket, "archive")
    }

    // MARK: Sharing

    @MainActor
    func testDropDetailsOffersEveryQuickLinkWithoutThePointer() async throws {
        let ui = try S3Screen()
        defer { ui.close() }
        let record = try ui.deliveredDrop()
        var wentBack = false
        let window = ui.showDetails(record) { wentBack = true }
        let quick = ui.quickActions { _ in }
        try await ui.eventually { ui.node("Copy public link", in: window) != nil }
        for link in quick.links {
            ui.board.clearContents()
            try ui.activate(link.label, in: window)
            try await ui.eventually { ui.board.string(forType: .string) != nil }
            let copied = try XCTUnwrap(ui.board.string(forType: .string))
            if let expiry = link.expiry {
                XCTAssertTrue(copied.contains("/shots/a%20file.png?"), copied)
                XCTAssertTrue(copied.contains("X-Amz-Expires=\(expiry.rawValue)&"), copied)
                XCTAssertEqual(ui.board.types?.contains(S3Clipboard.concealed), true)
                try await ui.eventually {
                    ui.labels(in: window).contains { $0.contains("Link copied · Expires in \(expiry.label)") }
                }
            } else {
                XCTAssertEqual(copied, "https://cdn.example.com/shots/a%20file.png")
                XCTAssertEqual(ui.board.types?.contains(S3Clipboard.concealed), false)
            }
        }
        try ui.activate("Copy object path", in: window)
        try await ui.eventually { ui.board.string(forType: .string) == "s3://photos/shots/a file.png" }
        XCTAssertTrue(try ui.sendKey("\u{1b}", code: 53, to: window))
        try await ui.eventually { wentBack }
    }

    @MainActor
    func testRemovingTheDestinationWithdrawsSharing() async throws {
        let ui = try S3Screen()
        defer { ui.close() }
        let record = try ui.deliveredDrop()
        let window = ui.showDetails(record) {}
        try await ui.eventually { ui.node("Copy public link", in: window) != nil }
        XCTAssertTrue(ui.board.setString("unchanged", forType: .string))
        try ui.prefs.removeS3(XCTUnwrap(ui.prefs.s3Connections.first).id)
        try await ui.eventually {
            ui.labels(in: window).contains { $0.contains("original S3 destination is unavailable") }
        }
        XCTAssertNil(ui.node("Copy public link", in: window))
        XCTAssertEqual(ui.board.string(forType: .string), "unchanged")
    }

    @MainActor
    func testDropsRowOpensDetailsAndBackRetryAndChooseFilesReachTheController() async throws {
        let ui = try S3Screen()
        defer { ui.close() }
        var record = try ui.deliveredDrop()
        record.status = .failed
        record.statusDetail = "Connection lost"
        ui.prefs.addOrUpdateDrop(record)
        let controller = SettingsController(preferences: ui.prefs, uploader: DropUploader())
        controller.selectedTab = .recent
        var retries: [UUID] = []
        var choices = 0
        controller.onRetryDrop = { drop, _ in retries.append(drop.id) }
        controller.onChooseFiles = { choices += 1 }
        let screen = FakeScreen(id: 1, frame: CGRect(x: 0, y: 0, width: 1200, height: 800))
        let well = DisplayWell(displayID: 1, screen: screen, preferences: ui.prefs)
        defer { well.remove() }
        let window = ui.show(SettingsPopoverView(controller: controller, well: well), height: 560)
        try await ui.eventually { ui.node("Retry", in: window) != nil }
        let row = try XCTUnwrap(ui.nodes(in: window).first {
            ui.text($0).contains(record.filename) && $0.accessibilityRole?() == .button
        })
        XCTAssertEqual(row.accessibilityPerformPress?(), true)
        try await ui.eventually { controller.selectedDropID != nil }
        try await ui.eventually { ui.node("Back to Drops", in: window) != nil }
        XCTAssertEqual(controller.selectedDropID, record.id)
        try ui.activate("Back to Drops", in: window)
        try await ui.eventually { controller.selectedDropID == nil && ui.node("Retry", in: window) != nil }
        try ui.activate("Retry", in: window)
        try ui.activate("Choose Files", in: window)
        try await ui.eventually { choices == 1 && retries == [record.id] }
        XCTAssertNil(controller.selectedDropID)
    }

    @MainActor
    func testQuickLinksRespondToClicksOnlyWhileVisible() async throws {
        let ui = try S3Screen()
        defer { ui.close() }
        var copied: [S3QuickLink] = []
        let panel = ui.quickActions { copied.append($0) }
        panel.orderFrontRegardless()
        try await ui.eventually { panel.links.allSatisfy { ui.node($0.label, in: panel) != nil } }
        for link in panel.links {
            let frame = try XCTUnwrap(ui.node(link.label, in: panel)?.accessibilityFrame?())
            XCTAssertTrue(panel.frame.contains(frame), "\(link.label): \(frame)")
            try ui.click(panel.convertPoint(fromScreen: CGPoint(x: frame.midX, y: frame.midY)), in: panel)
        }
        try await ui.eventually { copied.count == panel.links.count }
        XCTAssertEqual(copied, panel.links)
        panel.orderOut(nil)
        panel.select(.publicLink)
        XCTAssertEqual(copied, panel.links)
    }
}

/// Hosts views in their own windows. Every copy goes to a private pasteboard.
@MainActor
private final class S3Screen {
    let prefs: DropPreferences
    let board = NSPasteboard.withUniqueName()
    private let suite = "Dropmunk.interface.\(UUID())"
    private let defaults: UserDefaults
    private var windows: [NSWindow] = []

    init() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        prefs = DropPreferences(defaults: defaults, keychain: InMemorySecretStore())
        setAccessibility(true)
    }

    func close() {
        setAccessibility(false)
        for window in windows { window.close() }
        board.releaseGlobally()
        defaults.removePersistentDomain(forName: suite)
    }

    // MARK: Fixtures

    func storage() -> S3Settings {
        var settings = S3Settings()
        settings.bucket = "photos"
        settings.accessKey = "example"
        settings.secretKey = "example-secret"
        return settings
    }

    func deliveredDrop() throws -> DropRecord {
        var settings = storage()
        settings.prefix = "shots"
        settings.afterUpload = .publicLink
        settings.publicBase = "https://cdn.example.com"
        try prefs.saveS3(name: "Photos", settings: settings)
        _ = try prefs.acceptDrops([.file(URL(fileURLWithPath: "/nonexistent/a file.png"))])
        var record = try XCTUnwrap(prefs.recentDrops.first)
        record.status = .delivered
        record.objectKey = "shots/a file.png"
        prefs.addOrUpdateDrop(record)
        return record
    }

    func show(_ view: some View, height: CGFloat) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 380, height: height),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.frame(width: 380, height: height, alignment: .top))
        window.contentView?.layoutSubtreeIfNeeded()
        windows.append(window)
        return window
    }

    func showEditor(_ id: UUID? = nil, duplicate: Bool = false, done: @escaping () -> Void) -> NSWindow {
        show(S3Editor(prefs: prefs, source: id, duplicate: duplicate, done: done), height: 640)
    }

    func showDetails(_ record: DropRecord, back: @escaping () -> Void) -> NSWindow {
        let controller = SettingsController(preferences: prefs, uploader: DropUploader())
        return show(DropDetailsPane(controller: controller, record: record, board: board, back: back), height: 520)
    }

    func quickActions(copy: @escaping (S3QuickLink) -> Void) -> S3QuickActionsPanel {
        let panel = S3QuickActionsPanel(
            publicLink: true, message: CGRect(x: 300, y: 300, width: 200, height: 40), corner: .topRight,
            visibleFrame: CGRect(x: 0, y: 0, width: 1200, height: 800), hover: { _ in }, copy: copy
        )
        windows.append(panel)
        return panel
    }

    func eventually(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: Events

    func views<T: NSView>(_ type: T.Type, in window: NSWindow) -> [T] {
        func collect(_ view: NSView) -> [T] { ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap(collect) }
        return window.contentView.map(collect) ?? []
    }

    func field(_ placeholder: String, in window: NSWindow) -> NSTextField? {
        views(NSTextField.self, in: window).first { $0.placeholderString?.contains(placeholder) == true }
    }

    /// Replace a field through its editor, as Paste does, without the general pasteboard.
    func enter(_ text: String, into placeholder: String, in window: NSWindow) throws {
        let field = try XCTUnwrap(field(placeholder, in: window), placeholder)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        board.clearContents()
        XCTAssertTrue(board.setString(text, forType: .string))
        XCTAssertTrue(editor.readSelection(from: board, type: .string))
    }

    func choose(_ title: String, replacing current: String, in window: NSWindow) throws {
        let popup = try XCTUnwrap(views(NSPopUpButton.self, in: window).first { $0.titleOfSelectedItem == current })
        let menu = try XCTUnwrap(popup.menu)
        menu.update()
        menu.performActionForItem(at: try XCTUnwrap(menu.items.firstIndex { $0.title == title }))
    }

    func sendKey(_ characters: String, code: UInt16, to window: NSWindow) throws -> Bool {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
        ))
        return window.performKeyEquivalent(with: event)
    }

    func click(_ point: CGPoint, in window: NSWindow) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            )))
        }
    }

    // MARK: Accessibility

    /// SwiftUI builds its accessibility tree only once an assistive client asks for it.
    func setAccessibility(_ enabled: Bool) {
        _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                                         with: NSNumber(value: enabled), with: "AXEnhancedUserInterface")
    }

    func nodes(in window: NSWindow) -> [AnyObject] {
        func collect(_ node: AnyObject) -> [AnyObject] {
            [node] + ((node.accessibilityChildren?() ?? nil) ?? []).flatMap { collect($0 as AnyObject) }
        }
        return window.contentView.map { collect($0) } ?? []
    }

    func text(_ node: AnyObject) -> String {
        let label = (node.accessibilityLabel?() ?? nil) ?? ""
        let read: (() -> Any?)? = node.accessibilityValue
        let value = read?() as? String ?? ""
        return label.isEmpty ? value : label
    }

    func labels(in window: NSWindow) -> [String] { nodes(in: window).map(text) }

    func node(_ label: String, in window: NSWindow) -> AnyObject? {
        nodes(in: window).first { text($0).hasPrefix(label) }
    }

    func isEnabled(_ label: String, in window: NSWindow) -> Bool? {
        node(label, in: window)?.isAccessibilityEnabled?()
    }

    func activate(_ label: String, in window: NSWindow) throws {
        let target = try XCTUnwrap(node(label, in: window), label)
        XCTAssertEqual(target.accessibilityPerformPress?(), true, label)
    }
}
