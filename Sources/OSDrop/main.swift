import AppKit

MainActor.assumeIsolated {
    if ProcessInfo.processInfo.arguments.dropFirst().first == "--check-shaders" {
        exit(MercuryWellView.checkPackagedShaders() ? EXIT_SUCCESS : EXIT_FAILURE)
    }
    let app = NSApplication.shared
    // Check before opening history. A second copy could mark live drops as interrupted.
    guard !UpdateRelaunch.alreadyRunning() else { return }
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
