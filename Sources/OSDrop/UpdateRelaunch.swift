import AppKit
import OSDropCore

/// The parts of `NSRunningApplication` that decide a relaunch.
@MainActor
protocol RelaunchedApplication: AnyObject {
    var processIdentifier: pid_t { get }
    var bundleURL: URL? { get }
    var launchDate: Date? { get }
    var isFinishedLaunching: Bool { get }
    var isTerminated: Bool { get }
    @discardableResult func terminate() -> Bool
}

extension NSRunningApplication: RelaunchedApplication {}

@MainActor
protocol UpdateRelaunching: AnyObject, Sendable {
    /// Returns once the updated app has finished launching.
    func launch(_ bundle: URL) async throws
    /// Asks the app confirmed by `launch` to quit.
    func quit()
}

/// Keep the current process running, including its error UI, until Launch
/// Services confirms that the replacement finished launching.
@MainActor
final class UpdateRelaunch: UpdateRelaunching {
    typealias Completion = @MainActor (_ app: (any RelaunchedApplication)?, _ error: Error?) -> Void

    /// Launch Services and time, replaceable in tests.
    struct System {
        var open: @MainActor (_ bundle: URL, _ completion: @escaping Completion) -> Void
        var now: @MainActor () -> ContinuousClock.Instant
        var sleep: @MainActor (Duration) async throws -> Void

        @MainActor static let live = System(
            open: { bundle, completion in
                let config = NSWorkspace.OpenConfiguration()
                config.createsNewApplicationInstance = true
                config.activates = false
                config.addsToRecentItems = false
                config.promptsUserIfNeeded = false
                NSWorkspace.shared.openApplication(at: bundle, configuration: config) { app, error in
                    Task { @MainActor in completion(app, error) }
                }
            },
            now: { ContinuousClock.now },
            sleep: { try await Task.sleep(for: $0) }
        )
    }

    private let system: System
    private var application: (any RelaunchedApplication)?
    private var error: Error?
    private var expired = false

    init() { system = .live }
    init(system: System) { self.system = system }

    /// Launch Services can run two bundles with the same identifier from
    /// different folders. Only an in-place update needs an overlapping launch.
    static func alreadyRunning() -> Bool {
        let current = NSRunningApplication.current
        guard let identifier = current.bundleIdentifier, let bundle = current.bundleURL,
              bundle.pathExtension == "app" else { return false }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
        return shouldYield(current: current, to: others, installer: AppUpdater.installingProcessID(for: bundle))
    }

    static func shouldYield(
        current: any RelaunchedApplication, to others: [any RelaunchedApplication], installer: pid_t?
    ) -> Bool {
        others.contains { other in
            if other.processIdentifier == current.processIdentifier || other.isTerminated { return false }
            if other.processIdentifier == installer { return false }
            if other.isFinishedLaunching { return true }
            // If both copies are starting together, keep the earlier one.
            if let a = other.launchDate, let b = current.launchDate, a != b { return a < b }
            return other.processIdentifier < current.processIdentifier
        }
    }

    func launch(_ bundle: URL) async throws {
        try Task.checkCancellation()
        system.open(bundle) { app, error in
            self.error = error
            guard let app, app.processIdentifier != getpid(),
                  app.bundleURL?.resolvingSymlinksInPath().path == bundle.resolvingSymlinksInPath().path else {
                if error == nil { self.error = AppUpdaterError.relaunchFailed("Launch Services did not return the updated app.") }
                return
            }
            if self.expired { app.terminate() }
            else { self.application = app }
        }

        let deadline = system.now() + .seconds(30)
        do {
            while system.now() < deadline {
                if let error { throw error }
                if let application {
                    if application.isTerminated {
                        throw AppUpdaterError.relaunchFailed("The updated app quit during startup.")
                    }
                    if application.isFinishedLaunching { return }
                }
                try await system.sleep(.milliseconds(100))
            }
            throw AppUpdaterError.relaunchFailed("The updated app did not finish launching within 30 seconds.")
        } catch {
            expired = true
            application?.terminate()
            throw error
        }
    }

    func quit() {
        application?.terminate()
    }
}
