import ServiceManagement

/// Lets tests cover each Login Items state without registering the test runner.
@MainActor
struct LoginItem {
    let status: () -> SMAppService.Status
    let setEnabled: (Bool) throws -> Void

    static let system = LoginItem(
        status: { SMAppService.mainApp.status },
        setEnabled: { enabled in
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        }
    )
}
