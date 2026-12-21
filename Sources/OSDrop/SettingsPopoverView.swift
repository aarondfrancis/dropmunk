import AppKit
import ServiceManagement
import SwiftUI
import OSDropCore

// MARK: - Design Tokens

private enum PopoverTheme {
    static let width: CGFloat = 356
    static let height: CGFloat = 544
    static let horizontalInset: CGFloat = 14

    static let surface = Color(red: 30 / 255, green: 30 / 255, blue: 32 / 255)
    static let heroSurface = Color(red: 21 / 255, green: 21 / 255, blue: 23 / 255)
    static let cardFill = Color.white.opacity(0.05)
    static let cardBorder = Color.white.opacity(0.08)
    static let hairline = Color.white.opacity(0.10)
    static let footerDivider = Color.white.opacity(0.08)

    static let textPrimary = Color.white.opacity(0.92)
    static let textRow = Color.white.opacity(0.88)
    static let textSecondary = Color.white.opacity(0.50)
    static let textValue = Color.white.opacity(0.60)
    static let textSubtle = Color.white.opacity(0.45)
    static let textFooter = Color.white.opacity(0.40)

    static let accentBlue = Color(red: 10 / 255, green: 132 / 255, blue: 255 / 255)
    static let linkBlue = Color(red: 64 / 255, green: 156 / 255, blue: 255 / 255)
    static let guideAmber = Color(red: 240 / 255, green: 176 / 255, blue: 58 / 255)
}

// MARK: - Controller

@MainActor
final class SettingsController: ObservableObject {
    let preferences: DropPreferences
    private let uploader: DropUploader
    private let oauthClient: OAuthClient
    private let updater: AppUpdater

    @Published var selectedTab: Tab = .destination
    @Published var showKey: Bool = false
    @Published var signingKeyDraft: String = ""
    @Published var handshakeStatus: HandshakeResult?
    @Published var testingHandshake: Bool = false
    @Published var signingIn: Bool = false
    @Published var signInError: String?
    @Published private(set) var sessionIssue: SessionIssue?
    @Published var retryConfirmation: LegacyRetryConfirmation?
    @Published var launchAtLogin: Bool = false
    @Published var launchAtLoginNotice: String?
    @Published var updateInfo: UpdateInfo?
    @Published var checkingForUpdates: Bool = false
    @Published var installingUpdate: Bool = false
    @Published var installingVersion: String?
    let updateProgress = UpdateProgressModel()
    @Published var updateInstallError: String?

    private var accountGeneration: UInt64 = 0
    private var signInTask: Task<Void, Never>?
    private var handshakeTask: Task<Void, Never>?
    private var updateCheckTask: Task<Void, Never>?
    private var installTask: Task<Void, Never>?
    private var pendingQuitReply: ((Bool) -> Void)?
    private var backgroundUpdateTask: Task<Void, Never>?

    var currentVersion: String { AppUpdater.bundleShortVersion() }

    var onLayoutChanged: (() -> Void)?
    var onRendererSettingsChanged: (() -> Void)?
    var onCornerChanged: (() -> Void)?
    var onBackdropModeChanged: (() -> Void)?
    var onWindowLayerChanged: (() -> Void)?
    var onMenuBarVisibilityChanged: (() -> Void)?
    var onRefreshBackdrop: (() -> Void)?
    var onRetryDrop: ((DropRecord, LegacyRetryConfirmation?) -> Void)?
    var hasActiveUploads: (() -> Bool)?
    var currentUpload: (() -> Task<Void, Never>?)?
    var onQuit: (() -> Void)?

    enum SessionIssue: String {
        case expired = "Your session expired or was revoked."
        case profile = "OS Drop needs permission to read your profile."
        case inbox = "The server denied access to your Inbox."
    }

    enum Tab: String, CaseIterable, Identifiable {
        case destination = "Destination"
        case recent = "Drops"
        case appearance = "Appearance"
        case updates = "Updates"

        var id: String { rawValue }
    }

    init(
        preferences: DropPreferences,
        uploader: DropUploader,
        oauthClient: OAuthClient = OAuthClient(),
        updater: AppUpdater = AppUpdater()
    ) {
        self.preferences = preferences
        self.uploader = uploader
        self.oauthClient = oauthClient
        self.updater = updater
        self.signingKeyDraft = preferences.signingKey
        refreshSystemStatuses()
    }

    deinit {
        signInTask?.cancel()
        handshakeTask?.cancel()
        updateCheckTask?.cancel()
        backgroundUpdateTask?.cancel()
        installTask?.cancel()
    }

    func stopBackgroundTasks() {
        invalidateAccountOperations()
        updateCheckTask?.cancel()
        backgroundUpdateTask?.cancel()
        updateCheckTask = nil
        checkingForUpdates = false
        backgroundUpdateTask = nil
        installTask?.cancel()
        installTask = nil
    }

    func refreshSystemStatuses() {
        let status = SMAppService.mainApp.status
        launchAtLogin = (status == .enabled)
        launchAtLoginNotice = status == .requiresApproval
            ? "Approve OS Drop in System Settings → General → Login Items."
            : nil
    }

    func invalidateAccountOperations() {
        accountGeneration &+= 1
        signInTask?.cancel()
        signInTask = nil
        handshakeTask?.cancel()
        handshakeTask = nil
        signingIn = false
        testingHandshake = false
        handshakeStatus = nil
        signInError = nil
    }

    func switchAuthMode(to mode: AuthMode) {
        guard preferences.authMode != mode else { return }
        if preferences.authMode == .customWebhook {
            commitSigningKeyDraft()
            showKey = false
        }
        invalidateAccountOperations()
        preferences.authMode = mode
        if mode == .customWebhook {
            if preferences.lastKeychainError == nil { signingKeyDraft = preferences.signingKey }
        }
    }

    @discardableResult
    func commitSigningKeyDraft() -> Bool {
        guard signingKeyDraft != preferences.signingKey else { return preferences.signingKeyAvailable }
        return preferences.updateSigningKey(signingKeyDraft)
    }

