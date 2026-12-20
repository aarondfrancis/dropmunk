import AppKit
import OSDropCore

/// Keep the current process running, including its error UI, until Launch
/// Services confirms that the replacement finished launching.
@MainActor
final class UpdateRelaunch {
    private var application: NSRunningApplication?
    private var error: Error?
    private var expired = false

    func launch(_ bundle: URL) async throws {
        try Task.checkCancellation()
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = false
        config.addsToRecentItems = false
        config.promptsUserIfNeeded = false
        NSWorkspace.shared.openApplication(at: bundle, configuration: config) { app, error in
            Task { @MainActor in
                self.error = error
                guard let app, app.processIdentifier != getpid(),
                      app.bundleURL?.resolvingSymlinksInPath().path == bundle.resolvingSymlinksInPath().path else {
                    if error == nil { self.error = AppUpdaterError.relaunchFailed("Launch Services did not return the updated app.") }
                    return
                }
                if self.expired { app.terminate() }
                else { self.application = app }
            }
        }

        let deadline = ContinuousClock.now + .seconds(30)
        do {
            while ContinuousClock.now < deadline {
                if let error { throw error }
                if let application {
                    if application.isTerminated {
                        throw AppUpdaterError.relaunchFailed("The updated app quit during startup.")
                    }
                    if application.isFinishedLaunching { return }
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw AppUpdaterError.relaunchFailed("The updated app did not finish launching within 30 seconds.")
        } catch {
            expired = true
            application?.terminate()
            throw error
        }
    }
}
