import AppKit
import ServiceManagement
import SwiftUI
import OSDropCore

@MainActor
final class SettingsController: ObservableObject {
    let preferences: DropPreferences
    let backdrop: BackdropCaptureService
    private let uploader: DropUploader
    private let oauthClient: OAuthClient
    private let updater: AppUpdater

    @Published var selectedTab: Tab = .destination
    @Published var showKey: Bool = false
    @Published var handshakeStatus: HandshakeResult?
    @Published var testingHandshake: Bool = false
    @Published var signingIn: Bool = false
    @Published var signInError: String?
    @Published var launchAtLogin: Bool = false
    @Published var updateInfo: UpdateInfo?
    @Published var checkingForUpdates: Bool = false
    @Published var installingUpdate: Bool = false
    @Published var updateProgress: UpdateDownloadProgress?
    @Published var updateInstallError: String?

    private var signInTask: Task<Void, Never>?
    private var backgroundUpdateTask: Task<Void, Never>?

    var currentVersion: String { AppUpdater.bundleShortVersion() }

    var onLayoutChanged: (() -> Void)?
    var onBackdropModeChanged: (() -> Void)?
    var onWindowLayerChanged: (() -> Void)?
    var onMenuBarVisibilityChanged: (() -> Void)?
    var onRefreshBackdrop: (() -> Void)?
    var onRetryDrop: ((DropRecord) -> Void)?
    var onQuit: (() -> Void)?

    enum Tab: String, CaseIterable, Identifiable {
        case destination = "Destination"
        case recent = "Drops"
        case appearance = "Appearance"

        var id: String { rawValue }
    }

