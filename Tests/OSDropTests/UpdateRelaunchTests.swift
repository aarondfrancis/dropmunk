import Foundation
import XCTest
@testable import OSDrop
@testable import OSDropCore

@MainActor
private final class FakeApp: RelaunchedApplication {
    let processIdentifier: pid_t
    var bundleURL: URL?
    var launchDate: Date?
    var isFinishedLaunching: Bool
    var isTerminated = false
    private(set) var terminations = 0

    init(_ pid: pid_t, bundle: URL? = nil, launched: TimeInterval? = nil, finished: Bool = false) {
        processIdentifier = pid
        bundleURL = bundle
        launchDate = launched.map { Date(timeIntervalSince1970: $0) }
        isFinishedLaunching = finished
    }

    func terminate() -> Bool {
        terminations += 1
        return true
    }
}

/// Time only moves when the code under test sleeps.
@MainActor
private final class FakeSystem {
    private let start = ContinuousClock.now
    private(set) var elapsed: Duration = .zero
    private(set) var completion: UpdateRelaunch.Completion?
    private(set) var opened: [URL] = []
    var onOpen: (UpdateRelaunch.Completion) -> Void = { _ in }
    var onTick: (Duration) -> Void = { _ in }

    var relaunch: UpdateRelaunch {
        UpdateRelaunch(system: .init(
            open: { url, completion in
                self.opened.append(url)
                self.completion = completion
                self.onOpen(completion)
            },
            now: { self.start + self.elapsed },
            sleep: {
                self.elapsed += $0
                self.onTick(self.elapsed)
                await Task.yield()
                try Task.checkCancellation()
            }
        ))
    }
}

final class UpdateRelaunchTests: XCTestCase {
    private let bundle = URL(fileURLWithPath: "/Applications/Dropmunk.app")

    @MainActor private func failure(_ relaunch: UpdateRelaunch) async -> String? {
        do {
            try await relaunch.launch(bundle)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    @MainActor func testLaunchWaitsUntilTheNewAppFinishesLaunching() async throws {
        let system = FakeSystem()
        let app = FakeApp(9001, bundle: bundle)
        system.onOpen = { $0(app, nil) }
        system.onTick = { if $0 >= .seconds(3) { app.isFinishedLaunching = true } }
        let relaunch = system.relaunch
        try await relaunch.launch(bundle)
        XCTAssertEqual(system.opened, [bundle])
        XCTAssertEqual(system.elapsed, .seconds(3))
        XCTAssertEqual(app.terminations, 0)
        relaunch.quit()
        XCTAssertEqual(app.terminations, 1)
    }

    @MainActor func testUnrelatedOrCurrentAppIsRefusedButNeverTerminated() async {
        let other = FakeApp(9002, bundle: URL(fileURLWithPath: "/Applications/Other.app"), finished: true)
        let current = FakeApp(getpid(), bundle: bundle, finished: true)
        for app in [other, current] {
            let system = FakeSystem()
            system.onOpen = { $0(app, nil) }
            let relaunch = system.relaunch
            let message = await failure(relaunch)
            XCTAssertEqual(message, "Launch Services did not return the updated app.")
            relaunch.quit()
            XCTAssertEqual(app.terminations, 0)
        }
    }

    @MainActor func testLaunchServicesErrorIsReported() async {
        let system = FakeSystem()
        system.onOpen = { $0(nil, AppUpdaterError.relaunchFailed("fixture")) }
        let message = await failure(system.relaunch)
        XCTAssertEqual(message, "fixture")
    }

    @MainActor func testEarlyExitFails() async {
        let system = FakeSystem()
        let app = FakeApp(9003, bundle: bundle)
        system.onOpen = { $0(app, nil) }
        system.onTick = { if $0 >= .seconds(1) { app.isTerminated = true } }
        let message = await failure(system.relaunch)
        XCTAssertEqual(message, "The updated app quit during startup.")
        XCTAssertEqual(system.elapsed, .seconds(1))
    }

    @MainActor func testTimeoutTerminatesAnAppThatNeverFinishes() async {
        let system = FakeSystem()
        let app = FakeApp(9004, bundle: bundle)
        system.onOpen = { $0(app, nil) }
        let message = await failure(system.relaunch)
        XCTAssertEqual(message, "The updated app did not finish launching within 30 seconds.")
        XCTAssertEqual(system.elapsed, .seconds(30))
        XCTAssertEqual(app.terminations, 1)
    }

    @MainActor func testAppArrivingAfterTheTimeoutIsTerminated() async {
        let system = FakeSystem()
        let message = await failure(system.relaunch)
        XCTAssertNotNil(message)
        let late = FakeApp(9005, bundle: bundle, finished: true)
        let unrelated = FakeApp(9006, bundle: URL(fileURLWithPath: "/Applications/Other.app"))
        system.completion?(late, nil)
        system.completion?(unrelated, nil)
        XCTAssertEqual(late.terminations, 1)
        XCTAssertEqual(unrelated.terminations, 0)
    }

    @MainActor func testCancellationTerminatesTheNewApp() async {
        let system = FakeSystem()
        let app = FakeApp(9007, bundle: bundle)
        system.onOpen = { $0(app, nil) }
        let relaunch = system.relaunch
        let bundle = bundle
        let task = Task { try await relaunch.launch(bundle) }
        system.onTick = { _ in task.cancel() }
        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(app.terminations, 1)
    }

    @MainActor func testFailedRelaunchRestoresTheInstalledApp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("osdrop relaunch \(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("Dropmunk.app")
        let new = root.appendingPathComponent("New.app")
        for app in [old, new] {
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            try Data(app.lastPathComponent.utf8).write(to: app.appendingPathComponent("version"))
        }
        let system = FakeSystem()
        let app = FakeApp(9008, bundle: old)
        system.onOpen = { $0(app, nil) }
        let relaunch = system.relaunch
        do {
            try await AppUpdater.atomicSwapApp(extractedApp: new, destination: old, verifyStaged: { _ in }) {
                try await relaunch.launch($0)
            }
            XCTFail("Expected the relaunch to time out")
        } catch AppUpdaterError.relaunchFailed(let message) {
            XCTAssertTrue(message.contains("previous app was restored"), message)
        }
        XCTAssertEqual(try String(contentsOf: old.appendingPathComponent("version"), encoding: .utf8), "Dropmunk.app")
        XCTAssertEqual(app.terminations, 1)
    }

    @MainActor func testSecondCopyYieldsUnlessTheInstallerStartedIt() {
        let current = FakeApp(200, launched: 20)
        func yields(to others: FakeApp..., installer: pid_t? = nil) -> Bool {
            UpdateRelaunch.shouldYield(current: current, to: others, installer: installer)
        }
        XCTAssertFalse(yields())
        XCTAssertFalse(yields(to: current))
        XCTAssertTrue(yields(to: FakeApp(100, launched: 10, finished: true)))
        XCTAssertFalse(yields(to: FakeApp(100, launched: 10, finished: true), installer: 100))
        XCTAssertTrue(yields(to: FakeApp(100, finished: true), FakeApp(150, finished: true), installer: 100))

        let exited = FakeApp(100, launched: 10, finished: true)
        exited.isTerminated = true
        XCTAssertFalse(yields(to: exited))

        // Of two copies starting together, exactly one may continue.
        XCTAssertTrue(yields(to: FakeApp(300, launched: 10)))
        XCTAssertFalse(yields(to: FakeApp(100, launched: 30)))
        XCTAssertTrue(yields(to: FakeApp(100, launched: 20)))
        XCTAssertFalse(yields(to: FakeApp(300, launched: 20)))
    }
}