    func startBackgroundUpdateChecks() {
        guard AppUpdater.shouldRunBackgroundChecks() else { return }
        backgroundUpdateTask?.cancel()
        backgroundUpdateTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(AppUpdater.initialCheckDelaySeconds))
            while !Task.isCancelled, self != nil {
                self?.checkForUpdates(automatic: true)
                try? await Task.sleep(for: .seconds(AppUpdater.checkIntervalSeconds))
            }
        }
    }

    func checkForUpdates(automatic: Bool = false) {
        guard !checkingForUpdates, !installingUpdate else { return }
        checkingForUpdates = true
        if !automatic { updateInstallError = nil }
        updateCheckTask = Task { [weak self, updater] in
            let info = await updater.checkNow()
            guard let self, !Task.isCancelled else { return }
            self.updateInfo = info
            self.checkingForUpdates = false
            self.updateCheckTask = nil
        }
    }

    /// Downloading can be cancelled promptly. Once verification starts, keep
    /// the process alive until the exchange has either committed or rolled back.
    func deferQuitDuringInstall(reply: @escaping (Bool) -> Void) -> Bool {
        guard installingUpdate, let installTask else { return false }
        pendingQuitReply = reply
        if (updateProgress.value?.percent ?? 0) < 100 { installTask.cancel() }
        return true
    }

    func installAvailableUpdate() {
        guard !checkingForUpdates, !installingUpdate, let targetVersion = updateInfo?.newVersion else { return }
        if hasActiveUploads?() == true {
            updateInstallError = "Wait for active drops to finish before installing v\(targetVersion)."
            return
        }
        installingUpdate = true
        installingVersion = targetVersion
        updateProgress.value = nil
        updateInstallError = nil

        installTask = Task { [weak self, updater] in
            do {
                _ = try await updater.downloadAndInstall(
                    expectedVersion: targetVersion,
                    launch: { try await UpdateRelaunch().launch($0) }
                ) { @MainActor [weak self] progress in
                    guard let self, self.installingVersion == targetVersion else { return }
                    self.updateProgress.value = progress
                }
                self?.installTask = nil
                self?.installingUpdate = false
                if let reply = self?.pendingQuitReply {
                    self?.pendingQuitReply = nil
                    reply(true)
                } else {
                    NSApp.terminate(nil)
                }
            } catch {
                guard let self else { return }
                self.installTask = nil
                self.installingUpdate = false
                self.installingVersion = nil
                self.updateProgress.value = nil
                self.updateInstallError = Task.isCancelled ? nil : error.localizedDescription
                let reply = self.pendingQuitReply
                self.pendingQuitReply = nil
                // On installation failure leave the recovery message visible.
                reply?(Task.isCancelled)
            }
        }
    }

    func openUpdateDMG() {
        guard let raw = updateInfo?.dmgURL, let url = URL(string: raw) else { return }
        NSWorkspace.shared.open(url)
    }

    func startOAuthSignIn(
        openBrowser: @escaping @Sendable (URL) async -> Bool = { url in
            await MainActor.run { NSWorkspace.shared.open(url) }
        }
    ) {
        guard preferences.authMode == .laravelOS, !signingIn else { return }
        let rawURL = preferences.osBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawURL.isEmpty else {
            signInError = "Enter your Laravel OS server URL first."
            return
        }

        invalidateAccountOperations()
        let gen = accountGeneration
        signingIn = true

        let macName = Host.current().localizedName ?? "Mac"
        let clientName = "OS Drop (\(macName))"

        signInTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.oauthClient.signIn(
                    rawBaseURL: rawURL,
                    clientName: clientName,
                    openBrowser: openBrowser
                )
                let revokeAbandoned = {
                    let client = self.oauthClient
                    let baseURL = OAuthClient.normalizeBaseURL(result.baseURL)
                    let clientID = result.clientID.isEmpty ? nil : result.clientID
                    Task {
                        _ = await client.revokeDetached(
                            revocationEndpoint: result.revocationEndpoint,
                            token: result.accessToken,
                            baseURL: baseURL,
                            clientID: clientID
                        )
                    }
                }
                if Task.isCancelled || gen != self.accountGeneration {
                    revokeAbandoned()
                    return
                }
                let previousToken = self.preferences.oauthAccessToken
                let previousEndpoint = self.preferences.oauthRevocationEndpoint
                let previousClient = self.preferences.oauthClientID
                guard self.preferences.applyOAuthSignIn(result) else {
                    self.signingIn = false
                    self.signInError = self.preferences.lastKeychainError ?? "Could not save session token to Keychain."
                    revokeAbandoned()
                    return
                }
                // Retire the previous token only after the replacement is safely stored.
                if !previousToken.isEmpty, previousToken != result.accessToken {
                    let upload = self.currentUpload?()
                    Task { [oauthClient] in
                        // The server can recheck authorization when committing an in-flight file.
                        await upload?.value
                        await oauthClient.revoke(
                            revocationEndpoint: previousEndpoint, token: previousToken,
                            baseURL: OAuthClient.normalizeBaseURL(rawURL),
                            clientID: previousClient.isEmpty ? nil : previousClient
                        )
                    }
                }
                self.signingIn = false
                self.sessionIssue = nil
                self.signInError = nil
                self.handshakeStatus = HandshakeResult(
                    ok: true,
                    statusCode: 200,
                    latencyMs: 0,
                    message: "Connected"
                )
            } catch is CancellationError {
                if gen == self.accountGeneration {
                    self.signingIn = false
                }
            } catch OAuthClientError.cancelled {
                if gen == self.accountGeneration {
                    self.signingIn = false
                }
            } catch {
                guard gen == self.accountGeneration else { return }
                self.signingIn = false
                self.signInError = error.localizedDescription
            }
        }
    }

    func cancelOAuthSignIn() {
        invalidateAccountOperations()
    }

    func signOut() {
        let token = preferences.oauthAccessToken
        let revokeURL = preferences.oauthRevocationEndpoint
        let clientID = preferences.oauthClientID.isEmpty ? nil : preferences.oauthClientID
        let baseURL = OAuthClient.normalizeBaseURL(preferences.osBaseURL)
        invalidateAccountOperations()
        let gen = accountGeneration
        sessionIssue = nil
        let clearedLocally = preferences.clearOAuthSession()
        if !clearedLocally {
            signInError = "Signed out locally. Keychain could not remove the saved token. " + (preferences.lastKeychainError ?? "")
        }
        Task { [weak self] in
            guard let self else { return }
            let revokedRemotely = await self.oauthClient.revoke(
                revocationEndpoint: revokeURL,
                token: token,
                baseURL: baseURL,
                clientID: clientID
            )
            guard !revokedRemotely, gen == self.accountGeneration else { return }
            if self.signInError == nil {
                self.signInError = "Signed out locally, but Laravel OS could not confirm remote token revocation."
            }
        }
    }

    func requestRetry(_ record: DropRecord, confirming confirmation: LegacyRetryConfirmation? = nil) {
        if record.authMode == .laravelOS, preferences.authMode == .laravelOS,
           signingIn || sessionIssue != nil || !preferences.isSignedInToOS {
            selectedTab = .destination
        } else if confirmation == nil, let pending = preferences.legacyRetryConfirmation(for: record) {
            retryConfirmation = pending
        } else {
            onRetryDrop?(record, confirmation)
        }
    }

    func reportRejectedUpload(_ error: DropUploadError, job: QueuedDropJob) {
        guard job.authMode == .laravelOS, preferences.canStart(job) else { return }
        switch error {
        case .unauthorized(isOAuth: true): sessionIssue = .expired
        case .insufficientScope: sessionIssue = .inbox
        default: return
        }
        signInError = nil
        handshakeStatus = nil
    }

    func runHandshake() {
        guard !signingIn else { return }
        if preferences.authMode == .customWebhook, !commitSigningKeyDraft() { return }
        handshakeTask?.cancel()
        accountGeneration &+= 1
        let gen = accountGeneration
        testingHandshake = true
        handshakeStatus = nil
        signInError = nil

        switch preferences.authMode {
        case .laravelOS:
            let endpoint = preferences.discoveredDropsEndpoint
            let token = preferences.oauthAccessToken
            let base = preferences.osBaseURL
            handshakeTask = Task { [weak self] in
                guard let self else { return }
                guard let baseURL = OAuthClient.normalizeBaseURL(base) else {
                    self.testingHandshake = false
                    self.signInError = OAuthClientError.invalidURL.localizedDescription
                    self.handshakeStatus = HandshakeResult(ok: false, statusCode: 0, latencyMs: 0, message: "Invalid URL")
                    return
                }
                let res = await self.uploader.testHandshake(endpointRaw: endpoint, auth: .bearer(token))
                guard !Task.isCancelled, gen == self.accountGeneration else { return }

                defer {
                    if gen == self.accountGeneration { self.testingHandshake = false }
                }
                guard res.ok else {
                    switch res.statusCode {
                    case 401: self.sessionIssue = .expired
                    case 403: self.sessionIssue = .inbox
                    default:
                        if self.sessionIssue != nil {
                            self.signInError = "Could not verify your connection. Please try again."
                        } else {
                            self.handshakeStatus = res
                        }
                    }
                    return
                }
                do {
                    let snap = try await self.oauthClient.fetchAccount(
                        meEndpoint: baseURL.appendingPathComponent("api/me").absoluteString,
                        token: token,
                        baseURL: baseURL
                    )
                    guard !Task.isCancelled, gen == self.accountGeneration else { return }
                    self.preferences.applyAccountSnapshot(snap)
                    self.sessionIssue = nil
                    self.handshakeStatus = res
                } catch {
                    guard !Task.isCancelled, gen == self.accountGeneration else { return }
                    switch error {
                    case OAuthClientError.unauthorized: self.sessionIssue = .expired
                    case OAuthClientError.missingProfilePermission: self.sessionIssue = .profile
                    case OAuthClientError.missingDropPermission: self.sessionIssue = .inbox
                    default: self.signInError = "Could not verify your Laravel OS profile."
                    }
                }
            }
        case .customWebhook:
            let endpoint = preferences.endpointURL
            let key = preferences.signingKey
            handshakeTask = Task { [weak self] in
                guard let self else { return }
                let res = await self.uploader.testHandshake(endpointRaw: endpoint, auth: .hmacSecret(key))
                guard !Task.isCancelled, gen == self.accountGeneration else { return }
                self.testingHandshake = false
                self.handshakeStatus = res
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginNotice = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshSystemStatuses()
        } catch {
            refreshSystemStatuses()
            launchAtLoginNotice = "Could not update Login Items: \(error.localizedDescription)"
        }
    }
}

// MARK: - Main Popover Shell

struct SettingsPopoverView: View {
    @ObservedObject var controller: SettingsController
    @ObservedObject var prefs: DropPreferences
    @ObservedObject var backdrop: BackdropCaptureService
    private let well: DisplayWell

    @FocusState private var isURLFieldFocused: Bool
    @FocusState private var isSigningKeyFocused: Bool
    @State private var confirmClearSavedImages = false
    @State private var confirmHistoryRecovery = false