    init(
        preferences: DropPreferences,
        backdrop: BackdropCaptureService,
        uploader: DropUploader,
        oauthClient: OAuthClient = OAuthClient(),
        updater: AppUpdater = AppUpdater()
    ) {
        self.preferences = preferences
        self.backdrop = backdrop
        self.uploader = uploader
        self.oauthClient = oauthClient
        self.updater = updater
        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    deinit {
        backgroundUpdateTask?.cancel()
    }

    func startBackgroundUpdateChecks() {
        guard AppUpdater.shouldRunBackgroundChecks() else { return }
        backgroundUpdateTask?.cancel()
        backgroundUpdateTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(AppUpdater.initialCheckDelaySeconds * 1_000_000_000))
            while !Task.isCancelled {
                guard let self else { return }
                let info = await self.updater.checkNow()
                if !Task.isCancelled {
                    self.updateInfo = info
                }
                try? await Task.sleep(nanoseconds: UInt64(AppUpdater.checkIntervalSeconds * 1_000_000_000))
            }
        }
    }

    func checkForUpdates() {
        guard !checkingForUpdates, !installingUpdate else { return }
        checkingForUpdates = true
        updateInstallError = nil
        Task {
            let info = await updater.checkNow()
            updateInfo = info
            checkingForUpdates = false
        }
    }

    func installAvailableUpdate() {
        guard !installingUpdate, let targetVersion = updateInfo?.newVersion else { return }
        installingUpdate = true
        updateProgress = nil
        updateInstallError = nil

        Task {
            do {
                _ = try await updater.downloadAndInstall(expectedVersion: targetVersion) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.updateProgress = progress
                    }
                }
                NSApp.terminate(nil)
            } catch {
                installingUpdate = false
                updateProgress = nil
                updateInstallError = error.localizedDescription
            }
        }
    }

    func openUpdateDMG() {
        guard let raw = updateInfo?.dmgURL, let url = URL(string: raw) else { return }
        NSWorkspace.shared.open(url)
    }

    func startOAuthSignIn() {
        signInTask?.cancel()
        signingIn = true
        signInError = nil
        handshakeStatus = nil

        let rawURL = preferences.osBaseURL
        let macName = Host.current().localizedName ?? "Mac"
        let clientName = "OS Drop (\(macName))"

        signInTask = Task {
            do {
                let result = try await oauthClient.signIn(
                    rawBaseURL: rawURL,
                    clientName: clientName
                ) { authURL in
                    DispatchQueue.main.async {
                        NSWorkspace.shared.open(authURL)
                    }
                }
                guard !Task.isCancelled else { return }
                preferences.applyOAuthSignIn(result)
                signingIn = false
                signInError = nil
                handshakeStatus = HandshakeResult(ok: true, statusCode: 200, latencyMs: 0, message: "Connected")
            } catch is CancellationError {
                signingIn = false
            } catch {
                signingIn = false
                signInError = error.localizedDescription
            }
        }
    }

    func cancelOAuthSignIn() {
        signInTask?.cancel()
        signInTask = nil
        signingIn = false
    }

    func signOut() {
        let token = preferences.oauthAccessToken
        let revokeURL = preferences.oauthRevocationEndpoint
        preferences.clearOAuthSession()
        handshakeStatus = nil
        signInError = nil
        Task {
            await oauthClient.revoke(revocationEndpoint: revokeURL, token: token)
        }
    }

    func runHandshake() {
        testingHandshake = true
        handshakeStatus = nil
        signInError = nil

        switch preferences.authMode {
        case .laravelOS:
            let endpoint = preferences.discoveredDropsEndpoint
            let token = preferences.oauthAccessToken
            let base = preferences.osBaseURL
            Task {
                let res = await uploader.testHandshake(endpointRaw: endpoint, auth: .bearer(token))
                if res.ok, let baseURL = OAuthClient.normalizeBaseURL(base) {
                    let meURL = baseURL.appendingPathComponent("api/me").absoluteString
                    if let snap = try? await oauthClient.fetchAccount(
                        meEndpoint: meURL,
                        token: token,
                        fallbackDropsEndpoint: endpoint
                    ) {
                        preferences.applyAccountSnapshot(snap)
                    }
                } else if res.statusCode == 401 {
                    signInError = "Token was revoked on Laravel OS — sign in again."
                }
                testingHandshake = false
                handshakeStatus = res
            }
        case .customWebhook:
            let endpoint = preferences.endpointURL
            let key = preferences.signingKey
            Task {
                let res = await uploader.testHandshake(endpointRaw: endpoint, auth: .hmacSecret(key))
                testingHandshake = false
                handshakeStatus = res
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }
    }
}

struct SettingsPopoverView: View {
    @ObservedObject var controller: SettingsController
    @ObservedObject var prefs: DropPreferences
    @ObservedObject var backdrop: BackdropCaptureService

