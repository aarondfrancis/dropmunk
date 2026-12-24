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

    /// The PID is live in every case. Only its start time tells a real installer
    /// from an unrelated process that reused the number after a crash.
    func testMarkerWrittenBeforeItsProcessStartedIsReclaimed() async throws {
        let lock = root.appendingPathComponent(".OS Drop.app.install.lock")
        let target = old
        try Data("\(getpid())\n".utf8).write(to: lock)
        XCTAssertEqual(AppUpdater.installingProcessID(for: target), getpid())
        do {
            try await AppUpdater.atomicSwapApp(extractedApp: new, destination: target, verifyStaged: { _ in }) { _ in
                XCTFail("Unexpected launch")
            }
            XCTFail("Expected the live installer to keep its lock")
        } catch AppUpdaterError.installFailed {}
        XCTAssertTrue(fm.fileExists(atPath: lock.path))

        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -30 * 86_400)], ofItemAtPath: lock.path)
        XCTAssertNil(AppUpdater.installingProcessID(for: target))
        try await AppUpdater.atomicSwapApp(extractedApp: new, destination: target, verifyStaged: { _ in }) { app in
            XCTAssertEqual(AppUpdater.installingProcessID(for: app), getpid())
        }
        XCTAssertFalse(fm.fileExists(atPath: lock.path))
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("Contents/version"), encoding: .utf8), "Replacement.app")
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

    func testReleaseArchiveRoundTrip() async throws {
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
        let extracted = try await AppUpdater.extractArchive(archive, to: root.appendingPathComponent("staging"))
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
    func testSignedReleaseAssets() async throws {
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
        let app = try await AppUpdater.extractArchive(archive, to: staging)
        try await AppUpdater.verifyExtractedApp(
            app, expectedTeamID: team, expectedBundleID: AppUpdater.expectedBundleID, expectedVersion: validated.version,
            requireNotarization: true
        )
    }
    #endif

    func testUnrelatedArchiveDoesNotCreateStagingDirectory() async throws {
        let archive = root.appendingPathComponent("other.app.tar.gz")
        let tar = try AppUpdater.runProcess("/usr/bin/tar", arguments: [
            "--no-mac-metadata", "-czf", archive.path, "-C", root.path, new.lastPathComponent
        ])
        XCTAssertEqual(tar.status, 0, tar.stderr)
        let staging = root.appendingPathComponent("staging")
        do {
            _ = try await AppUpdater.extractArchive(archive, to: staging)
            XCTFail("Expected an unexpected root to be rejected")
        } catch AppUpdaterError.extractionFailed {}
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

    /// Hold more tools than there are cooperative threads. If waiting used those
    /// threads, nothing could run to release them.
    func testWaitingForToolsLeavesConcurrencyThreadsFree() async throws {
        let folder = root!
        let count = ProcessInfo.processInfo.activeProcessorCount + 4
        let script = "touch \"$0/started-$1\"; while [ ! -e \"$0/release\" ]; do /bin/sleep 0.05; done"
        try await withThrowingTaskGroup(of: Int32.self) { group in
            for index in 0..<count {
                group.addTask {
                    try await AppUpdater.runTool(
                        "/bin/sh", arguments: ["-c", script, folder.path, "\(index)"], timeoutSeconds: 20
                    ).status
                }
            }
            group.addTask {
                while try FileManager.default.contentsOfDirectory(atPath: folder.path)
                    .filter({ $0.hasPrefix("started-") }).count < count {
                    try await Task.sleep(for: .milliseconds(20))
                }
                try Data().write(to: folder.appendingPathComponent("release"))
                return 0
            }
            for try await status in group { XCTAssertEqual(status, 0) }
        }
    }

    func testCancellingAToolStopsItsProcess() async throws {
        let started = root.appendingPathComponent("tool-pid")
        let task = Task {
            try await AppUpdater.runTool(
                "/bin/sh", arguments: ["-c", "echo $$ > \"$0.tmp\"; mv \"$0.tmp\" \"$0\"; exec /bin/sleep 30", started.path]
            )
        }
        while !fm.fileExists(atPath: started.path) { try await Task.sleep(for: .milliseconds(10)) }
        let pid = try XCTUnwrap(pid_t(String(contentsOf: started, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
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

    func testVersionSuffixesPreserveHyphensAndOnlyBuildAllowsNumericPadding() throws {
        let version = try SemVer.parse("1.2.3-rc-1.0+build-2.007")
        XCTAssertEqual(version.prerelease, ["rc-1", "0"])
        XCTAssertEqual(version.build, ["build-2", "007"])
        for suffix in ["-", "+", "-+build", "-rc.", "+.build", "-00", "-é", "+a+b"] {
            let raw = "1.2.3" + suffix
            XCTAssertThrowsError(try SemVer.parse(raw)) {
                XCTAssertEqual($0 as? AppUpdaterError, .invalidVersion(raw))
            }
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