    private static let isoFractionalFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoBasicFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let mediumDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .none
        return df
    }()

    init(controller: SettingsController, well: DisplayWell) {
        self.controller = controller
        self.prefs = controller.preferences
        self.well = well
        self.backdrop = well.backdrop
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            tabBar
            if let error = prefs.historyError {
                HStack {
                    Text(error).font(.caption).foregroundStyle(.red).lineLimit(3).help(error)
                    if prefs.historyLoadFailed {
                        Button("Recover…") { confirmHistoryRecovery = true }
                            .alert("Recover drop history?", isPresented: $confirmHistoryRecovery) {
                                Button("Cancel", role: .cancel) {}
                                Button("Recover") {
                                    if let backup = prefs.recoverHistory() {
                                        NSWorkspace.shared.activateFileViewerSelecting([backup])
                                    }
                                }
                            } message: {
                                Text("OS Drop will try reading the history again. If it is damaged, OS Drop will save a backup and start a new history. Saved images will be kept.")
                            }
                    }
                }
                .padding(.horizontal, PopoverTheme.horizontalInset)
            }

            Group {
                switch controller.selectedTab {
                case .destination:
                    destinationPane
                case .recent:
                    recentDropsPane
                        .alert(item: $controller.retryConfirmation) { confirmation in
                            Alert(
                                title: Text("Send “\(confirmation.record.filename)” to the Inbox?"),
                                message: Text("OS Drop didn’t save the original account for this file. Confirm the destination before sending.\n\n\(confirmation.email)\n\(confirmation.workspace) · \(confirmation.server)"),
                                primaryButton: .default(Text("Send to Inbox")) {
                                    controller.requestRetry(confirmation.record, confirming: confirmation)
                                },
                                secondaryButton: .cancel()
                            )
                        }
                case .appearance:
                    appearancePane
                case .updates:
                    updatesPane
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            footer
        }
        .frame(width: PopoverTheme.width, height: PopoverTheme.height)
        .background(PopoverTheme.surface)
        .preferredColorScheme(.dark)
    }

    // MARK: - Header & Segmented Tabs

    private var header: some View {
        let needsSignIn = prefs.authMode == .laravelOS && controller.sessionIssue != nil
        return HStack(spacing: 8) {
            ZStack {
                Circle()
                    .strokeBorder(Color.white.opacity(0.55), lineWidth: 1.5)
                    .frame(width: 18, height: 18)
                Circle()
                    .fill(Color(red: 12 / 255, green: 12 / 255, blue: 13 / 255))
                    .frame(width: 11, height: 11)
            }

            Text("OS Drop")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.90))

            Spacer()

            HStack(spacing: 6) {
                Circle()
                    .fill(needsSignIn ? PopoverTheme.guideAmber : (prefs.isConfigured ? Color.green : Color.white.opacity(0.28)))
                    .frame(width: 6, height: 6)
                Text(needsSignIn ? "Sign-in required" : (prefs.isConfigured ? prefs.endpointHostLabel : "Not connected"))
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(PopoverTheme.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, PopoverTheme.horizontalInset)
        .frame(height: 44)
    }

    private var tabBar: some View {
        MacSegmentedControl(
            items: SettingsController.Tab.allCases,
            selection: $controller.selectedTab,
            style: .topBar
        ) { tab in
            HStack(spacing: 4) {
                Text(tab.rawValue)
                if tab == .recent && !prefs.recentDrops.isEmpty {
                    Text("\(prefs.recentDrops.count)")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.white.opacity(0.14)))
                } else if tab == .updates && controller.updateInfo?.available == true {
                    Circle()
                        .fill(PopoverTheme.accentBlue)
                        .frame(width: 5, height: 5)
                }
            }
        }
        .padding(.horizontal, PopoverTheme.horizontalInset)
        .padding(.bottom, 14)
    }

    // MARK: - Destination Pane

    private var destinationPane: some View {
        ScrollView(.vertical, showsIndicators: false) {
            Group {
                if prefs.authMode == .laravelOS {
                    laravelOSPane
                } else {
                    customWebhookPane
                }
            }
            .padding(.horizontal, PopoverTheme.horizontalInset)
            .padding(.bottom, 12)
            .frame(width: PopoverTheme.width, alignment: .leading)
        }
    }

    private var laravelOSPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            if prefs.isSignedInToOS {
                connectedLaravelOSView
            } else {
                Text("Connect to Laravel OS")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(PopoverTheme.textPrimary)

                Text("Files you drop go straight to your Inbox.")
                    .font(.system(size: 12))
                    .foregroundStyle(PopoverTheme.textSecondary)
                    .padding(.top, 4)

                Text("Server URL")
                    .font(.system(size: 11))
                    .foregroundStyle(PopoverTheme.textSecondary)
                    .padding(.top, 20)
                    .padding(.bottom, 5)

                let focused = isURLFieldFocused
                ZStack(alignment: .leading) {
                    if prefs.osBaseURL.isEmpty {
                        Text(verbatim: "https://os.yourdomain.com")
                            .font(.system(size: 13))
                            .foregroundStyle(Color.white.opacity(0.28))
                            .allowsHitTesting(false)
                    }
                    TextField("", text: $prefs.osBaseURL)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .foregroundStyle(Color.white.opacity(0.90))
                        .focused($isURLFieldFocused)
                        .onChange(of: prefs.osBaseURL) { _, _ in
                            if controller.signingIn || controller.testingHandshake || controller.handshakeStatus != nil {
                                controller.invalidateAccountOperations()
                            }
                        }
                        .onSubmit {
                            if !controller.signingIn {
                                controller.startOAuthSignIn()
                            }
                        }
                }
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color.white.opacity(0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6.5)
                        .stroke(PopoverTheme.accentBlue.opacity(focused ? 0.45 : 0), lineWidth: 3)
                        .padding(-1.5)
                )
                .onAppear {
                    if !prefs.isSignedInToOS && prefs.authMode == .laravelOS {
                        isURLFieldFocused = true
                    }
                }

                Group {
                    if controller.signingIn { approvalRow }
                    else { signInButton("Sign In…") }
                }
                .padding(.top, 14)

                if let err = controller.signInError ?? prefs.lastKeychainError {
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 10)
                }

                HStack {
                    Spacer()
                    Button("Use a Custom Webhook…") {
                        controller.switchAuthMode(to: .customWebhook)
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .font(.system(size: 12))
                    .foregroundStyle(PopoverTheme.linkBlue)
                    Spacer()
                }
                .padding(.top, 12)
            }
        }
    }

    private var approvalRow: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Approve in your browser…")
                .font(.system(size: 12))
                .foregroundStyle(PopoverTheme.textSecondary)
            Spacer()
            Button("Cancel") {
                controller.cancelOAuthSignIn()
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(PopoverTheme.linkBlue)
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(PopoverTheme.cardFill)
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(PopoverTheme.cardBorder, lineWidth: 0.5)
                )
        )
    }

    private func signInButton(_ title: String) -> some View {
        Button {
            controller.startOAuthSignIn()
        } label: {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(PopoverTheme.accentBlue)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(
                                    LinearGradient(
                                        colors: [.white.opacity(0.12), .clear],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                        )
                )
                .shadow(color: .black.opacity(0.30), radius: 1, x: 0, y: 0.5)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }

    private var connectedLaravelOSView: some View {
        VStack(alignment: .leading, spacing: 12) {
            MacGroupedCard {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 8) {
                        Circle()
                            .fill(controller.sessionIssue == nil ? Color.green : PopoverTheme.guideAmber)
                            .frame(width: 7, height: 7)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(prefs.workspaceName.isEmpty ? "Laravel OS" : prefs.workspaceName)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(PopoverTheme.textPrimary)
                            Text(prefs.accountEmail.isEmpty ? prefs.osBaseURL : prefs.accountEmail)
                                .font(.system(size: 11))
                                .foregroundStyle(PopoverTheme.textSecondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button("Sign Out") {
                            controller.signOut()
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.80))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 5)
                                .fill(Color.white.opacity(0.10))
                        )
                    }
                    .padding(10)

                    Rectangle()
                        .fill(PopoverTheme.hairline)
                        .frame(height: 0.5)
                        .padding(.horizontal, 10)

                    HStack {
                        Text("Server")
                            .font(.system(size: 12))
                            .foregroundStyle(PopoverTheme.textSecondary)
                        Spacer()
                        Text(prefs.osBaseURL)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(PopoverTheme.textValue)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    Rectangle()
                        .fill(PopoverTheme.hairline)
                        .frame(height: 0.5)
                        .padding(.horizontal, 10)

                    HStack {
                        Text("Destination")
                            .font(.system(size: 12))
                            .foregroundStyle(PopoverTheme.textSecondary)
                        Spacer()
                        Text("Inbox")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(PopoverTheme.textPrimary)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                }
            }

            if controller.signingIn {
                approvalRow
            } else {
                if let err = controller.signInError ?? prefs.lastKeychainError {
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let issue = controller.sessionIssue {
                    Text(issue.rawValue)
                        .font(.system(size: 12))
                        .foregroundStyle(PopoverTheme.guideAmber)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 10) {
                    if controller.sessionIssue != nil {
                        signInButton("Sign In Again…")
                    }
                    testConnectionButton
                    if controller.sessionIssue == nil {
                        Spacer()
                        if let res = controller.handshakeStatus {
                            Text(res.message)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(res.ok ? Color.green : Color.red)
                                .lineLimit(1)
                        }
                    }
                }
            }

            HStack {
                Spacer()
                Button("Use a Custom Webhook…") {
                    controller.switchAuthMode(to: .customWebhook)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .font(.system(size: 12))
                .foregroundStyle(PopoverTheme.linkBlue)
                Spacer()
            }
            .padding(.top, 4)
        }
    }

    private var testConnectionButton: some View {
        Button {
            controller.runHandshake()
        } label: {
            HStack(spacing: 6) {
                if controller.testingHandshake {
                    ProgressView().controlSize(.small)
                }
                Text(controller.testingHandshake ? "Checking…" : "Test Connection")
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(PopoverTheme.textPrimary)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.white.opacity(0.12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                    )
            )
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .disabled(controller.testingHandshake)
    }

    private var customWebhookPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("← Connect to Laravel OS") {
                    controller.switchAuthMode(to: .laravelOS)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .font(.system(size: 12))
                .foregroundStyle(PopoverTheme.linkBlue)
                Spacer()
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Endpoint URL")
                        .font(.system(size: 11))
                        .foregroundStyle(PopoverTheme.textSecondary)
                    Spacer()
                    Text("HTTPS or localhost")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(PopoverTheme.textFooter)
                }
                TextField("http://127.0.0.1:8787/drops", text: $prefs.endpointURL)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(PopoverTheme.textPrimary)
                    .onChange(of: prefs.endpointURL) { _, _ in
                        if controller.testingHandshake || controller.handshakeStatus != nil {
                            controller.invalidateAccountOperations()
                        }
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(Color.white.opacity(0.05))
                            .overlay(
                                RoundedRectangle(cornerRadius: 5)
                                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5)
                            )
                    )
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Signing Key")
                        .font(.system(size: 11))
                        .foregroundStyle(PopoverTheme.textSecondary)
                    Spacer()
                    Text("Keychain · HMAC-SHA256")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(PopoverTheme.textFooter)
                }
                HStack(spacing: 6) {
                    Group {
                        if controller.showKey {
                            TextField("Optional shared secret", text: $controller.signingKeyDraft)
                        } else {
                            SecureField("Optional shared secret", text: $controller.signingKeyDraft)
                        }
                    }
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(PopoverTheme.textPrimary)
                    .disabled(!prefs.signingKeyAvailable)
                    .focused($isSigningKeyFocused)
                    .onChange(of: controller.signingKeyDraft) { _, _ in
                        if controller.testingHandshake || controller.handshakeStatus != nil {
                            controller.invalidateAccountOperations()
                        }
                    }
                    .onSubmit {
                        controller.commitSigningKeyDraft()
                    }
                    .onChange(of: isSigningKeyFocused) { _, focused in
                        if !focused {
                            controller.commitSigningKeyDraft()
                        }
                    }

                    Button(controller.showKey ? "Hide" : "Show") {
                        controller.commitSigningKeyDraft()
                        controller.showKey.toggle()
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(PopoverTheme.linkBlue)
                }
                .padding(.horizontal, 7)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color.white.opacity(0.05))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5)
                                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5)
                        )
                )

                if !prefs.signingKeyAvailable {
                    Button("Retry Keychain access") {
                        prefs.reloadSigningKey()
                        if prefs.signingKeyAvailable { controller.signingKeyDraft = prefs.signingKey }
                    }
                }
                if let keychainErr = prefs.lastKeychainError {
                    Text(keychainErr)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .onDisappear {
                controller.commitSigningKeyDraft()
            }

            MacGroupedCard {
                HStack(spacing: 10) {
                    Text("Route")
                        .font(.system(size: 13))
                        .foregroundStyle(PopoverTheme.textRow)
                        .frame(width: 60, alignment: .leading)

                    MacSegmentedControl(
                        items: DropRoute.allCases,
                        selection: $prefs.route,
                        style: .control
                    ) { r in
                        Text(r.label)
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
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
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(PopoverTheme.textPrimary)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.white.opacity(0.12))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                            )
                    )
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .disabled(controller.testingHandshake)

                Spacer()

                if let res = controller.handshakeStatus {
                    Text(res.message)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(res.ok ? Color.green : Color.red)
                        .lineLimit(1)
                }
            }
        }
    }

    // MARK: - Drops Pane

    private var recentDropsPane: some View {
        Group {
            if prefs.recentDrops.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Spacer(minLength: 0)

                    DropsEmptyIllustration()

                    VStack(alignment: .leading, spacing: 3) {
                        Text("No drops yet")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(PopoverTheme.textPrimary)
                        Text("Drag any file, folder, or image onto OS Drop on your desktop. They'll show up here.")
                            .font(.system(size: 12))
                            .lineSpacing(2)
                            .foregroundStyle(PopoverTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 18)

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, PopoverTheme.horizontalInset)
                .padding(.bottom, 28)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 10) {
                        MacGroupedCard {
                            LazyVStack(spacing: 0) {
                                ForEach(prefs.recentDrops) { drop in
                                    if drop.id != prefs.recentDrops.first?.id {
                                        Rectangle()
                                            .fill(PopoverTheme.hairline)
                                            .frame(height: 0.5)
                                            .padding(.horizontal, 10)
                                    }
                                    dropRow(drop)
                                }
                            }
                        }

                        HStack {
                            Spacer()
                            Button("Clear History") {
                                if prefs.recentDrops.contains(where: { prefs.savedRetryImage(for: $0) != nil }) {
                                    confirmClearSavedImages = true
                                } else {
                                    prefs.clearHistory()
                                }
                            }
                            .alert("Clear history and saved images?", isPresented: $confirmClearSavedImages) {
                                Button("Cancel", role: .cancel) {}
                                Button("Clear History", role: .destructive) { prefs.clearHistory() }
                            } message: {
                                Text("This deletes the local copies of failed image drops. Active drops and original files are kept.")
                            }
                            .disabled(!prefs.recentDrops.contains { $0.status != .uploading })
                            .help("Clear completed and failed drops, including saved retry images")
                            .buttonStyle(.plain)
                            .focusEffectDisabled()
                            .font(.system(size: 11))
                            .foregroundStyle(PopoverTheme.textSecondary)
                        }
                    }
                    .padding(.horizontal, PopoverTheme.horizontalInset)
                    .padding(.bottom, 12)
                    .frame(width: PopoverTheme.width, alignment: .leading)
                }
            }
        }
    }

    private func dropRow(_ drop: DropRecord) -> some View {
        HStack(spacing: 9) {
            Text(drop.fileExtension.uppercased().prefix(4))
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 4.5).fill(badgeColor(for: drop.fileExtension)))

            VStack(alignment: .leading, spacing: 2) {
                Text(drop.filename)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(PopoverTheme.textPrimary)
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
                .font(.system(size: 10.5))
                .foregroundStyle(PopoverTheme.textSecondary)
                .lineLimit(1)
            }

            Spacer()

            if drop.status == .failed {
                if drop.sourcePath != nil {
                    Button("Retry") {
                        controller.requestRetry(drop)
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(PopoverTheme.linkBlue)
                    .disabled(controller.installingUpdate)
                    .help(drop.statusDetail ?? "Retry this drop")
                } else {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                        .help(drop.statusDetail ?? "Drop failed")
                }
            } else if drop.status == .uploading {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.green.opacity(0.85))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .contextMenu {
            if let image = prefs.savedRetryImage(for: drop) {
                Button("Show Saved Image in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([image])
                }
            }
        }
    }

    // MARK: - Appearance Pane

    private var appearancePane: some View {
        let position = prefs.position(displayID: well.displayID, screenFrame: well.screen.frame)
        return ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                AppearanceDesktopPreview(
                    corner: position.corner,
                    isCustomPosition: position.offset != nil,
                    widgetSize: prefs.widgetSize,
                    cornerInset: prefs.cornerInset
                ) { selectedCorner in
                    prefs.selectCorner(selectedCorner, displayID: well.displayID)
                    controller.onCornerChanged?()
                }

                MacGroupedCard {
                    VStack(spacing: 0) {
                        // Blend row (+ help text & inline Screen Recording grant prompt when needed)
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 10) {
                                Text("Blend")
                                    .font(.system(size: 13))
                                    .foregroundStyle(PopoverTheme.textRow)
                                    .frame(width: 86, alignment: .leading)

                                MacSegmentedControl(
                                    items: BackdropMode.allCases,
                                    selection: $prefs.backdropMode,
                                    style: .control
                                ) { mode in
                                    Text(mode.title)
                                }
                                .onChange(of: prefs.backdropMode) { _, _ in
                                    controller.onBackdropModeChanged?()
                                }
                            }
                            .frame(height: 22)

                            Text(prefs.backdropMode.subtitle)
                                .font(.system(size: 11))
                                .foregroundStyle(PopoverTheme.textSubtle)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.leading, 96)
                                .padding(.top, 4)

                            if !backdrop.hasPermission && prefs.backdropMode != .directWallpaper {
                                HStack(spacing: 6) {
                                    Text("Needs Screen Recording")
                                        .font(.system(size: 11))
                                        .foregroundStyle(PopoverTheme.guideAmber.opacity(0.85))
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Button("Grant…") {
                                        backdrop.requestPermissionAndOpenSettings()
                                    }
                                    .buttonStyle(.plain)
                                    .focusEffectDisabled()
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(PopoverTheme.accentBlue)
                                }
                                .padding(.leading, 96)
                                .padding(.top, 3)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)

                        rowDivider

                        // Float row (+ help text)
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 10) {
                                Text("Float")
                                    .font(.system(size: 13))
                                    .foregroundStyle(PopoverTheme.textRow)
                                    .frame(width: 86, alignment: .leading)

                                MacSegmentedControl(
                                    items: WindowLayerMode.allCases,
                                    selection: $prefs.windowLayer,
                                    style: .control
                                ) { mode in
                                    Text(mode.title)
                                }
                                .onChange(of: prefs.windowLayer) { _, _ in
                                    controller.onWindowLayerChanged?()
                                }
                            }
                            .frame(height: 22)

                            Text(prefs.windowLayer.subtitle)
                                .font(.system(size: 11))
                                .foregroundStyle(PopoverTheme.textSubtle)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.leading, 96)
                                .padding(.top, 4)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)

                        rowDivider

                        // Size slider row
                        sliderRow(
                            title: "Size",
                            value: $prefs.widgetSize,
                            range: 96...220,
                            step: 4,
                            formatted: "\(Int(prefs.widgetSize)) pt"
                        ) {
                            controller.onLayoutChanged?()
                        }

                        rowDivider

                        // Corner inset slider row
                        sliderRow(
                            title: "Corner inset",
                            value: $prefs.cornerInset,
                            range: 0...56,
                            step: 4,
                            formatted: "\(Int(prefs.cornerInset)) pt"
                        ) {
                            if position.offset != nil {
                                prefs.selectCorner(position.corner, displayID: well.displayID)
                            }
                            controller.onLayoutChanged?()
                        }

                        rowDivider

                        // Concave pull slider row
                        sliderRow(
                            title: "Concave pull",
                            value: $prefs.gravity,
                            range: 0.4...1.8,
                            step: 0.05,
                            formatted: String(format: "%.2f×", prefs.gravity)
                        ) {
                            controller.onRendererSettingsChanged?()
                        }
                    }
                }
                .padding(.top, 14)

                Text("Choose a corner for this display or drag its well.")
                    .font(.system(size: 11))
                    .foregroundStyle(PopoverTheme.textSecondary)
                    .padding(.top, 8)

                // System & Updates cards sit cleanly below the initial 510pt fold
                MacGroupedCard {
                    VStack(spacing: 0) {
                        HStack {
                            Text("Show Menu Bar Icon")
                                .font(.system(size: 13))
                                .foregroundStyle(PopoverTheme.textRow)
                            Spacer()
                            Toggle("", isOn: $prefs.showMenuBarIcon)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .onChange(of: prefs.showMenuBarIcon) { _, _ in
                                    controller.onMenuBarVisibilityChanged?()
                                }
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 32)

                        rowDivider

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Launch at Login")
                                    .font(.system(size: 13))
                                    .foregroundStyle(PopoverTheme.textRow)
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { controller.launchAtLogin },
                                    set: { controller.setLaunchAtLogin($0) }
                                ))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                            }
                            .frame(height: 24)

                            if let notice = controller.launchAtLoginNotice {
                                Button(notice) { SMAppService.openSystemSettingsLoginItems() }
                                    .buttonStyle(.plain)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(PopoverTheme.guideAmber.opacity(0.9))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)

                        rowDivider

                        HStack {
                            Text("Blend status")
                                .font(.system(size: 13))
                                .foregroundStyle(PopoverTheme.textRow)
                            Spacer()
                            Text(backdrop.status.label)
                                .font(.system(size: 11))
                                .foregroundStyle(PopoverTheme.textSecondary)
                            Button("Refresh") {
                                controller.onRefreshBackdrop?()
                            }
                            .buttonStyle(.plain)
                            .focusEffectDisabled()
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(PopoverTheme.accentBlue)
                            .padding(.leading, 6)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                    }
                }
                .padding(.top, 20)
                .padding(.bottom, 14)
            }
            .padding(.horizontal, PopoverTheme.horizontalInset)
            .frame(width: PopoverTheme.width, alignment: .leading)
        }
    }

    // MARK: - Updates Pane

    private var updatesPane: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                // Current version & update status card
                MacGroupedCard {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 10) {
                            ZStack {
                                Circle()
                                    .strokeBorder(Color.white.opacity(0.55), lineWidth: 1.75)
                                    .frame(width: 30, height: 30)
                                Circle()
                                    .fill(Color(red: 12 / 255, green: 12 / 255, blue: 13 / 255))
                                    .frame(width: 19, height: 19)
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text("OS Drop")
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(PopoverTheme.textPrimary)
                                    Text("v\(controller.currentVersion)")
                                        .font(.system(size: 11.5).monospacedDigit())
                                        .foregroundStyle(PopoverTheme.textSecondary)
                                }

                                updateStatusSubtitle
                            }

                            Spacer(minLength: 4)

                            Button {
                                controller.checkForUpdates()
                            } label: {
                                Text(controller.checkingForUpdates ? "Checking…" : "Check")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(PopoverTheme.textPrimary)
                                    .padding(.horizontal, 9)
                                    .frame(height: 22)
                                    .background(
                                        RoundedRectangle(cornerRadius: 5)
                                            .fill(Color.white.opacity(0.12))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 5)
                                                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                                            )
                                    )
                            }
                            .buttonStyle(.plain)
                            .focusEffectDisabled()
                            .disabled(controller.checkingForUpdates || controller.installingUpdate)
                        }
                        .padding(12)

                        let activeInstallVersion = controller.installingVersion
                            ?? ((controller.updateInfo?.available == true) ? controller.updateInfo?.newVersion : nil)
                        if activeInstallVersion != nil || controller.installingUpdate || controller.updateInstallError != nil {
                            let targetVer = activeInstallVersion ?? ""
                            rowDivider

                            VStack(alignment: .leading, spacing: 10) {
                                if controller.installingUpdate {
                                    UpdateProgressView(model: controller.updateProgress, version: targetVer)
                                }

                                if !targetVer.isEmpty {
                                    HStack(spacing: 10) {
                                        Button {
                                            controller.installAvailableUpdate()
                                        } label: {
                                            Text(controller.installingUpdate ? "Installing…" : "Install v\(targetVer) & Relaunch")
                                                .font(.system(size: 12.5, weight: .medium))
                                                .foregroundStyle(.white)
                                                .frame(maxWidth: .infinity)
                                                .frame(height: 26)
                                                .background(
                                                    RoundedRectangle(cornerRadius: 6)
                                                        .fill(PopoverTheme.accentBlue)
                                                        .overlay(
                                                            RoundedRectangle(cornerRadius: 6)
                                                                .fill(
                                                                    LinearGradient(
                                                                        colors: [.white.opacity(0.12), .clear],
                                                                        startPoint: .top,
                                                                        endPoint: .bottom
                                                                    )
                                                                )
                                                        )
                                                )
                                        }
                                        .buttonStyle(.plain)
                                        .focusEffectDisabled()
                                        .disabled(controller.installingUpdate || controller.checkingForUpdates)

                                        if controller.updateInfo?.dmgURL != nil {
                                            Button("DMG") {
                                                controller.openUpdateDMG()
                                            }
                                            .buttonStyle(.plain)
                                            .focusEffectDisabled()
                                            .font(.system(size: 12))
                                            .foregroundStyle(PopoverTheme.linkBlue)
                                            .disabled(controller.installingUpdate)
                                        }
                                    }
                                }

                                if let installErr = controller.updateInstallError {
                                    Text(installErr)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.red)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(12)
                        }
                    }
                }

                if let error = controller.updateInfo?.error {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 2)
                }

                // Release notes card
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(releaseNotesHeading)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(PopoverTheme.textSecondary)
                        Spacer()
                        if let formattedDate = formattedReleaseDate(controller.updateInfo?.pubDate) {
                            Text(formattedDate)
                                .font(.system(size: 10.5))
                                .foregroundStyle(PopoverTheme.textSubtle)
                        }
                    }
                    .padding(.horizontal, 2)

                    MacGroupedCard {
                        Group {
                            if let notes = controller.updateInfo?.releaseNotes?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !notes.isEmpty {
                                MarkdownReleaseNotesView(markdown: notes)
                                    .equatable()
                                    .padding(12)
                            } else if controller.checkingForUpdates {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("Fetching latest release from GitHub…")
                                        .font(.system(size: 12))
                                        .foregroundStyle(PopoverTheme.textSecondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                            } else {
                                Text("Click Check to fetch release notes and check GitHub Releases for updates.")
                                    .font(.system(size: 12))
                                    .foregroundStyle(PopoverTheme.textSecondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12)
                            }
                        }
                    }
                }

                HStack {
                    Text("Checks GitHub Releases automatically every 4 hours.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(PopoverTheme.textFooter)
                    Spacer()
                    Button("Releases ↗") {
                        if let url = URL(string: "https://github.com/aarondfrancis/os-drop/releases") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .font(.system(size: 11))
                    .foregroundStyle(PopoverTheme.linkBlue)
                }
                .padding(.horizontal, 2)
                .padding(.bottom, 14)
            }
            .padding(.horizontal, PopoverTheme.horizontalInset)
            .frame(width: PopoverTheme.width, alignment: .leading)
        }
        .onAppear {
            if controller.updateInfo == nil && !controller.checkingForUpdates {
                controller.checkForUpdates()
            }
        }
    }

    @ViewBuilder
    private var updateStatusSubtitle: some View {
        if controller.checkingForUpdates {
            Text("Checking for updates…")
                .font(.system(size: 11))
                .foregroundStyle(PopoverTheme.textSecondary)
        } else if let info = controller.updateInfo, info.error == nil {
            if info.available, let newVer = info.newVersion {
                HStack(spacing: 5) {
                    Circle()
                        .fill(PopoverTheme.accentBlue)
                        .frame(width: 6, height: 6)
                    Text("v\(newVer) is available")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(PopoverTheme.linkBlue)
                }
            } else {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 6, height: 6)
                    Text("Up to date")
                        .font(.system(size: 11))
                        .foregroundStyle(PopoverTheme.textSecondary)
                }
            }
        } else {
            Text("Signed & notarized universal build")
                .font(.system(size: 11))
                .foregroundStyle(PopoverTheme.textSecondary)
        }
    }

    private var releaseNotesHeading: String {
        if let info = controller.updateInfo, info.available, let newVer = info.newVersion {
            return "What's new in v\(newVer)"
        }
        return "Release notes"
    }

    private func formattedReleaseDate(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        guard let date = Self.isoFractionalFormatter.date(from: raw)
            ?? Self.isoBasicFormatter.date(from: raw) else {
            return nil
        }
        return Self.mediumDateFormatter.string(from: date)
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(PopoverTheme.hairline)
            .frame(height: 0.5)
            .padding(.horizontal, 10)
    }

    private func sliderRow(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        formatted: String,
        onChange: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(PopoverTheme.textRow)
                .frame(width: 86, alignment: .leading)

            MacSlider(value: value, range: range, step: step, onChange: onChange)

            Text(formatted)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(PopoverTheme.textValue)
                .frame(width: 40, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(PopoverTheme.footerDivider)
                .frame(height: 1)

            HStack(spacing: 8) {
                Text("Drag the well anywhere to move it")
                    .font(.system(size: 11))
                    .foregroundStyle(PopoverTheme.textFooter)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Quit") {
                    controller.onQuit?()
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(Color.white.opacity(0.75))
            }
            .padding(.horizontal, PopoverTheme.horizontalInset)
            .frame(height: 35)
        }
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

// MARK: - Reusable Native macOS Controls

private struct MacGroupedCard<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(PopoverTheme.cardFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(PopoverTheme.cardBorder, lineWidth: 0.5)
            )
    }
}

