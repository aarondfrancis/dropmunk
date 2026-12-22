import AppKit
import OSDropCore
import XCTest
@testable import OSDrop

final class S3ClipboardTests: XCTestCase {
    @MainActor
    func testSharingRechecksHistoryAndCurrentDestinationBeforeCopying() throws {
        let suite = "Dropmunk.sharing.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let prefs = DropPreferences(defaults: defaults, keychain: InMemorySecretStore(), historyDirectory: directory)
        var settings = S3Settings()
        settings.bucket = "photos"
        settings.accessKey = "example"
        settings.secretKey = "example"
        settings.afterUpload = .publicLink
        settings.publicBase = "https://cdn.example.com"
        let id = try prefs.saveS3(name: "Photos", settings: settings)
        _ = try prefs.acceptDrops([.png(Data([1]))])
        var record = try XCTUnwrap(prefs.recentDrops.first)
        record.status = .delivered
        record.objectKey = "a file.png"
        prefs.addOrUpdateDrop(record)

        XCTAssertEqual(try S3Clipboard.copyDelivered(record, from: prefs, action: .publicLink, to: board), "Link copied")
        XCTAssertEqual(board.string(forType: .string), "https://cdn.example.com/a%20file.png")
        settings.afterUpload = .none
        try prefs.saveS3(id: id, name: "Photos", settings: settings)
        for expiry in S3Expiry.allCases {
            _ = try S3Clipboard.copyDelivered(record, from: prefs, action: .temporary, expiry: expiry, to: board)
            let link = try XCTUnwrap(board.string(forType: .string))
            XCTAssertTrue(link.contains("X-Amz-Expires=\(expiry.rawValue)&"))
            XCTAssertTrue(link.contains("X-Amz-Signature="))
        }
        _ = try S3Clipboard.copyDelivered(record, from: prefs, action: .path, to: board)
        XCTAssertThrowsError(try S3Clipboard.copyDelivered(record, from: prefs, action: .publicLink, to: board))
        prefs.clearHistory()
        XCTAssertThrowsError(try S3Clipboard.copyDelivered(record, from: prefs, action: .temporary, to: board))
        prefs.addOrUpdateDrop(record)
        try prefs.removeS3(id)
        XCTAssertThrowsError(try S3Clipboard.copyDelivered(record, from: prefs, action: .temporary, to: board))
        XCTAssertEqual(board.string(forType: .string), "s3://photos/a file.png")
    }

    @MainActor
    func testOnePasteboardWriteInDropOrder() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var settings = S3Settings()
        settings.bucket = "archive"
        settings.publicBase = "https://example.org/root/"
        let title = try S3Clipboard.copy(["Z 1.png", "A#2.png"], settings: settings, action: .publicLink, to: board)
        XCTAssertEqual(title, "2 links copied")
        let expected = "https://example.org/root/Z%201.png\nhttps://example.org/root/A%232.png"
        XCTAssertEqual(board.string(forType: .string), expected)
        XCTAssertThrowsError(try S3Clipboard.copy(["valid", "../invalid"], settings: settings, action: .path, to: board))
        XCTAssertEqual(board.string(forType: .string), expected)
    }

    @MainActor
    func testOnlyTemporaryLinksAskClipboardManagersToForgetThem() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var settings = S3Settings()
        settings.bucket = "photos"
        settings.accessKey = "example"
        settings.secretKey = "example"
        settings.publicBase = "https://cdn.example.com"
        for (action, hidden) in [(S3Copy.temporary, true), (.publicLink, false), (.path, false)] {
            _ = try S3Clipboard.copy(["a.png", "b.png"], settings: settings, action: action, expiry: .hour, to: board)
            XCTAssertEqual(board.pasteboardItems?.count, 1)
            XCTAssertEqual(board.types?.contains(S3Clipboard.concealed), hidden, "\(action)")
            XCTAssertEqual(board.string(forType: .string)?.split(separator: "\n").count, 2)
        }
    }
}
