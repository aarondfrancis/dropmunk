import AppKit

MainActor.assumeIsolated {
    if ProcessInfo.processInfo.arguments.dropFirst().first == "--check-shaders" {
        exit(MercuryWellView.checkPackagedShaders() ? EXIT_SUCCESS : EXIT_FAILURE)
    }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
