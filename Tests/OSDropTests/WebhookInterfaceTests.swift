import AppKit
import OSDropCore
import SwiftUI
import XCTest
@testable import OSDrop

/// Drives the real webhook editor with the same events as the S3 editor tests.
final class WebhookInterfaceTests: XCTestCase {
    private let httpsMessage = "macOS requires HTTPS for .test and .internal addresses."

    @MainActor
    func testHTTPTestAddressStaysOpenUntilItUsesHTTPS() async throws {
        let ui = try S3Screen()
        defer { ui.close() }
        var finished = false
        let window = ui.show(WebhookEditor(prefs: ui.prefs, id: nil) { finished = true }, height: 480)
        try ui.enter("Local", into: "Receipts", in: window)
        try ui.enter("http://app.test/drops", into: "example.com/drops", in: window)
        try await ui.eventually { ui.isEnabled("Save", in: window) == true }
        try ui.activate("Save", in: window)
        try await ui.eventually { ui.labels(in: window).contains(self.httpsMessage) }
        XCTAssertFalse(finished)
        XCTAssertEqual(ui.field("example.com/drops", in: window)?.stringValue, "http://app.test/drops")
        XCTAssertTrue(ui.prefs.webhookConnections.isEmpty)

        try ui.enter("https://app.test/drops", into: "example.com/drops", in: window)
        try ui.activate("Save", in: window)
        try await ui.eventually { finished }
        let saved = try XCTUnwrap(ui.prefs.webhookConnections.first)
        XCTAssertEqual(saved.name, "Local")
        XCTAssertEqual(ui.prefs.webhookSettings(for: saved.id)?.endpoint, "https://app.test/drops")
    }

    @MainActor
    func testRejectedEditExplainsHTTPSAndCancelKeepsTheOriginal() async throws {
        let ui = try S3Screen()
        defer { ui.close() }
        let id = try ui.prefs.saveWebhook(name: "Files", endpoint: "https://os.home.internal/drops", signingKey: "key")
        var finished = false
        let window = ui.show(WebhookEditor(prefs: ui.prefs, id: id) { finished = true }, height: 480)
        try ui.enter("http://os.home.internal/drops", into: "example.com/drops", in: window)
        try ui.activate("Save", in: window)
        try await ui.eventually { ui.labels(in: window).contains(self.httpsMessage) }
        XCTAssertFalse(finished)
        XCTAssertTrue(try ui.sendKey("\u{1b}", code: 53, to: window))
        try await ui.eventually { finished }
        XCTAssertEqual(ui.prefs.webhookSettings(for: id)?.endpoint, "https://os.home.internal/drops")
        XCTAssertEqual(ui.prefs.webhookSettings(for: id)?.signingKey, "key")
    }
}