    init(controller: SettingsController) {
        self.controller = controller
        self.prefs = controller.preferences
        self.backdrop = controller.backdrop
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.22)
            tabPicker
            if let update = controller.updateInfo, update.available, let newVer = update.newVersion, controller.selectedTab != .appearance {
                Divider().opacity(0.15)
                HStack(spacing: 8) {
                    Circle()
                        .fill(Color.blue)
                        .frame(width: 6, height: 6)
                    Text("OS Drop v\(newVer) available")
                        .font(.system(size: 11, weight: .medium))
                    Spacer()
                    Button("View") {
                        controller.selectedTab = .appearance
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.blue.opacity(0.25)))
                    .foregroundStyle(Color(red: 0.68, green: 0.84, blue: 1.0))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Color.blue.opacity(0.08))
            }
            Divider().opacity(0.15)

            ScrollView {
                Group {
                    switch controller.selectedTab {
                    case .destination:
                        destinationPane
                    case .recent:
                        recentDropsPane
                    case .appearance:
                        appearancePane
                    }
                }
                .padding(14)
                .frame(width: 356, alignment: .leading)
            }
            .frame(maxHeight: 384)

            Divider().opacity(0.2)
            footer
        }
        .frame(width: 356)
        .preferredColorScheme(.dark)
    }

    // MARK: - Header & Tabs

    private var header: some View {
        HStack(spacing: 8) {
            ZStack {
                Circle()
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.18), .white.opacity(0.55)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1.25
                    )
                    .frame(width: 18, height: 18)
                Circle()
                    .fill(.black.opacity(0.85))
                    .frame(width: 10, height: 10)
            }

            Text("OS Drop")
                .font(.system(size: 13.5, weight: .semibold))

            Spacer()

            HStack(spacing: 5) {
                Circle()
                    .fill(prefs.isConfigured ? Color.green : Color.orange)
                    .frame(width: 6, height: 6)
                Text(prefs.isConfigured ? prefs.endpointHostLabel : "Sign In")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(.white.opacity(0.07)))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private var tabPicker: some View {
        HStack(spacing: 4) {
            ForEach(SettingsController.Tab.allCases) { tab in
                Button {
                    controller.selectedTab = tab
                } label: {
                    HStack(spacing: 4) {
                        Text(tab.rawValue)
                        if tab == .recent && !prefs.recentDrops.isEmpty {
                            Text("\(prefs.recentDrops.count)")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(.white.opacity(0.12)))
                        }
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(controller.selectedTab == tab ? .white.opacity(0.14) : .clear)
                    )
                    .foregroundStyle(controller.selectedTab == tab ? .primary : .secondary)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.05)))
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    // MARK: - Destination Pane (OAuth Primary + Custom Webhook Fallback)

    private var destinationPane: some View {
        Group {
            if prefs.authMode == .laravelOS {
                laravelOSPane
            } else {
                customWebhookPane
            }
        }
    }

    private var laravelOSPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            if prefs.isSignedInToOS {
                // Connected account summary card
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 8) {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 7, height: 7)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(prefs.workspaceName.isEmpty ? "Laravel OS" : prefs.workspaceName)
                                .font(.system(size: 12.5, weight: .semibold))
                            Text(prefs.accountEmail.isEmpty ? prefs.osBaseURL : prefs.accountEmail)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button("Sign Out") {
                            controller.signOut()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(.white.opacity(0.07)))
                    }

                    Text(prefs.osBaseURL)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                .padding(11)
                .background(
                    RoundedRectangle(cornerRadius: 9)
                        .fill(.white.opacity(0.05))
                        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.white.opacity(0.09), lineWidth: 1))
                )

                // Dynamically discovered destinations from /api/me
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Drop Destination")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("Discovered from OS")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                    HStack(spacing: 6) {
                        ForEach(prefs.discoveredDestinations) { dest in
                            Button(dest.label) {
                                prefs.selectedDestinationID = dest.id
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(prefs.selectedDestinationID == dest.id ? Color.accentColor.opacity(0.24) : .white.opacity(0.05))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .strokeBorder(
                                                prefs.selectedDestinationID == dest.id ? Color.accentColor.opacity(0.55) : .white.opacity(0.08),
                                                lineWidth: 1
                                            )
                                    )
                            )
                            .foregroundStyle(prefs.selectedDestinationID == dest.id ? .primary : .secondary)
                        }
                    }
                }

                if let err = controller.signInError {
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                }

                HStack {
                    Button {
                        controller.runHandshake()
                    } label: {
                        HStack(spacing: 6) {
                            if controller.testingHandshake {
                                ProgressView().controlSize(.small)
                            }
                            Text(controller.testingHandshake ? "Checking…" : "Test Connection")
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(.white.opacity(0.09))
                                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.14), lineWidth: 1))
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.testingHandshake)

                    Spacer()

                    if let res = controller.handshakeStatus {
                        Text(res.message)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(res.ok ? Color.green : Color.red)
                            .lineLimit(1)
                    }
                }
            } else {
                // Signed-out 1-field OAuth sign-in flow
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("Laravel OS URL")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("OAuth 2.1 + PKCE")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                    TextField("https://os.yourdomain.com", text: $prefs.osBaseURL)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(.black.opacity(0.32))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7)
                                        .strokeBorder(.white.opacity(0.12), lineWidth: 1)
                                )
                        )
                        .onSubmit {
                            if !controller.signingIn { controller.startOAuthSignIn() }
                        }
                }

                if controller.signingIn {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Approve in your browser…")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Cancel") {
                            controller.cancelOAuthSignIn()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.06)))
                } else {
                    Button {
                        controller.startOAuthSignIn()
                    } label: {
                        Text("Sign in with Laravel OS")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.92)))
                            .foregroundStyle(Color(red: 0.08, green: 0.09, blue: 0.12))
                    }
                    .buttonStyle(.plain)
                    .disabled(prefs.osBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .opacity(prefs.osBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.45 : 1.0)
                }

                if let err = controller.signInError {
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                }

                Text("Opens your browser to approve this Mac. Dropped files stream straight into your Inbox with a revocable Keychain token.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(.white.opacity(0.04))
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.06), lineWidth: 1))
                    )
            }

            Divider().opacity(0.14)

            HStack {
                Spacer()
                Button("Use custom webhook & signing key →") {
                    controller.handshakeStatus = nil
                    controller.signInError = nil
                    prefs.authMode = .customWebhook
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            }
        }
    }

    private var customWebhookPane: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Button("← Sign in with Laravel OS instead") {
                    controller.handshakeStatus = nil
                    controller.signInError = nil
                    prefs.authMode = .laravelOS
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Color.accentColor)
                Spacer()
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Endpoint URL")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("HTTPS or localhost")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                TextField("http://127.0.0.1:8787/drops", text: $prefs.endpointURL)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(.black.opacity(0.32))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .strokeBorder(.white.opacity(0.12), lineWidth: 1)
                            )
                    )
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Signing Key")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("Keychain · HMAC-SHA256")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                HStack(spacing: 6) {
                    Group {
                        if controller.showKey {
                            TextField("Optional shared secret", text: $prefs.signingKey)
                        } else {
                            SecureField("Optional shared secret", text: $prefs.signingKey)
                        }
                    }
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))

                    Button(controller.showKey ? "Hide" : "Show") {
                        controller.showKey.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 5).fill(.white.opacity(0.08)))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(.black.opacity(0.32))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .strokeBorder(.white.opacity(0.12), lineWidth: 1)
                        )
                )
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Default Route")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("X-Drop-Route")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                HStack(spacing: 6) {
                    ForEach(DropRoute.allCases) { r in
                        Button(r.label) {
                            prefs.route = r
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(prefs.route == r ? Color.accentColor.opacity(0.24) : .white.opacity(0.05))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .strokeBorder(
                                            prefs.route == r ? Color.accentColor.opacity(0.55) : .white.opacity(0.08),
                                            lineWidth: 1
                                        )
                                )
                        )
                        .foregroundStyle(prefs.route == r ? .primary : .secondary)
                    }
                }
            }

            HStack {
                Button {
                    controller.runHandshake()
                } label: {
                    HStack(spacing: 6) {
                        if controller.testingHandshake {
                            ProgressView().controlSize(.small)
                        }
                        Text(controller.testingHandshake ? "Testing…" : "Test Handshake")
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(.white.opacity(0.09))
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.14), lineWidth: 1))
                    )
                }
                .buttonStyle(.plain)
                .disabled(controller.testingHandshake)

                Spacer()

                if let res = controller.handshakeStatus {
                    Text(res.message)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(res.ok ? Color.green : Color.red)
                        .lineLimit(1)
                }
            }
        }
    }

    // MARK: - Recent Drops Pane

    private var recentDropsPane: some View {
        VStack(alignment: .leading, spacing: 7) {
            if prefs.recentDrops.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.dotted")
                        .font(.system(size: 24))
                        .foregroundStyle(.tertiary)
                    Text("No drops yet")
                        .font(.system(size: 12.5, weight: .medium))
                    Text("Drag any file, folder, or image onto Mercury Well in the corner of your desktop.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else {
                ForEach(prefs.recentDrops) { drop in
                    HStack(spacing: 9) {
                        Text(drop.fileExtension.uppercased().prefix(4))
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 4.5).fill(badgeColor(for: drop.fileExtension)))

                        VStack(alignment: .leading, spacing: 2) {
                            Text(drop.filename)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                            HStack(spacing: 5) {
                                Text(drop.formattedSize)
                                Text("·")
                                Text(drop.timestamp, style: .relative)
                                if let detail = drop.statusDetail, drop.status == .failed {
                                    Text("·")
                                    Text(detail).foregroundStyle(.red)
                                }
                            }
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        }

                        Spacer()

                        if drop.status == .failed, drop.sourcePath != nil {
                            Button("Retry") {
                                controller.onRetryDrop?(drop)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5, weight: .medium))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 5).fill(.red.opacity(0.22)))
                            .foregroundStyle(.red)
                        } else if drop.status == .uploading {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(.green.opacity(0.88))
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(.white.opacity(0.045))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.06), lineWidth: 1))
                    )
                }

                HStack {
                    Spacer()
                    Button("Clear History") {
                        prefs.recentDrops.removeAll()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            }
        }
    }

    // MARK: - Appearance & Backdrop Pane

    private var appearancePane: some View {
        VStack(alignment: .leading, spacing: 13) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Backdrop Capture")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(backdrop.status.label)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(backdrop.status == .permissionNeeded ? .orange : .green)
                }

                Picker("", selection: $prefs.backdropMode) {
                    ForEach(BackdropMode.allCases) { m in
                        Text(m.title).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: prefs.backdropMode) { _, _ in
                    controller.onBackdropModeChanged?()
                }

                Text(prefs.backdropMode.subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    if !backdrop.hasPermission && prefs.backdropMode != .directWallpaper {
                        Button("Grant Screen Recording") {
                            backdrop.requestPermissionAndOpenSettings()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.22)))
                        .foregroundStyle(.orange)
                    }

                    Button("Refresh Backdrop") {
                        controller.onRefreshBackdrop?()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(.white.opacity(0.08)))
                }
            }

            Divider().opacity(0.14)

            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Corner")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)

                    VStack(spacing: 4) {
                        HStack(spacing: 4) {
                            cornerButton(.topLeft)
                            cornerButton(.topRight)
                        }
                        HStack(spacing: 4) {
                            cornerButton(.bottomLeft)
                            cornerButton(.bottomRight)
                        }
                    }
                    .padding(5)
                    .background(RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.06)))
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Window Layer")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)

                    Picker("", selection: $prefs.windowLayer) {
                        ForEach(WindowLayerMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .onChange(of: prefs.windowLayer) { _, _ in
                        controller.onWindowLayerChanged?()
                    }

                    Text(prefs.windowLayer.subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider().opacity(0.14)

            VStack(spacing: 9) {
                sliderRow(title: "Size", value: $prefs.widgetSize, range: 96...220, step: 4, format: "\(Int(prefs.widgetSize)) pt") {
                    controller.onLayoutChanged?()
                }
                sliderRow(title: "Corner Inset", value: $prefs.cornerInset, range: 0...56, step: 4, format: "\(Int(prefs.cornerInset)) pt") {
                    prefs.clearCustomOrigin()
                    controller.onLayoutChanged?()
                }
                sliderRow(title: "Concave Pull", value: $prefs.gravity, range: 0.4...1.8, step: 0.05, format: String(format: "%.2f×", prefs.gravity)) {
                    controller.onLayoutChanged?()
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Toggle("Show Menu Bar Icon", isOn: $prefs.showMenuBarIcon)
                    .font(.system(size: 11.5))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .onChange(of: prefs.showMenuBarIcon) { _, _ in
                        controller.onMenuBarVisibilityChanged?()
                    }

                Toggle("Launch at Login", isOn: Binding(
                    get: { controller.launchAtLogin },
                    set: { controller.setLaunchAtLogin($0) }
                ))
                .font(.system(size: 11.5))
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            Divider().opacity(0.14)

            updatesSection
        }
    }

    private var updatesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Updates")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                Text("v\(controller.currentVersion)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)

                if let info = controller.updateInfo, info.error == nil {
                    Text(info.available ? "v\(info.newVersion ?? "") ready" : "Up to date")
                        .font(.system(size: 9.5, weight: .medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule().fill(info.available ? Color.blue.opacity(0.22) : Color.white.opacity(0.08))
                        )
                        .foregroundStyle(info.available ? Color(red: 0.68, green: 0.84, blue: 1.0) : .secondary)
                }

                Spacer()

                Button {
                    controller.checkForUpdates()
                } label: {
                    Text(controller.checkingForUpdates ? "Checking…" : "Check")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .disabled(controller.checkingForUpdates || controller.installingUpdate)
            }

            if let error = controller.updateInfo?.error {
                Text(error)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let info = controller.updateInfo, info.available, let newVer = info.newVersion {
                if let notes = info.releaseNotes, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ScrollView {
                        Text(notes)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 84)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.22)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.08), lineWidth: 1))
                }

                if controller.installingUpdate {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(
                                controller.updateProgress.map { "Downloading… \(Int(round($0.percent)))%" }
                                    ?? "Preparing update…"
                            )
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            Spacer()
                            if let p = controller.updateProgress, let total = p.total, total > 0 {
                                Text(String(format: "%.1f / %.1f MB", Double(p.downloaded) / 1_048_576, Double(total) / 1_048_576))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        ProgressView(value: max(0.04, (controller.updateProgress?.percent ?? 0) / 100.0))
                            .controlSize(.small)
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        controller.installAvailableUpdate()
                    } label: {
                        Text(controller.installingUpdate ? "Installing…" : "Install v\(newVer) & Relaunch")
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.blue.opacity(0.32)))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.blue.opacity(0.5), lineWidth: 1))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.installingUpdate)

                    if info.dmgURL != nil {
                        Button("Download DMG") {
                            controller.openUpdateDMG()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6).fill(.white.opacity(0.08)))
                        .disabled(controller.installingUpdate)
                    }
                }

                if let installErr = controller.updateInstallError {
                    Text(installErr)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func cornerButton(_ corner: DropCorner) -> some View {
        let active = prefs.corner == corner && prefs.customOriginX == nil
        return Button {
            prefs.corner = corner
            prefs.clearCustomOrigin()
            controller.onLayoutChanged?()
        } label: {
            RoundedRectangle(cornerRadius: 4)
                .fill(active ? Color.white : Color.white.opacity(0.18))
                .frame(width: 22, height: 16)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(corner.label)
    }

    private func sliderRow(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        format: String,
        onChange: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 3) {
            HStack {
                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(format)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.primary)
            }
            Slider(value: value, in: range, step: step)
                .controlSize(.small)
                .onChange(of: value.wrappedValue) { _, _ in onChange() }
        }
    }

    private var footer: some View {
        HStack {
            Text("Drag well to move · ⌥ free-place")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            Spacer()
            Button("Quit") {
                controller.onQuit?()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private func badgeColor(for ext: String) -> Color {
        switch ext.lowercased() {
        case "pdf": return Color(red: 0.84, green: 0.27, blue: 0.27)
        case "png", "jpg", "jpeg", "heic", "webp": return Color(red: 0.24, green: 0.48, blue: 0.88)
        case "csv", "xlsx", "numbers": return Color(red: 0.14, green: 0.58, blue: 0.41)
        case "mov", "mp4", "m4a": return Color(red: 0.49, green: 0.34, blue: 0.85)
        case "zip", "gz", "tar": return Color(red: 0.72, green: 0.50, blue: 0.20)
        default: return Color(red: 0.38, green: 0.42, blue: 0.52)
        }
    }
}