private struct ProportionalSegmentedLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let height = proposal.height ?? 22
        let idealTotal = subviews.reduce(CGFloat(0)) { $0 + $1.sizeThatFits(.unspecified).width }
        let width = proposal.width ?? idealTotal
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let ideals = subviews.map { $0.sizeThatFits(.unspecified).width }
        let totalIdeal = ideals.reduce(0, +)
        let widths: [CGFloat]
        if totalIdeal <= bounds.width {
            let slackPerItem = (bounds.width - totalIdeal) / CGFloat(subviews.count)
            widths = ideals.map { $0 + slackPerItem }
        } else if totalIdeal > 0 {
            let scale = bounds.width / totalIdeal
            widths = ideals.map { $0 * scale }
        } else {
            widths = Array(repeating: bounds.width / CGFloat(subviews.count), count: subviews.count)
        }

        var x = bounds.minX
        for (subview, w) in zip(subviews, widths) {
            subview.place(
                at: CGPoint(x: x, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: w, height: bounds.height)
            )
            x += w
        }
    }
}

private struct MacSegmentedControl<Item: Identifiable & Equatable, Label: View>: View {
    enum Style {
        case topBar
        case control

        var height: CGFloat { self == .topBar ? 24 : 22 }
        var trackFill: Color { self == .topBar ? Color.white.opacity(0.07) : Color.black.opacity(0.22) }
        var activeFill: Color { self == .topBar ? Color.white.opacity(0.20) : Color.white.opacity(0.22) }
        var inactiveText: Color { self == .topBar ? Color.white.opacity(0.70) : Color.white.opacity(0.75) }
        var showDividers: Bool { self == .control }
    }

