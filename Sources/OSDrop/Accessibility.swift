import AppKit

/// Speaks results that otherwise appear only as a short-lived floating message.
@MainActor
enum AccessibilityAnnouncement {
    static func post(_ message: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue
        ])
    }
}

enum WellAction {
    case openSettings
    case chooseFiles
}

/// Outside a file drag, the global monitor sees every text selection and window
/// move. Limit how often those events ask the pasteboard server for its count.
struct DragPasteboardPoll {
    static let interval: TimeInterval = 0.05
    private var last: TimeInterval?

    mutating func shouldRead(at time: TimeInterval) -> Bool {
        if let last, time >= last, time - last < Self.interval { return false }
        last = time
        return true
    }

    mutating func reset() { last = nil }
}
