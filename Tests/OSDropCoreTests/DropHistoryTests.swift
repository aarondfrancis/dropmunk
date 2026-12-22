import Foundation
import XCTest
@testable import OSDropCore

final class DropHistoryTests: XCTestCase {
    @MainActor
    private func fixture() throws -> (URL, UserDefaults, DropPreferences) {
        let id = "com.aarondfrancis.osdrop.tests.\(UUID().uuidString)"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        addTeardownBlock {
            UserDefaults(suiteName: id)?.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: dir)
        }
        let prefs = DropPreferences(defaults: defaults, keychain: InMemorySecretStore(), historyDirectory: dir)
        prefs.authMode = .customWebhook
        prefs.endpointURL = "https://os.example.com/drops"
        return (dir, defaults, prefs)
    }

    @MainActor
    func testCustomPlacementTracksRearrangedDisplayInPointsAndSurvivesDisconnect() throws {
        let (_, defaults, prefs) = try fixture()
        let left = CGRect(x: -1920, y: -200, width: 1920, height: 1080)
        let right = CGRect(x: 1512, y: 100, width: 1920, height: 1080)
        prefs.saveCustomOrigin(CGPoint(x: -1800, y: -130), displayID: 42, screenFrame: left)
        let restored = DropPreferences(defaults: defaults, keychain: InMemorySecretStore())
        let temporary = restored.windowFrame(displayID: 7, screenFrame: right, visibleFrame: right)
        XCTAssertEqual(temporary, restored.corner.windowFrame(size: 148, inset: 24, in: right))
        let shifted = restored.windowFrame(displayID: 42, screenFrame: right, visibleFrame: right)
        XCTAssertEqual(shifted.origin, CGPoint(x: 1632, y: 170))
        let visible = right.insetBy(dx: 160, dy: 100)
        XCTAssertEqual(restored.windowFrame(displayID: 42, screenFrame: right, visibleFrame: visible).origin, visible.origin)
        restored.clearCustomOrigin()
        XCTAssertEqual(restored.windowFrame(displayID: 42, screenFrame: right, visibleFrame: right), temporary)
    }

    @MainActor
    func testResizingDraggedWellsKeepsTheirGapsToTheNearestEdges() throws {
        let (_, defaults, prefs) = try fixture()
        let screen = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        prefs.widgetSize = 96
        prefs.cornerInset = 0
        // The right edge is flush and the top edge is six points below the desktop.
        prefs.saveCustomOrigin(CGPoint(x: 2464, y: 1338), displayID: 42, screenFrame: screen)
        prefs.widgetSize = 60
        let restored = DropPreferences(defaults: defaults, keychain: InMemorySecretStore())
        XCTAssertEqual(restored.windowFrame(displayID: 42, screenFrame: screen, visibleFrame: screen),
                       CGRect(x: 2500, y: 1374, width: 60, height: 60))

        let left = CGRect(x: -1365, y: -180, width: 1365, height: 2048)
        let visible = left.insetBy(dx: 12, dy: 32)
        for corner in DropCorner.allCases {
            let origin = corner.windowFrame(size: 60, inset: 3, in: visible).origin
            restored.saveCustomOrigin(origin, displayID: 41, screenFrame: left)
            for size in [48.0, 220, 96, 60] {
                restored.widgetSize = size
                XCTAssertEqual(restored.windowFrame(displayID: 41, screenFrame: left, visibleFrame: visible),
                               corner.windowFrame(size: size, inset: 3, in: visible))
            }
        }
        XCTAssertEqual(restored.position(displayID: 42, screenFrame: screen).offset, CGPoint(x: 2500, y: 1374))
        restored.selectCorner(.topRight, displayID: 42)
        XCTAssertEqual(restored.windowFrame(displayID: 42, screenFrame: screen, visibleFrame: screen),
                       CGRect(x: 2500, y: 1380, width: 60, height: 60))
        restored.cornerInset = 1
        XCTAssertEqual(restored.windowFrame(displayID: 42, screenFrame: screen, visibleFrame: screen),
                       CGRect(x: 2499, y: 1379, width: 60, height: 60))
        XCTAssertEqual(restored.windowFrame(displayID: 41, screenFrame: left, visibleFrame: visible),
                       DropCorner.bottomRight.windowFrame(size: 60, inset: 3, in: visible))
    }

    @MainActor
    func testDisplaysKeepSeparateCustomPositionsAndSnappedCornersAcrossLaunches() throws {
        let (_, defaults, prefs) = try fixture()
        let left = CGRect(x: -1365, y: 0, width: 1365, height: 2048)
        let main = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        prefs.saveCustomOrigin(CGPoint(x: -1150, y: 220), displayID: 41, screenFrame: left)
        prefs.saveCustomOrigin(CGPoint(x: 760, y: 100), displayID: 42, screenFrame: main)
        let restored = DropPreferences(defaults: defaults, keychain: InMemorySecretStore())
        XCTAssertEqual(restored.position(displayID: 41, screenFrame: left).offset, CGPoint(x: 215, y: 220))
        XCTAssertEqual(restored.position(displayID: 42, screenFrame: main).offset, CGPoint(x: 760, y: 100))
        restored.selectCorner(.bottomRight, displayID: 41)
        let snapped = DropPreferences(defaults: defaults, keychain: InMemorySecretStore())
        XCTAssertEqual(snapped.windowFrame(displayID: 41, screenFrame: left, visibleFrame: left),
                       DropCorner.bottomRight.windowFrame(size: 148, inset: 24, in: left))
        XCTAssertEqual(snapped.windowFrame(displayID: 42, screenFrame: main, visibleFrame: main).origin,
                       CGPoint(x: 760, y: 100))
    }

    @MainActor
    func testLegacyPlacementIsUsedOnlyOnItsOriginalDisplay() throws {
        let (_, defaults, _) = try fixture()
        let main = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let left = CGRect(x: -1365, y: 0, width: 1365, height: 2048)
        defaults.set(-1220, forKey: "osdrop.customOriginX")
        defaults.set(340, forKey: "osdrop.customOriginY")
        let untagged = DropPreferences(defaults: defaults, keychain: InMemorySecretStore())
        XCTAssertNil(untagged.position(displayID: 42, screenFrame: main).offset)
        XCTAssertEqual(untagged.position(displayID: 41, screenFrame: left).offset, CGPoint(x: 145, y: 340))

        defaults.set(41, forKey: "osdrop.customDisplayID")
        defaults.set(145, forKey: "osdrop.displayOffsetX")
        defaults.set(340, forKey: "osdrop.displayOffsetY")
        let tagged = DropPreferences(defaults: defaults, keychain: InMemorySecretStore())
        // The old display is now primary and the other occupies its former coordinates.
        XCTAssertEqual(tagged.position(displayID: 41, screenFrame: main).offset, CGPoint(x: 145, y: 340))
        XCTAssertNil(tagged.position(displayID: 42, screenFrame: left).offset)
        tagged.selectCorner(.topLeft, displayID: 41)
        XCTAssertNil(tagged.position(displayID: 41, screenFrame: main).offset)
    }

    @MainActor
    func testActiveBatchSurvivesHistoryLimitClearAndRestart() throws {
        let (dir, defaults, prefs) = try fixture()
        let jobs = try prefs.acceptDrops((0..<55).map { .file(dir.appendingPathComponent("\($0).pdf")) })
        XCTAssertEqual(jobs.count, 55)
        prefs.clearHistory()
        XCTAssertEqual(prefs.recentDrops.count, 55)
        let restored = DropPreferences(defaults: defaults, keychain: InMemorySecretStore(), historyDirectory: dir)
        XCTAssertEqual(Set(restored.recentDrops.map(\.id)), Set(jobs.map(\.id)))
        XCTAssertTrue(restored.recentDrops.allSatisfy { $0.status == .failed && $0.statusDetail != nil })
        for var record in restored.recentDrops {
            record.status = .delivered
            restored.addOrUpdateDrop(record)
        }
        XCTAssertEqual(restored.recentDrops.count, 40)
    }

    @MainActor
    func testImagesHaveIndependentRetryCopiesAndCleanupNeverTouchesOriginals() throws {
        let (dir, defaults, prefs) = try fixture()
        let jobs = try prefs.acceptDrops([.png(Data([1])), .png(Data([2]))])
        XCTAssertNotEqual(jobs[0].sourceURL, jobs[1].sourceURL)
        XCTAssertEqual(try Data(contentsOf: jobs[0].sourceURL), Data([1]))
        XCTAssertEqual(try Data(contentsOf: jobs[1].sourceURL), Data([2]))
        let file = dir.appendingPathComponent("original.png")
        try Data([3]).write(to: file)
        _ = try prefs.acceptDrops([.file(file)])
        let restored = DropPreferences(defaults: defaults, keychain: InMemorySecretStore(), historyDirectory: dir)
        let first = try XCTUnwrap(restored.recentDrops.first { $0.id == jobs[0].id })
        restored.route = .knowledge
        let retry = try restored.acceptRetry(first)
        XCTAssertNil(retry.routeHeader, "A previously automatic route must stay automatic")
        XCTAssertEqual(retry.id, first.id)
        XCTAssertThrowsError(try restored.acceptRetry(first))
        XCTAssertEqual(restored.recentDrops.count, 3)
        restored.clearHistory()
        XCTAssertEqual(restored.recentDrops.map(\.id), [retry.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: jobs[1].sourceURL.path))
        XCTAssertEqual(try Data(contentsOf: file), Data([3]))
        XCTAssertEqual(try Data(contentsOf: retry.sourceURL), Data([1]))
        var done = retry.record
        done.status = .delivered
        restored.addOrUpdateDrop(done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: retry.sourceURL.path))
    }

    @MainActor
    func testFailedAcceptanceRollsBackAllItemsAndImages() throws {
        let (dir, _, prefs) = try fixture()
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("drops.json"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try prefs.acceptDrops([.png(Data([1])), .file(dir.appendingPathComponent("file"))]))
        XCTAssertTrue(prefs.recentDrops.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("Pending Images").path).isEmpty)
    }

    @MainActor
    func testOAuthRetryBoundToOriginalAccountAndNoCredentialsInJournal() throws {
        let (dir, _, prefs) = try fixture()
        let token = "test-only-credential"
        func signIn(_ email: String) {
            XCTAssertTrue(prefs.applyOAuthSignIn(OAuthSignInResult(
                baseURL: "https://os.example.com", accessToken: token,
                revocationEndpoint: "https://os.example.com/oauth/revoke",
                account: OSAccountSnapshot(
                    userName: "", userEmail: email, workspaceName: "Home",
                    dropsEndpoint: "https://os.example.com/api/drops"
                )
            )))
        }
        signIn("first@example.com")
        let job = try XCTUnwrap(prefs.acceptDrops([.png(Data([1]))]).first)
        XCTAssertTrue(prefs.canStart(job))
        prefs.markInFlightDropsInterrupted()
        let first = try XCTUnwrap(prefs.recentDrops.first)
        signIn("second@example.com")
        XCTAssertFalse(prefs.canStart(job))
        XCTAssertThrowsError(try prefs.acceptRetry(first))
        signIn("first@example.com")
        XCTAssertEqual(try prefs.acceptRetry(first).id, first.id)
        let journal = try String(contentsOf: dir.appendingPathComponent("drops.json"), encoding: .utf8)
        XCTAssertFalse(journal.contains(token))
    }

    @MainActor
    func testLegacyInboxRetryBindsOnlyTheConfirmedDropAndSurvivesRestart() throws {
        let (dir, defaults, _) = try fixture()
        let file = dir.appendingPathComponent("capture.png")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data([1]).write(to: file)
        let endpoint = "https://os.example.com/api/drops"
        func failedDrop(route: String? = "inbox") -> DropRecord {
            DropRecord(
                filename: file.lastPathComponent, byteSize: 1, fileExtension: "png", routeLabel: "Inbox",
                status: .failed, statusDetail: "Session expired", sourcePath: file.path,
                endpointURL: endpoint, routeHeader: route, authMode: .laravelOS
            )
        }
        let original = [failedDrop(), failedDrop()]
        defaults.set(try JSONEncoder().encode(original), forKey: "osdrop.recentDrops")
        let secrets = InMemorySecretStore()
        let prefs = DropPreferences(defaults: defaults, keychain: secrets, historyDirectory: dir)
        func signIn(_ user: String, to url: String) {
            XCTAssertTrue(prefs.applyOAuthSignIn(OAuthSignInResult(
                baseURL: "https://os.example.com", accessToken: "fresh-token", clientID: "new-client",
                revocationEndpoint: "https://os.example.com/oauth/revoke",
                account: OSAccountSnapshot(
                    userName: "Alex", userEmail: "alex@example.com", workspaceName: "Home",
                    dropsEndpoint: url, userID: user
                )
            )))
        }
        let first = original[0]
        signIn("1", to: endpoint)
        XCTAssertThrowsError(try prefs.acceptRetry(first))
        XCTAssertNil(prefs.legacyRetryConfirmation(for: failedDrop(route: "other")))
        let confirmation = try XCTUnwrap(prefs.legacyRetryConfirmation(for: first))
        XCTAssertEqual(confirmation.email, "alex@example.com")
        XCTAssertEqual(confirmation.workspace, "Home")
        XCTAssertEqual(confirmation.server, "https://os.example.com")
        XCTAssertThrowsError(try prefs.acceptRetry(original[1], confirming: confirmation))
        signIn("2", to: endpoint)
        XCTAssertThrowsError(try prefs.acceptRetry(first, confirming: confirmation))
        signIn("1", to: endpoint + "/other")
        XCTAssertNil(prefs.legacyRetryConfirmation(for: first))
        XCTAssertThrowsError(try prefs.acceptRetry(first, confirming: confirmation))
        prefs.authMode = .customWebhook
        prefs.endpointURL = endpoint
        XCTAssertNil(prefs.legacyRetryConfirmation(for: first))
        XCTAssertThrowsError(try prefs.acceptRetry(first, confirming: confirmation))
        XCTAssertEqual(prefs.recentDrops, original)

        signIn("1", to: endpoint)
        let job = try prefs.acceptRetry(first, confirming: confirmation)
        XCTAssertTrue(prefs.canStart(job))
        XCTAssertEqual(job.auth, .bearer("fresh-token"))
        XCTAssertEqual(job.id, first.id)
        XCTAssertEqual(job.routeHeader, "inbox")
        XCTAssertEqual(job.sourceURL, file)
        XCTAssertEqual(prefs.recentDrops[1], original[1])
        let restored = DropPreferences(defaults: defaults, keychain: secrets, historyDirectory: dir)
        let bound = try XCTUnwrap(restored.recentDrops.first)
        XCTAssertEqual(bound.account?.userID, "1")
        XCTAssertNil(restored.legacyRetryConfirmation(for: bound))
        XCTAssertEqual(try restored.acceptRetry(bound), job)
        let journal = try String(contentsOf: dir.appendingPathComponent("drops.json"), encoding: .utf8)
        XCTAssertFalse(journal.contains("fresh-token"))
    }

    @MainActor
    func testIDsDistinguishAccountsWithIdenticalProfileLabels() throws {
        let (_, _, prefs) = try fixture()
        func useProfile(_ user: String, _ workspace: String, _ name: String = "Friendly Name") {
            let profile = OSAccountSnapshot(
                userName: "Jamie", userEmail: "jamie@example.com", workspaceName: name,
                dropsEndpoint: "https://os.example.com/api/drops", userID: user, workspaceID: workspace
            )
            XCTAssertTrue(prefs.applyOAuthSignIn(OAuthSignInResult(
                baseURL: "https://os.example.com", accessToken: "fixture",
                revocationEndpoint: "https://os.example.com/oauth/revoke", account: profile
            )))
        }
        useProfile("1", "workspace1")
        let job = try XCTUnwrap(prefs.acceptDrops([.png(Data([1]))]).first)
        prefs.markInFlightDropsInterrupted()
        let record = try XCTUnwrap(prefs.recentDrops.first)
        XCTAssertNotNil(prefs.savedRetryImage(for: record))
        useProfile("1", "workspace2")
        XCTAssertFalse(prefs.canStart(job))
        XCTAssertThrowsError(try prefs.acceptRetry(record))
        useProfile("2", "workspace1")
        XCTAssertThrowsError(try prefs.acceptRetry(record))
        useProfile("1", "workspace1", "Renamed")
        XCTAssertEqual(try prefs.acceptRetry(record).id, job.id)
    }

    @MainActor
    func testPreparedArchiveMetadataSurvivesFailureAndRetry() throws {
        let (dir, defaults, prefs) = try fixture()
        let job = try XCTUnwrap(prefs.acceptDrops([.file(dir)]).first)
        prefs.notePreparedPayload(id: job.id, filename: "Folder.zip", byteCount: 1956)
        prefs.markInFlightDropsInterrupted()
        let restored = DropPreferences(defaults: defaults, keychain: InMemorySecretStore(), historyDirectory: dir)
        let record = try XCTUnwrap(restored.recentDrops.first)
        XCTAssertEqual(record.byteSize, 1956)
        XCTAssertEqual(record.fileExtension, "zip")
        XCTAssertEqual(try restored.acceptRetry(record).displayFilename, "Folder.zip")
    }

    @MainActor
    func testRecoveryPreservesUnreadableJournalAndImageBeforeAcceptingMoreWork() throws {
        let (dir, defaults, prefs) = try fixture()
        let job = try XCTUnwrap(prefs.acceptDrops([.png(Data([42]))]).first)
        let original = Data("incomplete journal".utf8)
        let journal = dir.appendingPathComponent("drops.json")
        try original.write(to: journal)
        let restarted = DropPreferences(defaults: defaults, keychain: InMemorySecretStore(), historyDirectory: dir)
        XCTAssertNotNil(restarted.historyError)
        XCTAssertThrowsError(try restarted.acceptDrops([.png(Data([9]))]))
        XCTAssertEqual(try Data(contentsOf: journal), original)
        let backup = try XCTUnwrap(restarted.recoverHistory())
        XCTAssertEqual(try Data(contentsOf: backup), original)
        XCTAssertEqual(try Data(contentsOf: job.sourceURL), Data([42]))
        XCTAssertNil(restarted.historyError)
        XCTAssertEqual(try restarted.acceptDrops([.png(Data([9]))]).count, 1)
    }

    @MainActor
    func testLegacyHistoryMigratesOnceWithoutGuessingDestinations() throws {
        let (dir, defaults, _) = try fixture()
        let record = DropRecord(filename: "receipt", byteSize: 4, fileExtension: "pdf", routeLabel: "Auto",
                                status: .failed, sourcePath: dir.path)
        defaults.set(try JSONEncoder().encode([record]), forKey: "osdrop.recentDrops")
        let prefs = DropPreferences(defaults: defaults, keychain: InMemorySecretStore(), historyDirectory: dir)
        XCTAssertNil(defaults.object(forKey: "osdrop.recentDrops"))
        XCTAssertEqual(prefs.recentDrops.map(\.id), [record.id])
        XCTAssertThrowsError(try prefs.acceptRetry(record))
        prefs.clearHistory()
        let reloaded = DropPreferences(defaults: defaults, keychain: InMemorySecretStore(), historyDirectory: dir)
        XCTAssertTrue(reloaded.recentDrops.isEmpty)
    }
}
