import Darwin
import Foundation
import XCTest
@testable import OSDropCore

final class UpdateInstallationTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var old: URL { root.appendingPathComponent("OS Drop.app") }
    private var new: URL { root.appendingPathComponent("Replacement.app") }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("osdrop install \(UUID())")
        for app in [old, new] {
            try fm.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            try Data(app.lastPathComponent.utf8).write(to: app.appendingPathComponent("Contents/version"))
        }
    }

    override func tearDownWithError() throws {
        try fm.removeItem(at: root)
    }

    private func assertCleanOriginal(file: StaticString = #filePath, line: UInt = #line) throws {
        let contents = try fm.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(Set(contents), Set([old.lastPathComponent, new.lastPathComponent]), file: file, line: line)
        XCTAssertEqual(try String(contentsOf: old.appendingPathComponent("Contents/version"), encoding: .utf8), old.lastPathComponent, file: file, line: line)
    }

    func testBackupSurvivesUntilLaunchConfirmationAndStaleLockIsReclaimed() async throws {
        let lock = root.appendingPathComponent(".OS Drop.app.install.lock")
        try Data("999999\n".utf8).write(to: lock)
        let target = old
        try await AppUpdater.atomicSwapApp(extractedApp: new, destination: target, verifyStaged: { _ in }) { installed in
            XCTAssertEqual(installed, target)
            XCTAssertEqual(AppUpdater.installingProcessID(for: installed), getpid())
            let parent = installed.deletingLastPathComponent()
            let items = try FileManager.default.contentsOfDirectory(atPath: parent.path)
            let directory = try XCTUnwrap(items.first { $0.contains(".updating-") })
            let backup = parent.appendingPathComponent(directory).appendingPathComponent("OS Drop.app/Contents/version")
            XCTAssertEqual(try String(contentsOf: backup, encoding: .utf8), "OS Drop.app")
            XCTAssertTrue(items.contains(lock.lastPathComponent))
        }
        XCTAssertNil(AppUpdater.installingProcessID(for: target))
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("Contents/version"), encoding: .utf8), "Replacement.app")
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: root.path)), [old.lastPathComponent, new.lastPathComponent])
    }

    func testLaunchFailureRestoresOldCopy() async throws {
        do {
            try await AppUpdater.atomicSwapApp(extractedApp: new, destination: old, verifyStaged: { _ in }) { app in
                XCTAssertEqual(try String(contentsOf: app.appendingPathComponent("Contents/version"), encoding: .utf8), "Replacement.app")
                throw AppUpdaterError.relaunchFailed("fixture")
            }
            XCTFail("Expected failed relaunch")
        } catch AppUpdaterError.relaunchFailed(let message) {
            XCTAssertTrue(message.contains("restored"))
        }
        try assertCleanOriginal()
    }

    func testRollbackFailurePreservesBackupAndNamesItsPath() async throws {
        do {
            try await AppUpdater.atomicSwapApp(
                extractedApp: new, destination: old, verifyStaged: { _ in },
                exchangeApps: { staged, installed in
                    if try String(contentsOf: staged.appendingPathComponent("Contents/version"), encoding: .utf8) == "OS Drop.app" {
                        throw POSIXError(.EACCES)
                    }
                    try AppUpdater.exchange(staged, installed)
                }
            ) { _ in throw AppUpdaterError.relaunchFailed("fixture") }
            XCTFail("Expected failed rollback")
        } catch AppUpdaterError.installFailed(let message) {
            let children = try fm.contentsOfDirectory(atPath: root.path)
            let folder = try XCTUnwrap(children.first { $0.contains(".updating-") })
            let backup = root.appendingPathComponent(folder).appendingPathComponent("OS Drop.app")
            XCTAssertTrue(message.contains(backup.path), "Expected \(backup.path) in \(message)")
            XCTAssertEqual(try String(contentsOf: backup.appendingPathComponent("Contents/version"), encoding: .utf8), old.lastPathComponent)
        }
    }

    func testStagingAndExchangeFailuresLeaveInstalledAppIntact() async throws {
        for failVerification in [true, false] {
            do {
                try await AppUpdater.atomicSwapApp(
                    extractedApp: new, destination: old,
                    verifyStaged: { _ in if failVerification { throw POSIXError(.EACCES) } },
                    exchangeApps: { _, _ in throw POSIXError(.ENOTSUP) }
                ) { _ in XCTFail("Unexpected launch") }
                XCTFail("Expected error")
            } catch let error as POSIXError {
                XCTAssertEqual(error.code, failVerification ? .EACCES : .ENOTSUP)
            }
            try assertCleanOriginal()
        }
    }

    func testConcurrentInstallationCannotStart() async throws {
        let fd = open(root.path, O_RDONLY | O_DIRECTORY)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        do {
            try await AppUpdater.atomicSwapApp(extractedApp: new, destination: old, verifyStaged: { _ in }) { _ in
                XCTFail("Unexpected launch")
            }
            XCTFail("Expected live lock")
        } catch AppUpdaterError.installFailed {}
        try assertCleanOriginal()
    }

    func testLegacyArchiveUpdatesDropmunkAtItsInstalledPath() async throws {
        let installed = root.appendingPathComponent("Dropmunk.app", isDirectory: true)
        try fm.moveItem(at: new, to: installed)
        try await AppUpdater.atomicSwapApp(extractedApp: old, destination: installed, verifyStaged: { staged in
            XCTAssertEqual(staged.lastPathComponent, "Dropmunk.app")
        }) { app in
            XCTAssertEqual(app, installed)
            XCTAssertEqual(AppUpdater.installingProcessID(for: app), getpid())
            XCTAssertEqual(try String(contentsOf: app.appendingPathComponent("Contents/version"), encoding: .utf8), "OS Drop.app")
        }
        XCTAssertNil(AppUpdater.installingProcessID(for: installed))
    }

    func testReleaseArchiveRoundTrip() throws {
        let packaged = ProcessInfo.processInfo.environment["OSDROP_TEST_BUNDLE"]
        let source = packaged.map { URL(fileURLWithPath: $0) } ?? old
        let archive: URL
        if packaged != nil {
            archive = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["OSDROP_TEST_ARCHIVE"]))
        } else {
            archive = root.appendingPathComponent("update.app.tar.gz")
            let tar = try AppUpdater.runProcess("/usr/bin/tar", arguments: [
                "--no-mac-metadata", "-czf", archive.path, "-C", source.deletingLastPathComponent().path, source.lastPathComponent
            ])
            XCTAssertEqual(tar.status, 0, tar.stderr)
        }
        let extracted = try AppUpdater.extractArchive(archive, to: root.appendingPathComponent("staging"))
        XCTAssertEqual(extracted.lastPathComponent, "OS Drop.app")
        if packaged != nil {
            let signature = try AppUpdater.runProcess(
                "/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", extracted.path]
            )
            XCTAssertEqual(signature.status, 0, signature.stderr)
            let binary = extracted.appendingPathComponent("Contents/MacOS/OSDrop")
            XCTAssertTrue(fm.isExecutableFile(atPath: binary.path))
            XCTAssertTrue(fm.contentsEqual(atPath: binary.path, andPath: source.appendingPathComponent("Contents/MacOS/OSDrop").path))
        } else {
            XCTAssertEqual(try String(contentsOf: extracted.appendingPathComponent("Contents/version"), encoding: .utf8), old.lastPathComponent)
        }
    }

    #if RELEASE_VERIFICATION
    /// Called by release.yml against the exact files submitted for publication.
    func testSignedReleaseAssets() throws {
        let env = ProcessInfo.processInfo.environment
        let workspace = URL(fileURLWithPath: try XCTUnwrap(env["GITHUB_WORKSPACE"]), isDirectory: true)
        let tag = try XCTUnwrap(env["RELEASE_TAG"])
        let version = String(tag.dropFirst())
        let repository = try XCTUnwrap(env["GITHUB_REPOSITORY"])
        let team = try XCTUnwrap(env["APPLE_TEAM_ID"])
        let staging = URL(fileURLWithPath: try XCTUnwrap(env["UPDATE_STAGING"]), isDirectory: true)
        let rootURL = "https://github.com/\(repository)/releases/download/\(tag)/Dropmunk_\(version)_universal"
        let data = try Data(contentsOf: workspace.appendingPathComponent("latest.json"))
        guard data.count <= AppUpdater.maxManifestBytes else { return XCTFail("Oversized manifest") }
        let manifest = try JSONDecoder().decode(UpdateManifest.self, from: data)
        let validated = try AppUpdater.validateManifest(manifest, allowLocalhostHTTP: false)
        let archive = workspace.appendingPathComponent("Dropmunk_\(version)_universal.app.tar.gz")
        let size = try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard validated.version.description == version,
              manifest.url == "\(rootURL).app.tar.gz", manifest.dmgUrl == "\(rootURL).dmg",
              validated.sha256 == env["ARCHIVE_SHA"], let size, size > 0, size <= AppUpdater.maxArchiveBytes else {
            return XCTFail("Release manifest, archive size, digest or asset URLs do not match this release.")
        }
        let app = try AppUpdater.extractArchive(archive, to: staging)
        try AppUpdater.verifyExtractedApp(
            app, expectedTeamID: team, expectedBundleID: AppUpdater.expectedBundleID, expectedVersion: validated.version
        )
    }
    #endif

    func testUnrelatedArchiveDoesNotCreateStagingDirectory() throws {
        let archive = root.appendingPathComponent("other.app.tar.gz")
        let tar = try AppUpdater.runProcess("/usr/bin/tar", arguments: [
            "--no-mac-metadata", "-czf", archive.path, "-C", root.path, new.lastPathComponent
        ])
        XCTAssertEqual(tar.status, 0, tar.stderr)
        let staging = root.appendingPathComponent("staging")
        XCTAssertThrowsError(try AppUpdater.extractArchive(archive, to: staging))
        XCTAssertFalse(fm.fileExists(atPath: staging.path))
    }

    func testVerboseFailureKeepsBoundedDiagnostics() throws {
        let result = try AppUpdater.runProcess(
            "/bin/sh", arguments: ["-c", "printf '%100000s' a; printf '%100000s' b >&2; exit 7"],
            timeoutSeconds: 3, maxRetainedBytes: 1024
        )
        XCTAssertEqual(result.status, 7)
        XCTAssertEqual(result.stdout.utf8.count, 1024)
        XCTAssertEqual(result.stderr.utf8.count, 1024)
        XCTAssertTrue(result.truncated)
    }

    func testProcessDeadlineAlsoAppliesWhenBothStreamsAreClosed() throws {
        let start = ContinuousClock.now
        do {
            _ = try AppUpdater.runProcess(
                "/bin/sh", arguments: ["-c", "exec 1>&- 2>&-; exec /bin/sleep 10"], timeoutSeconds: 0.15
            )
            XCTFail("Expected a process deadline")
        } catch AppUpdaterError.processTimedOut(let name) {
            XCTAssertEqual(name, "sh")
            XCTAssertLessThan(start.duration(to: .now), .seconds(4))
        }
    }

    func testCancelledProcessExitsPromptly() async throws {
        let task = Task.detached { try AppUpdater.runProcess("/bin/sleep", arguments: ["5"], timeoutSeconds: 4) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Child was not cancelled")
        } catch is CancellationError {}
    }

    func testClientMatchesBuildAndManifestSemVerFixtures() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "release-versions", withExtension: "json"))
        let versions = try JSONDecoder().decode([String: [String]].self, from: Data(contentsOf: url))
        for version in try XCTUnwrap(versions["valid"]) {
            XCTAssertEqual(try SemVer.parse(version).description, version)
        }
        for version in try XCTUnwrap(versions["invalid"]) {
            XCTAssertThrowsError(try SemVer.parse(version))
        }
    }

    func testPrereleaseIdentifiersDoNotRequireMachineIntegers() throws {
        let large = try SemVer.parse("1.0.0-9999999999999999999999")
        let larger = try SemVer.parse("1.0.0-10000000000000000000000")
        let word = try SemVer.parse("1.0.0--1")
        XCTAssertLessThan(large, larger)
        XCTAssertLessThan(larger, word)
    }
}