    let items: [Item]
    @Binding var selection: Item
    let style: Style
    @ViewBuilder let label: (Item) -> Label

    @ViewBuilder
    private var segmentsContent: some View {
        let selectedIndex = items.firstIndex(of: selection)
        ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
            let isSelected = item == selection
            let showLeadingDivider = style.showDividers
                && idx > 0
                && selectedIndex != idx
                && selectedIndex != idx - 1

            ZStack(alignment: .leading) {
                if showLeadingDivider {
                    Rectangle()
                        .fill(Color.white.opacity(0.15))
                        .frame(width: 0.5)
                        .padding(.vertical, 5)
                }

                Button {
                    selection = item
                } label: {
                    label(item)
                        .font(.system(size: style == .topBar ? 11.5 : 11.5, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(isSelected ? .white : style.inactiveText)
                        .lineLimit(1)
                        .padding(.horizontal, style == .control ? 6 : 4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(isSelected ? style.activeFill : .clear)
                                .shadow(
                                    color: isSelected ? .black.opacity(style == .topBar ? 0.25 : 0.35) : .clear,
                                    radius: 1,
                                    x: 0,
                                    y: style == .topBar ? 1 : 0.5
                                )
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
        }
    }

    var body: some View {
        Group {
            if style == .control {
                ProportionalSegmentedLayout {
                    segmentsContent
                }
            } else {
                HStack(spacing: 0) {
                    segmentsContent
                }
            }
        }
        .padding(1)
        .frame(height: style.height)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(style.trackFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.white.opacity(0.06), lineWidth: 0.5)
        )
    }
}

private struct MacSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let onChange: () -> Void

    private var fraction: CGFloat {
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return 0 }
        return CGFloat(min(1, max(0, (value - range.lowerBound) / span)))
    }

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let thumbDiameter: CGFloat = 16
            let travel = max(1, w - thumbDiameter)
            let thumbX = fraction * travel + thumbDiameter / 2

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.16))
                    .frame(height: 4)

                Capsule()
                    .fill(PopoverTheme.accentBlue)
                    .frame(width: max(4, thumbX), height: 4)

                Circle()
                    .fill(Color(red: 232 / 255, green: 232 / 255, blue: 234 / 255))
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.20), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.50), radius: 1.5, x: 0, y: 0.5)
                    .frame(width: thumbDiameter, height: thumbDiameter)
                    .offset(x: thumbX - thumbDiameter / 2)
            }
            .frame(height: 20)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        let rawFrac = Double(min(1, max(0, (gesture.location.x - thumbDiameter / 2) / travel)))
                        let rawVal = range.lowerBound + rawFrac * (range.upperBound - range.lowerBound)
                        let snapped = (rawVal / step).rounded() * step
                        let clamped = min(range.upperBound, max(range.lowerBound, snapped))
                        if abs(clamped - value) > 1e-6 {
                            value = clamped
                            onChange()
                        }
                    }
            )
        }
        .frame(height: 20)
    }
}

