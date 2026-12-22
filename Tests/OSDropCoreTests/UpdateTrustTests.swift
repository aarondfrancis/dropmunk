import Foundation
import XCTest
@testable import OSDropCore

final class UpdateTrustTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("osdrop trust \(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    // MARK: - Archives

    private struct Entry {
        var path: String
        var type: Character = "0"
        var link = ""
        var body = ""
    }

    /// Writes ustar records directly, because `tar` won't create most of these.
    private func archive(_ entries: [Entry]) throws -> URL {
        var data = Data()
        for entry in entries {
            var header = [UInt8](repeating: 0, count: 512)
            func put(_ text: String, at offset: Int) {
                for (index, byte) in text.utf8.enumerated() { header[offset + index] = byte }
            }
            func octal(_ value: Int, width: Int) -> String {
                let digits = String(value, radix: 8)
                return String(repeating: "0", count: width - digits.count) + digits
            }
            put(entry.path, at: 0)
            put(octal(entry.type == "5" ? 0o755 : 0o644, width: 7), at: 100)
            put(octal(0, width: 7), at: 108)
            put(octal(0, width: 7), at: 116)
            put(octal(entry.body.utf8.count, width: 11), at: 124)
            put(octal(0, width: 11), at: 136)
            put("        ", at: 148)
            put(String(entry.type), at: 156)
            put(entry.link, at: 157)
            put("ustar", at: 257)
            put("00", at: 263)
            put(octal(0, width: 7), at: 329)
            put(octal(0, width: 7), at: 337)
            put(octal(header.reduce(0) { $0 + Int($1) }, width: 6) + "\0 ", at: 148)
            data += Data(header) + Data(entry.body.utf8)
            data += Data(count: (512 - entry.body.utf8.count % 512) % 512)
        }
        data += Data(count: 1024)
        let url = root.appendingPathComponent("\(UUID()).tar")
        try data.write(to: url)
        return url
    }

    func testUnsafeArchivesAreRejectedBeforeExtraction() async throws {
        let app = [Entry(path: "OS Drop.app/", type: "5"), Entry(path: "OS Drop.app/file", body: "ok")]
        let outside = root.appendingPathComponent("escaped")

        // The writer itself must produce archives the updater accepts.
        let extracted = try await AppUpdater.extractArchive(archive(app), to: root.appendingPathComponent("valid"))
        XCTAssertEqual(try String(contentsOf: extracted.appendingPathComponent("file"), encoding: .utf8), "ok")

        let cases: [(String, [Entry])] = [
            ("parent path", app + [Entry(path: "OS Drop.app/../../escaped", body: "x")]),
            ("leading parent path", app + [Entry(path: "../escaped", body: "x")]),
            ("absolute path", app + [Entry(path: outside.path, body: "x")]),
            ("escaping symlink", app + [
                Entry(path: "OS Drop.app/link", type: "2", link: root.path), Entry(path: "OS Drop.app/link/escaped", body: "x")
            ]),
            ("hard link", app + [Entry(path: "OS Drop.app/hard", type: "1", link: "/etc/hosts")]),
            ("character device", app + [Entry(path: "OS Drop.app/device", type: "3")]),
            ("named pipe", app + [Entry(path: "OS Drop.app/pipe", type: "6")]),
            ("second root app", app + [Entry(path: "Other.app/", type: "5")]),
        ]
        for (name, entries) in cases {
            let destination = root.appendingPathComponent("staging-\(name)")
            do {
                _ = try await AppUpdater.extractArchive(archive(entries), to: destination)
                XCTFail("Accepted \(name)")
            } catch AppUpdaterError.extractionFailed {}
            XCTAssertFalse(fm.fileExists(atPath: destination.path), name)
            XCTAssertFalse(fm.fileExists(atPath: outside.path), name)
        }
    }

    // MARK: - Identity

    private let version = SemVer(major: 2, minor: 0, patch: 0)

    private func bundle(version: String = "2.0.0", id: String = AppUpdater.expectedBundleID) throws -> URL {
        let app = root.appendingPathComponent("\(UUID())/OS Drop.app")
        try UpdateFixture.writeApp(app, version: version, bundleID: id)
        return app
    }

    /// Stands in for a valid Developer ID signature, which tests can't create.
    private func signed(team: String = UpdateFixture.team, notarized: Bool = true) -> AppUpdater.Codesign {
        { arguments in
            let details = arguments.first == "-dvv" ? "TeamIdentifier=\(team)\n" : ""
            let status: Int32 = arguments.contains("-R=notarized") && !notarized ? 3 : 0
            return .init(status: status, stdout: "", stderr: details, truncated: false)
        }
    }

    private func rejection(
        _ app: URL, bundleID: String = AppUpdater.expectedBundleID, requireNotarization: Bool = false,
        codesign: AppUpdater.Codesign? = nil
    ) async throws -> AppUpdaterError? {
        do {
            try await AppUpdater.verifyExtractedApp(
                app, expectedTeamID: UpdateFixture.team, expectedBundleID: bundleID, expectedVersion: version,
                requireNotarization: requireNotarization, codesign: codesign ?? AppUpdater.Environment().codesign
            )
            return nil
        } catch let error as AppUpdaterError {
            return error
        }
    }

    func testIdentityMustMatchTheInstalledApp() async throws {
        let accepted = try await rejection(bundle(), requireNotarization: true, codesign: signed())
        XCTAssertNil(accepted)
        let team = try await rejection(bundle(), codesign: signed(team: "OTHERTEAM1"))
        XCTAssertEqual(team, .teamIdentifierMismatch)
        let unsignedTeam = try await rejection(bundle(), codesign: signed(team: "not set"))
        XCTAssertEqual(unsignedTeam, .teamIdentifierMismatch)
        let identifier = try await rejection(bundle(id: "com.example.other"), codesign: signed())
        XCTAssertEqual(identifier, .bundleIdentifierMismatch(expected: AppUpdater.expectedBundleID, actual: "com.example.other"))
        let older = try await rejection(bundle(version: "1.9.0"), codesign: signed())
        XCTAssertEqual(older, .versionMismatch(expected: "2.0.0", actual: "1.9.0"))
    }

    func testNotarizationIsRequiredOnlyWhenRequested() async throws {
        let required = try await rejection(bundle(), requireNotarization: true, codesign: signed(notarized: false))
        guard case .signatureInvalid(let message) = required else { return XCTFail("Accepted an update without a ticket") }
        XCTAssertTrue(message.contains("notarized"))
        let local = try await rejection(bundle(), codesign: signed(notarized: false))
        XCTAssertNil(local)
    }

    private func adHocSignedApp() async throws -> URL {
        let app = try bundle()
        let contents = app.appendingPathComponent("Contents")
        for folder in ["MacOS", "Resources"] {
            try fm.createDirectory(at: contents.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: contents.appendingPathComponent("MacOS/OSDrop"))
        try Data("original".utf8).write(to: contents.appendingPathComponent("Resources/shader.metal"))
        let sign = try await AppUpdater.runTool("/usr/bin/codesign", arguments: ["--force", "--sign", "-", app.path])
        XCTAssertEqual(sign.status, 0, sign.stderr)
        return app
    }

    /// Uses the real `codesign`: an intact ad-hoc signature still isn't Apple's.
    func testAdHocSignatureIsRejected() async throws {
        let app = try await adHocSignedApp()
        let intact = try await AppUpdater.runTool("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", app.path])
        XCTAssertEqual(intact.status, 0, intact.stderr)
        guard case .signatureInvalid = try await rejection(app) else { return XCTFail("Accepted an ad-hoc signature") }
    }

    /// Uses the real `codesign` without the Apple anchor, so only the change can fail the signature check.
    func testChangedResourceIsRejected() async throws {
        let codesign: AppUpdater.Codesign = { arguments in
            try await AppUpdater.runTool("/usr/bin/codesign", arguments: arguments.filter { $0 != "-R=anchor apple generic" })
        }
        let app = try await adHocSignedApp()
        let intact = try await rejection(app, codesign: codesign)
        XCTAssertEqual(intact, .teamIdentifierMismatch, "An intact copy should get past the signature check")
        try Data("changed".utf8).write(to: app.appendingPathComponent("Contents/Resources/shader.metal"))
        guard case .signatureInvalid = try await rejection(app, codesign: codesign) else {
            return XCTFail("Accepted a changed resource")
        }
    }

    func testRejectedUpdateNeverReachesTheInstalledApp() async throws {
        let fixture = try UpdateFixture()
        defer { fixture.remove() }
        let installed = fixture.installed.path
        let updater = fixture.updater(team: { $0 == installed ? UpdateFixture.team : "OTHERTEAM1" })
        do {
            _ = try await updater.downloadAndInstall(launch: { _ in XCTFail("Unexpected launch") })
            XCTFail("Expected the wrong team to be rejected")
        } catch AppUpdaterError.teamIdentifierMismatch {}
        XCTAssertEqual(try fixture.installedVersion(), "1.0.0")
        XCTAssertEqual(try fixture.leftovers(), [])
    }
}
