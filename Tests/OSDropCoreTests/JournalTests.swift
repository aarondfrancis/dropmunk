import XCTest
@testable import OSDropCore

final class JournalTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var journal: URL { directory.appendingPathComponent("drops.json") }

    override func tearDown() {
        UserDefaults(suiteName: directory.lastPathComponent)?.removePersistentDomain(forName: directory.lastPathComponent)
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    @MainActor
    private func open(_ secrets: InMemorySecretStore) -> DropPreferences {
        DropPreferences(defaults: UserDefaults(suiteName: directory.lastPathComponent)!,
                        keychain: secrets, historyDirectory: directory)
    }

    private func storage() -> S3Settings {
        var s = S3Settings()
        s.bucket = "photos"
        s.accessKey = "fixture"
        s.secretKey = "fixture"
        s.filename = .timestamped
        return s
    }

    @MainActor
    func testLateRetrySurvivesRestartAtRetentionBoundary() async throws {
        let secrets = InMemorySecretStore()
        let prefs = open(secrets)
        let id = try prefs.saveS3(name: "Photos", settings: storage())
        for newer in [39, 40, 41] {
            prefs.clearHistory()
            let job = try XCTUnwrap(prefs.acceptDrops([.png(Data([1]))]).first)
            var failed = try XCTUnwrap(prefs.recentDrops.first)
            failed.status = .failed
            prefs.addOrUpdateDrop(failed)
            let deliveries = (0..<newer).map { index in
                DropRecord(filename: "\(index)", byteSize: 1, fileExtension: "png", routeLabel: "Photos", status: .delivered)
            }
            for record in deliveries { prefs.addOrUpdateDrop(record) }
            let retry = try prefs.acceptRetry(failed)
            XCTAssertEqual(retry.id, job.id)
            XCTAssertEqual(retry.destinationID?.connectionID, id)
            var delivered = try XCTUnwrap(prefs.recentDrops.first(where: { $0.id == job.id }))
            delivered.status = .delivered
            await prefs.finishDrop(delivered)
            let saved = open(secrets).recentDrops
            XCTAssertEqual(saved.map(\.id), [job.id] + deliveries.suffix(39).reversed().map(\.id))
            XCTAssertEqual(saved.first?.objectKey, try XCTUnwrap(job.objectKey))
        }
    }

    @MainActor
    func testInterruptedStorageRetryKeepsAcceptedKeyAndPolicyAfterEditing() throws {
        let secrets = InMemorySecretStore()
        let prefs = open(secrets)
        let id = try prefs.saveS3(name: "Photos", settings: storage())
        for policy in S3Filename.allCases {
            var s = storage()
            s.filename = policy
            try prefs.saveS3(id: id, name: "Photos", settings: s)
            let job = try XCTUnwrap(prefs.acceptDrops([.png(Data([2]))]).first)
            let key = try XCTUnwrap(job.objectKey)
            s.filename = policy == .original ? .timestamped : .original
            try prefs.saveS3(id: id, name: "Photos", settings: s)
            let reopened = open(secrets)
            let record = try XCTUnwrap(reopened.recentDrops.first)
            XCTAssertEqual(record.objectKey, key)
            let retry = try reopened.acceptRetry(record)
            XCTAssertEqual(retry.id, job.id)
            XCTAssertEqual(retry.objectKey, key)
            XCTAssertEqual(retry.acceptedAt, job.acceptedAt)
            XCTAssertEqual(retry.auth, job.auth)
            XCTAssertTrue(reopened.canStart(retry))
            prefs.clearHistory()
        }
    }

    @MainActor
    func testImageRollbackIncludesImageWhoseJobCouldNotBeCreated() throws {
        let prefs = open(InMemorySecretStore())
        var settings = storage()
        settings.filename = .timestamped
        settings.prefix = String(repeating: "a", count: 959)
        try prefs.saveS3(name: "Photos", settings: settings)
        XCTAssertThrowsError(try prefs.acceptDrops([.png(Data([1]))]))
        XCTAssertTrue(prefs.recentDrops.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("Pending Images").path), [])
    }

    @MainActor
    func testOlderHTTPDetailsAreRedactedOnLoadAndRetryStillWorks() throws {
        let secrets = InMemorySecretStore()
        let prefs = open(secrets)
        try prefs.saveWebhook(name: "Webhook", endpoint: "https://example.org/private-marker", signingKey: "")
        _ = try prefs.acceptDrops([.png(Data([1])), .png(Data([2]))])
        var records = prefs.recentDrops
        for i in records.indices {
            records[i].status = .failed
            records[i].statusDetail = i == 0 ? "HTTP 404: /private-marker" : #"HTTP 404: {"error":"private-marker"}"#
        }
        try DropHistory(directory: directory).save(records)
        let reopened = open(secrets)
        XCTAssertEqual(reopened.recentDrops.map(\.statusDetail), Array(repeating: "Server returned HTTP 404", count: 2))
        XCTAssertFalse(try String(contentsOf: journal).contains("private-marker"))
        for record in reopened.recentDrops {
            XCTAssertEqual(try reopened.acceptRetry(record).id, record.id)
        }
    }

    @MainActor
    func testLargeHistoryTerminalWriteYieldsAndPreservesAllFailures() async throws {
        let secrets = InMemorySecretStore()
        var records = (0..<5000).map { index in
            DropRecord(filename: "\(index).txt", byteSize: 1, fileExtension: "txt", routeLabel: "Hook", status: .failed)
        }
        try DropHistory(directory: directory).save(records)
        let prefs = open(secrets)
        try prefs.saveWebhook(name: "Hook", endpoint: "https://example.org/drop", signingKey: "")
        let job = try XCTUnwrap(prefs.acceptDrops([.png(Data([1]))]).first)
        var failed = try XCTUnwrap(prefs.recentDrops.first)
        failed.status = .failed
        records.insert(failed, at: 0)
        let start = ContinuousClock.now
        let write = Task { @MainActor in await prefs.finishDrop(failed) }
        while prefs.recentDrops.first?.status == .uploading { await Task.yield() }
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(100))
        await write.value
        XCTAssertEqual(open(secrets).recentDrops, records)
        XCTAssertTrue(prefs.failedDropSummary?.contains("5001 failed") == true)
        XCTAssertTrue(prefs.failedDropSummary?.contains("saved") == true)
        prefs.clearHistory()
        XCTAssertNil(prefs.failedDropSummary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.sourceURL.path))
    }

    @MainActor
    func testSizePreflightBeforeStagingAndFinalArchiveLimit() throws {
        let prefs = open(InMemorySecretStore())
        try prefs.saveS3(name: "Photos", settings: storage())
        let path = directory.appendingPathComponent("large.dat")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data().write(to: path)
        let file = try FileHandle(forWritingTo: path)
        defer { try? file.close() }
        try file.truncate(atOffset: 5 * 1024 * 1024 * 1024 + 1)
        let job = try XCTUnwrap(prefs.makeQueuedDropJob(for: path))
        XCTAssertThrowsError(try prefs.validateBeforeStaging(job))
        let folder = try XCTUnwrap(prefs.makeQueuedDropJob(for: directory))
        XCTAssertNoThrow(try prefs.validateBeforeStaging(folder))
        XCTAssertThrowsError(try prefs.validatePreparedUpload(folder, byteCount: 6 * 1024 * 1024 * 1024))
    }

    @MainActor
    func testFailedOrCancelledArchiveCommitLeavesOriginalAvailable() async throws {
        for cancel in [true, false] {
            let prefs = open(InMemorySecretStore())
            try prefs.saveWebhook(name: "Files", endpoint: "https://example.org/files", signingKey: "")
            let folder = directory.appendingPathComponent("Folder")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let job = try XCTUnwrap(prefs.acceptDrops([.file(folder)]).first)
            let staged = directory.appendingPathComponent("test.zip")
            try Data([1, 2, 3]).write(to: staged)
            if !cancel {
                try FileManager.default.removeItem(at: journal)
                try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
            }
            let task = Task { @MainActor in try await prefs.keepArchive(staged, filename: "Folder.zip", id: job.id) }
            if cancel { task.cancel() }
            do {
                try await task.value
                XCTFail("Unexpected success")
            } catch {
                XCTAssertEqual(error is CancellationError, cancel)
            }
            XCTAssertEqual(prefs.recentDrops.first?.sourcePath, folder.path)
            let path = directory.appendingPathComponent("Pending Archives").path
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: path), [])
            try FileManager.default.removeItem(at: directory)
            UserDefaults(suiteName: directory.lastPathComponent)?.removePersistentDomain(forName: directory.lastPathComponent)
        }
    }

    @MainActor
    func testDeliveryWriteFailureKeepsTheZIPOnlyUntilNextSuccessfulSave() async throws {
        let prefs = open(InMemorySecretStore())
        try prefs.saveWebhook(name: "Files", endpoint: "https://example.org/files", signingKey: "")
        let folder = directory.appendingPathComponent("Folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let job = try XCTUnwrap(prefs.acceptDrops([.file(folder)]).first)
        let staged = directory.appendingPathComponent("staged.zip")
        try Data([1, 2, 3]).write(to: staged)
        try await prefs.keepArchive(staged, filename: "Folder.zip", id: job.id)
        var delivered = try XCTUnwrap(prefs.recentDrops.first)
        let saved = try XCTUnwrap(delivered.sourcePath)
        let fm = FileManager.default
        let backup = directory.appendingPathComponent("original.json")
        try fm.moveItem(at: journal, to: backup)
        try fm.createDirectory(at: journal, withIntermediateDirectories: false)
        delivered.status = .delivered
        await prefs.finishDrop(delivered)
        XCTAssertNotNil(prefs.historyError)
        XCTAssertTrue(fm.fileExists(atPath: saved))
        XCTAssertEqual(prefs.recentDrops.first?.sourcePath, folder.path)
        try fm.removeItem(at: journal)
        try fm.moveItem(at: backup, to: journal)
        _ = try prefs.acceptDrops([.file(staged)])
        XCTAssertNil(prefs.historyError)
        XCTAssertFalse(fm.fileExists(atPath: saved))
        prefs.clearHistory()
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: directory.appendingPathComponent("Pending Archives").path), [])
        XCTAssertTrue(fm.fileExists(atPath: folder.path))
    }

    func testDeviceNumbersAreNotPartOfPersistedIdentity() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("file")
        try Data([1]).write(to: url)
        let source = try UploadSource.read(url)
        var encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(source)) as? [String: Any])
        XCTAssertNil(encoded["device"])
        encoded["device"] = 1234567
        let restored = try JSONDecoder().decode(UploadSource.self, from: JSONSerialization.data(withJSONObject: encoded))
        XCTAssertNoThrow(try restored.validate(url))
        encoded["volume"] = UUID().uuidString
        let differentVolume = try JSONDecoder().decode(UploadSource.self, from: JSONSerialization.data(withJSONObject: encoded))
        XCTAssertThrowsError(try differentVolume.validate(url))
    }

    func testSweepPreservesLiveUnrelatedAndSymlinkedFolders() throws {
        let fm = FileManager.default
        let dead = "osdrop-stage-2147483647-"
        let stale = dead + UUID().uuidString
        let update = "os-drop-update-2147483647-" + UUID().uuidString
        let others = ["os-drop-update-\(getpid())-\(UUID())", ".Dropmunk.app.updating-\(UUID())", "osdrop-stage-\(getpid())-\(UUID())", "osdrop-stage-\(UUID())", dead + "invalid", "other"]
        for name in others + [stale, update] {
            try fm.createDirectory(at: directory.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let link = dead + UUID().uuidString
        try fm.createSymbolicLink(at: directory.appendingPathComponent(link), withDestinationURL: directory.appendingPathComponent("other"))
        DropUploader.sweepStaging(in: directory)
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: directory.path)), Set(others + [link]))
    }
}