// MARK: - Empty Drops Illustration (frame:gnmrgj5cn2)

private struct DropsEmptyIllustration: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            PopoverTheme.heroSurface

            // Mini macOS menu bar strip
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.white.opacity(0.14))
                    .frame(width: 6, height: 6)
                ForEach(0..<3, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Color.white.opacity(0.14))
                        .frame(width: 14, height: 3)
                }
                Spacer()
                Circle()
                    .fill(Color(red: 17 / 255, green: 17 / 255, blue: 17 / 255))
                    .overlay(
                        Circle()
                            .strokeBorder(Color(red: 138 / 255, green: 138 / 255, blue: 138 / 255), lineWidth: 1.5)
                    )
                    .frame(width: 8, height: 8)
            }
            .padding(.horizontal, 8)
            .frame(height: 14)
            .background(Color.white.opacity(0.05))

            // Dashed trajectory curve & arrowhead
            Canvas { ctx, _ in
                var curve = Path()
                curve.move(to: CGPoint(x: 110, y: 92))
                curve.addCurve(
                    to: CGPoint(x: 270, y: 128),
                    control1: CGPoint(x: 170, y: 70),
                    control2: CGPoint(x: 240, y: 80)
                )
                ctx.stroke(
                    curve,
                    with: .color(Color.white.opacity(0.22)),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [3, 5])
                )

                var head = Path()
                head.move(to: CGPoint(x: 262, y: 122))
                head.addLine(to: CGPoint(x: 271, y: 130))
                head.addLine(to: CGPoint(x: 273, y: 118))
                ctx.stroke(
                    head,
                    with: .color(Color.white.opacity(0.30)),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
                )
            }

            // Concentric Mercury Well target in bottom-right
            ZStack {
                Circle()
                    .fill(Color.white.opacity(0.025))
                    .frame(width: 76, height: 76)
                Circle()
                    .fill(Color.white.opacity(0.04))
                    .frame(width: 60, height: 60)
                Circle()
                    .fill(Color(red: 17 / 255, green: 17 / 255, blue: 17 / 255))
                    .overlay(
                        Circle()
                            .strokeBorder(Color(red: 138 / 255, green: 138 / 255, blue: 138 / 255), lineWidth: 3)
                    )
                    .frame(width: 48, height: 48)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .padding(.trailing, 6)
            .padding(.bottom, 4)

            // "OS Drop" caption beside well
            Text("OS Drop")
                .font(.system(size: 10))
                .tracking(0.2)
                .foregroundStyle(PopoverTheme.textSubtle)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(.trailing, 76)
                .padding(.bottom, 32)

            // Tilted dragged file card
            VStack(alignment: .leading, spacing: 0) {
                ZStack {
                    Color(red: 74 / 255, green: 90 / 255, blue: 110 / 255)
                    Canvas { ctx, _ in
                        var peaks = Path()
                        peaks.move(to: CGPoint(x: 0, y: 44))
                        peaks.addLine(to: CGPoint(x: 18, y: 24))
                        peaks.addLine(to: CGPoint(x: 30, y: 34))
                        peaks.addLine(to: CGPoint(x: 40, y: 26))
                        peaks.addLine(to: CGPoint(x: 58, y: 40))
                        peaks.addLine(to: CGPoint(x: 58, y: 44))
                        peaks.closeSubpath()
                        ctx.fill(peaks, with: .color(Color(red: 107 / 255, green: 127 / 255, blue: 150 / 255)))

                        let moon = Path(ellipseIn: CGRect(x: 39, y: 7, width: 10, height: 10))
                        ctx.fill(moon, with: .color(Color(red: 201 / 255, green: 212 / 255, blue: 224 / 255)))
                    }
                }
                .frame(width: 58, height: 44)

                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.white.opacity(0.35))
                    .frame(width: 34, height: 3)
                    .padding(.top, 8)
                    .padding(.leading, 6)

                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.white.opacity(0.15))
                    .frame(width: 20, height: 3)
                    .padding(.top, 5)
                    .padding(.leading, 6)

                Spacer(minLength: 0)
            }
            .frame(width: 58, height: 72)
            .background(Color(red: 58 / 255, green: 58 / 255, blue: 60 / 255))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.45), radius: 10, x: 0, y: 8)
            .rotationEffect(.degrees(-8))
            .offset(x: 52, y: 40)

            // macOS arrow cursor
            Canvas { ctx, _ in
                var p = Path()
                p.move(to: CGPoint(x: 1, y: 1))
                p.addLine(to: CGPoint(x: 1, y: 14))
                p.addLine(to: CGPoint(x: 4.5, y: 10.8))
                p.addLine(to: CGPoint(x: 7, y: 16.5))
                p.addLine(to: CGPoint(x: 9.2, y: 15.5))
                p.addLine(to: CGPoint(x: 6.8, y: 10))
                p.addLine(to: CGPoint(x: 11.5, y: 10))
                p.closeSubpath()
                ctx.fill(p, with: .color(.white))
                ctx.stroke(p, with: .color(.black), style: StrokeStyle(lineWidth: 1, lineJoin: .round))
            }
            .frame(width: 14, height: 18)
            .offset(x: 98, y: 96)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 168)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.white.opacity(0.07), lineWidth: 1)
        )
    }
}

