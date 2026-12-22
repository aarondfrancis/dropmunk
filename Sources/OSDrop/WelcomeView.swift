import AppKit
import SwiftUI
import OSDropCore

enum SetupChoice { case server, webhook, s3 }

struct WelcomeView: View {
    let choose: (SetupChoice) -> Void
    let dismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            DropmunkPortrait()
                .frame(height: 320)
                .padding(.top, 42)
            Text("Dropmunk")
                .font(.system(size: 35, weight: .semibold, design: .rounded))
                .tracking(-0.9)
                .foregroundStyle(DropmunkBrand.title)
            Text("Drop a file into the dent in your desktop.\nIt goes straight to the destination you choose.")
                .font(.system(size: 15))
                .multilineTextAlignment(.center)
                .lineSpacing(4)
                .padding(.top, 7)

            Button { choose(.server) } label: {
                HStack(spacing: 10) {
                    Text("Connect a Server")
                    Image(systemName: "arrow.right").font(.system(size: 14, weight: .medium))
                }
                .font(.system(size: 15, weight: .medium))
                .padding(.horizontal, 24)
                .frame(height: 44)
                .contentShape(Capsule())
            }
            .buttonStyle(WelcomeButtonStyle())
            .keyboardShortcut(.defaultAction)
            .padding(.top, 25)

            HStack(spacing: 22) {
                Button("Add a Webhook") { choose(.webhook) }
                Button("Add S3 Storage") { choose(.s3) }
            }
                .buttonStyle(.plain)
                .font(.system(size: 14, weight: .medium))
                .underline()
                .padding(.top, 15)

            Spacer(minLength: 10)
            HStack(spacing: 8) {
                Button("Set Up Later", action: dismiss)
                    .buttonStyle(.plain)
                    .fontWeight(.medium)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                DropmunkMark.silhouette.frame(width: 20, height: 20).accessibilityHidden(true)
                Text("Right-click the chipmunk for settings.")
            }
            .font(.system(size: 12))
            .padding(.horizontal, 22)
            .padding(.bottom, 20)
        }
        .foregroundStyle(DropmunkBrand.quiet)
        .frame(width: 520, height: 644)
        .background(DropmunkBrand.backdrop)
        .preferredColorScheme(.dark)
    }
}

private struct WelcomeButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(DropmunkBrand.onAmber)
            .background(Capsule().fill(DropmunkBrand.amberFill))
            .brightness(configuration.isPressed ? -0.08 : 0)
            .shadow(color: .black.opacity(0.3), radius: 6, y: 4)
    }
}

@MainActor
final class WelcomeWindow: NSWindow {
    /// Consume the launch hint even for configured installs. Signing out later
    /// should never cause a setup window to appear at login.
    static func takeLaunchHint(for prefs: DropPreferences, defaults: UserDefaults = .standard) -> Bool {
        let key = "dropmunk.didShowWelcome"
        guard !defaults.bool(forKey: key) else { return false }
        defaults.set(true, forKey: key)
        return !prefs.destinationLoadFailed && !prefs.historyLoadFailed
            && prefs.oauthConnections.isEmpty && prefs.webhookConnections.isEmpty && prefs.s3Connections.isEmpty
            && prefs.recentDrops.isEmpty && !prefs.showBlendMigrationNotice
    }

    init(onChoose: @escaping (SetupChoice) -> Void) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 644),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        title = "Welcome to Dropmunk"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        isRestorable = false
        let view = WelcomeView(choose: onChoose, dismiss: { [weak self] in self?.close() })
        let hosting = NSHostingView(rootView: view)
        // The native traffic lights sit above the artwork, inside the full content rect.
        hosting.safeAreaRegions = []
        contentView = hosting
        center()
    }
}