// MARK: - Interactive Appearance Desktop Preview (frame:wz9hd2qh46)

private struct AppearanceDesktopPreview: View {
    let corner: DropCorner
    let isCustomPosition: Bool
    let widgetSize: Double
    let cornerInset: Double
    let onSelectCorner: (DropCorner) -> Void

    private let canvasHeight: CGFloat = 132
    private let menuBarHeight: CGFloat = 10

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height

                // Scale preview well smoothly around 48pt (for default 148pt)
                let wellD: CGFloat = CGFloat(36 + ((widgetSize - 96) / 124.0) * 24)
                // Scale inset smoothly around 12pt (for default 24pt)
                let insetPx: CGFloat = CGFloat(max(4, min(22, 4 + (cornerInset / 56.0) * 18)))

                let wellX: CGFloat = corner.isRight ? (w - insetPx - wellD) : insetPx
                let wellY: CGFloat = corner.isTop ? (menuBarHeight + insetPx) : (h - insetPx - wellD)

                ZStack(alignment: .topLeading) {
                    // Desktop wallpaper gradient
                    LinearGradient(
                        stops: [
                            .init(color: Color(red: 58 / 255, green: 71 / 255, blue: 99 / 255), location: 0.0),
                            .init(color: Color(red: 38 / 255, green: 46 / 255, blue: 64 / 255), location: 0.55),
                            .init(color: Color(red: 28 / 255, green: 32 / 255, blue: 41 / 255), location: 1.0)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )

                    // Mini menu bar
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.white.opacity(0.35)).frame(width: 8, height: 3)
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.white.opacity(0.21)).frame(width: 14, height: 3)
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.white.opacity(0.21)).frame(width: 12, height: 3)
                        Spacer()
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.white.opacity(0.70)).frame(width: 6, height: 3)
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.white.opacity(0.21)).frame(width: 16, height: 3)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: menuBarHeight)
                    .background(Color.black.opacity(0.28))

                    // Mini app window silhouette
                    ZStack(alignment: .topLeading) {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.white.opacity(0.07))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
                            )
                            .shadow(color: .black.opacity(0.25), radius: 7, x: 0, y: 6)

                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.white.opacity(0.18))
                            .frame(width: 18, height: 4)
                            .offset(x: 6, y: 5)

                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.white.opacity(0.12))
                            .frame(width: 108, height: 3)
                            .offset(x: 8, y: 18)

                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.white.opacity(0.12))
                            .frame(width: 78, height: 3)
                            .offset(x: 8, y: 26)

                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.white.opacity(0.12))
                            .frame(width: 92, height: 3)
                            .offset(x: 8, y: 34)
                    }
                    .frame(width: 156, height: 92)
                    .offset(x: 44, y: 32)

                    // Clickable dashed corner targets placed ABOVE decorative Canvas/labels so clicks always register
                    Group {
                        // Live amber dashed inset guides + inset label
                        Canvas { ctx, _ in
                            var vGuide = Path()
                            if corner.isTop {
                                vGuide.move(to: CGPoint(x: wellX + wellD / 2, y: menuBarHeight))
                                vGuide.addLine(to: CGPoint(x: wellX + wellD / 2, y: wellY))
                            } else {
                                vGuide.move(to: CGPoint(x: wellX + wellD / 2, y: wellY + wellD))
                                vGuide.addLine(to: CGPoint(x: wellX + wellD / 2, y: h))
                            }

                            var hGuide = Path()
                            if corner.isRight {
                                hGuide.move(to: CGPoint(x: wellX + wellD, y: wellY + wellD / 2))
                                hGuide.addLine(to: CGPoint(x: w, y: wellY + wellD / 2))
                            } else {
                                hGuide.move(to: CGPoint(x: 0, y: wellY + wellD / 2))
                                hGuide.addLine(to: CGPoint(x: wellX, y: wellY + wellD / 2))
                            }

                            let style = StrokeStyle(lineWidth: 1, dash: [3, 2])
                            ctx.stroke(vGuide, with: .color(PopoverTheme.guideAmber.opacity(0.70)), style: style)
                            ctx.stroke(hGuide, with: .color(PopoverTheme.guideAmber.opacity(0.70)), style: style)
                        }

                        // Amber corner inset readout
                        Text("\(Int(cornerInset)) pt")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(PopoverTheme.guideAmber)
                            .offset(
                                x: corner.isRight ? max(10, wellX - 30) : min(w - 40, wellX + wellD + 6),
                                y: corner.isTop ? max(12, wellY - 10) : min(h - 14, wellY + wellD - 2)
                            )

                        // Miniature Mercury Well preview
                        ZStack {
                            Circle()
                                .fill(Color.white.opacity(0.05))
                                .frame(width: wellD + 12, height: wellD + 12)
                            Circle()
                                .fill(
                                    RadialGradient(
                                        stops: [
                                            .init(color: Color(red: 20 / 255, green: 24 / 255, blue: 33 / 255), location: 0.0),
                                            .init(color: Color(red: 31 / 255, green: 38 / 255, blue: 54 / 255), location: 0.55),
                                            .init(color: Color(red: 52 / 255, green: 64 / 255, blue: 90 / 255), location: 1.0)
                                        ],
                                        center: UnitPoint(x: 0.5, y: 0.45),
                                        startRadius: 2,
                                        endRadius: wellD * 0.52
                                    )
                                )
                                .overlay(
                                    Circle()
                                        .strokeBorder(Color.white.opacity(0.70), lineWidth: 2)
                                )
                                .shadow(color: .black.opacity(0.35), radius: 6, x: 0, y: 4)
                                .frame(width: wellD, height: wellD)
                        }
                        .offset(x: wellX - 6, y: wellY - 6)

                        // Live well size readout
                        Text("\(Int(widgetSize)) pt")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.60))
                            .offset(
                                x: wellX + (wellD - 36) / 2,
                                y: corner.isTop ? min(h - 16, wellY + wellD + 6) : max(14, wellY - 16)
                            )
                    }
                    .allowsHitTesting(false)

                    ForEach(DropCorner.allCases) { targetCorner in
                        if targetCorner != corner || isCustomPosition {
                            let cx: CGFloat = targetCorner.isRight ? (w - 12 - 9) : (12 + 9)
                            let cy: CGFloat = targetCorner.isTop ? (22 + 9) : (h - 10 - 9)
                            CornerTargetButton(label: targetCorner.sentenceLabel) {
                                onSelectCorner(targetCorner)
                            }
                            .position(x: cx, y: cy)
                        }
                    }
                }
            }
            .frame(height: canvasHeight)
            .clipped()

            // Clean position caption bar (Screen Recording prompt lives under Backdrop row)
            HStack {
                Text(isCustomPosition ? "Custom position" : corner.sentenceLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.85))
                Spacer()
            }
            .padding(.horizontal, 12)
            .frame(height: 28)
        }
        .frame(height: 160)
        .background(PopoverTheme.cardFill)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(PopoverTheme.cardBorder, lineWidth: 0.5)
        )
    }
}

private struct CornerTargetButton: View {
    let label: String
    let action: () -> Void
    @State private var hovered = false
    @State private var pushedCursor = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(Color.white.opacity(hovered ? 0.12 : 0.001))
                    .frame(width: 24, height: 24)
                Circle()
                    .stroke(
                        Color.white.opacity(hovered ? 0.72 : 0.32),
                        style: StrokeStyle(lineWidth: hovered ? 1.25 : 1, dash: [3, 2.5])
                    )
                    .frame(width: 18, height: 18)
            }
            .frame(width: 36, height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { isHovering in
            hovered = isHovering
            if isHovering && !pushedCursor {
                pushedCursor = true
                NSCursor.pointingHand.push()
            } else if !isHovering && pushedCursor {
                pushedCursor = false
                NSCursor.pop()
            }
        }
        .onDisappear {
            hovered = false
            if pushedCursor {
                pushedCursor = false
                NSCursor.pop()
            }
        }
        .help("Move to \(label)")
    }
}

// MARK: - Rich Markdown Release Notes Renderer

private struct MarkdownReleaseNotesView: View, Equatable {
    let markdown: String

    private enum Block: Identifiable {
        case heading(id: Int, text: String)
        case bullet(id: Int, text: String)
        case paragraph(id: Int, text: String)

        var id: Int {
            switch self {
            case .heading(let id, _), .bullet(let id, _), .paragraph(let id, _): return id
            }
        }
    }

    private var blocks: [Block] {
        var result: [Block] = []
        var idx = 0
        for rawLine in markdown.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("### ") {
                result.append(.heading(id: idx, text: String(line.dropFirst(4))))
            } else if line.hasPrefix("## ") {
                result.append(.heading(id: idx, text: String(line.dropFirst(3))))
            } else if line.hasPrefix("# ") {
                result.append(.heading(id: idx, text: String(line.dropFirst(2))))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                result.append(.bullet(id: idx, text: String(line.dropFirst(2))))
            } else {
                result.append(.paragraph(id: idx, text: line))
            }
            idx += 1
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(blocks) { block in
                switch block {
                case .heading(_, let text):
                    inlineText(text)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(PopoverTheme.textPrimary)
                        .padding(.top, 2)
                case .bullet(_, let text):
                    HStack(alignment: .top, spacing: 6) {
                        Text("•")
                            .font(.system(size: 11.5))
                            .foregroundStyle(PopoverTheme.textSubtle)
                        inlineText(text)
                            .font(.system(size: 11.5))
                            .foregroundStyle(PopoverTheme.textRow)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                case .paragraph(_, let text):
                    inlineText(text)
                        .font(.system(size: 11.5))
                        .foregroundStyle(PopoverTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tint(PopoverTheme.linkBlue)
        .textSelection(.enabled)
    }

    private func inlineText(_ raw: String) -> Text {
        // Turn bare https:// URLs into markdown links so AttributedString makes them clickable.
        let linked = Self.autolinkBareURLs(in: raw)
        if let attr = try? AttributedString(
            markdown: linked,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attr)
        }
        return Text(verbatim: raw)
    }

    private static let bareURLRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<!\]\()(https?://[^\s<>)]+)"#
    )

    private static func autolinkBareURLs(in text: String) -> String {
        guard let regex = bareURLRegex else {
            return text
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        var out = text
        for match in matches.reversed() {
            guard let range = Range(match.range(at: 1), in: out) else { continue }
            let url = String(out[range])
            let shortLabel = url
                .replacingOccurrences(of: "https://github.com/aarondfrancis/os-drop/", with: "")
            out.replaceSubrange(range, with: "[\(shortLabel)](\(url))")
        }
        return out
    }
}

@MainActor
final class UpdateProgressModel: ObservableObject {
    @Published var value: UpdateDownloadProgress?

    var displayPercent: Int? {
        guard let value else { return nil }
        if value.percent >= 100 { return 100 }
        guard let total = value.total, total > 0 else { return nil }
        return Int(min(99, max(0, value.percent.rounded())))
    }
}

struct UpdateProgressView: View {
    @ObservedObject var model: UpdateProgressModel
    let version: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(status)
                    .font(.system(size: 11.5))
                    .foregroundStyle(PopoverTheme.textPrimary)
                Spacer()
                if let p = model.value, let total = p.total, total > 0 {
                    Text(String(format: "%.1f / %.1f MB", Double(p.downloaded) / 1_048_576, Double(total) / 1_048_576))
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(PopoverTheme.textSecondary)
                }
            }
            if let percent = model.displayPercent {
                ProgressView(value: Double(percent), total: 100)
                    .progressViewStyle(UpdateBarStyle())
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            }
        }
    }

    private var status: String {
        guard model.value != nil else { return "Preparing update…" }
        guard let percent = model.displayPercent else { return "Downloading v\(version)…" }
        if percent == 100 { return "Installing v\(version)…" }
        return "Downloading v\(version)… \(percent)%"
    }
}

// Fast downloads can finish before the native progress indicator catches up.
// Draw the current fraction immediately, including the final frame at install.
private struct UpdateBarStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        GeometryReader { geometry in
            Capsule()
                .fill(Color.white.opacity(0.14))
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(PopoverTheme.accentBlue)
                        .frame(width: geometry.size.width * (configuration.fractionCompleted ?? 0))
                }
        }
        .frame(height: 4)
        .transaction { $0.animation = nil }
    }
}
