import AppKit
import ServiceManagement
import SwiftUI
import OSDropCore

@MainActor
final class SettingsController: ObservableObject {
    let preferences: DropPreferences
    private let uploader: DropUploader
    private let oauthClient: OAuthClient
    private let updater: AppUpdater
    private let loginItem: LoginItem

    @Published var selectedTab: Tab = .destination {
        didSet {
            if selectedTab != .recent, selectedDropID != nil { selectedDropID = nil }
            if selectedTab != oldValue { onTabChanged?() }
        }
    }
    @Published var selectedDropID: UUID?

    // Resolve the live record on each history change, including retries and completed uploads.
    var selectedDrop: DropRecord? {
        guard let selectedDropID else { return nil }
        return preferences.recentDrops.first { $0.id == selectedDropID }
    }

    @Published var setupRequest: SetupChoice?
    @Published private(set) var activityConnectionID: UUID?
    @Published private(set) var testedDestinationName: String?
    @Published private(set) var connectionIssues: [UUID: SessionIssue] = [:]
    @Published private(set) var deniedDestinations = Set<DropDestinationID>()
    @Published var handshakeStatus: HandshakeResult?
    @Published var testingHandshake: Bool = false
    @Published var signingIn: Bool = false
    @Published var signInError: String?
    @Published var retryConfirmation: LegacyRetryConfirmation?
    @Published var launchAtLogin: Bool = false
    @Published var launchAtLoginNotice: String?
    @Published var updateInfo: UpdateInfo?
    /// macOS focuses a control when Settings opens, and clicking elsewhere leaves it focused.
    /// Show where focus is only once Tab is used.
    @Published var showsFocusRings = false
    @Published var checkingForUpdates: Bool = false
    @Published var installingVersion: String?
    var installingUpdate: Bool { installingVersion != nil }
    let updateProgress = UpdateProgressModel()
    @Published var updateInstallError: String?

    private var accountGeneration: UInt64 = 0
    private var signInTask: Task<Void, Never>?
    private var handshakeTask: Task<Void, Never>?
    private var updateCheckTask: Task<Void, Never>?
    private var installTask: Task<Void, Never>?
    private let makeRelaunch: @MainActor () -> any UpdateRelaunching
    @Published private var pendingQuitReply: ((Bool) -> Void)?
    private var backgroundUpdateTask: Task<Void, Never>?

    /// Quit was requested after the download finished. The update completes, then Dropmunk stays closed.
    var quittingAfterUpdate: Bool {
        pendingQuitReply != nil && (updateProgress.value?.percent ?? 0) >= 100
    }

    var currentVersion: String { AppUpdater.bundleShortVersion() }

    var onLayoutChanged: (() -> Void)?
    var onRendererSettingsChanged: (() -> Void)?
    var onCornerChanged: (() -> Void)?
    var onTabChanged: (() -> Void)?
    var onBackdropModeChanged: (() -> Void)?
    var onRetryWallpaper: ((DisplayWell) -> Void)?
    var onWindowLayerChanged: (() -> Void)?
    var onMenuBarVisibilityChanged: (() -> Void)?
    var onRetryDrop: ((DropRecord, LegacyRetryConfirmation?) -> Void)?
    var hasActiveUploads: (() -> Bool)?
    var currentUpload: (() -> Task<Void, Never>?)?
    var onChooseFiles: (() -> Void)?
    var onQuit: (() -> Void)?

    enum SessionIssue: String {
        case expired = "Your session expired or was revoked."
        case profile = "Sign in again to refresh destinations. You can still upload to authorized destinations."
        case denied = "The server denied access to this destination."

        var blocksUpload: Bool { self != .profile }
    }

    enum Tab: String, CaseIterable, Identifiable {
        case destination = "Destinations"
        case recent = "Drops"
        case appearance = "Appearance"
        case updates = "Updates"

        var id: String { rawValue }
    }

    init(
        preferences: DropPreferences,
        uploader: DropUploader,
        oauthClient: OAuthClient = OAuthClient(),
        updater: AppUpdater = AppUpdater(),
        loginItem: LoginItem? = nil,
        makeRelaunch: @escaping @MainActor () -> any UpdateRelaunching = { UpdateRelaunch() }
    ) {
        self.preferences = preferences
        self.uploader = uploader
        self.oauthClient = oauthClient
        self.updater = updater
        self.loginItem = loginItem ?? .system
        self.makeRelaunch = makeRelaunch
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
        let status = loginItem.status()
        launchAtLogin = (status == .enabled)
        launchAtLoginNotice = status == .requiresApproval
            ? "Approve Dropmunk in System Settings → General → Login Items."
            : nil
    }

    /// A setup request can arrive after a menu was enabled. Keep an open
    /// browser sign-in alive until the user explicitly cancels it.
    func beginDestinationEdit() -> Bool {
        guard !signingIn else { return false }
        invalidateAccountOperations()
        return true
    }

    func invalidateAccountOperations() {
        accountGeneration &+= 1
        activityConnectionID = nil
        testedDestinationName = nil
        signInTask?.cancel()
        signInTask = nil
        handshakeTask?.cancel()
        handshakeTask = nil
        signingIn = false
        testingHandshake = false
        handshakeStatus = nil
        signInError = nil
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
            self.applyUpdateCheck(info, automatic: automatic)
            self.checkingForUpdates = false
            self.updateCheckTask = nil
        }
    }

    /// Keep the last successful result when a check fails. A background failure
    /// stays quiet while an update is ready to install.
    private func applyUpdateCheck(_ info: UpdateInfo, automatic: Bool) {
        guard let error = info.error, var known = updateInfo else {
            updateInfo = info
            return
        }
        if automatic && known.available { return }
        known.error = error
        updateInfo = known
    }

    /// Downloading can be cancelled promptly. Once verification starts, keep
    /// the process alive until the exchange has either committed or rolled back.
    /// The replacement is asked to quit too, so Quit leaves nothing running.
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
        installingVersion = targetVersion
        updateProgress.value = nil
        updateInstallError = nil

        let relaunch = makeRelaunch()
        installTask = Task { [weak self, updater] in
            do {
                _ = try await updater.downloadAndInstall(
                    expectedVersion: targetVersion,
                    launch: { try await relaunch.launch($0) }
                ) { @MainActor [weak self] progress in
                    guard let self, self.installingVersion == targetVersion else { return }
                    self.updateProgress.value = progress
                }
                self?.installTask = nil
                self?.installingVersion = nil
                if let reply = self?.pendingQuitReply {
                    self?.pendingQuitReply = nil
                    relaunch.quit()
                    reply(true)
                } else {
                    NSApp.terminate(nil)
                }
            } catch {
                guard let self else { return }
                self.installTask = nil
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

    // MARK: - Connections

    var sessionIssue: SessionIssue? { preferences.defaultDestinationID.flatMap { issue(for: $0) } }

    func issue(for id: DropDestinationID) -> SessionIssue? {
        let connectionIssue = connectionIssues[id.connectionID]
        if connectionIssue == .expired { return .expired }
        return deniedDestinations.contains(id) ? .denied : connectionIssue
    }

    func isReady(_ target: DropDestination) -> Bool {
        target.isAvailable && issue(for: target.id)?.blocksUpload != true
    }

    private func clearIssues(for connectionID: UUID) {
        connectionIssues[connectionID] = nil
        deniedDestinations = deniedDestinations.filter { $0.connectionID != connectionID }
    }

    func startOAuthSignIn(
        server: String? = nil, replacing connectionID: UUID? = nil,
        openBrowser: @escaping @Sendable (URL) async -> Bool = { url in
            await MainActor.run { NSWorkspace.shared.open(url) }
        }
    ) {
        guard !signingIn else { return }
        let replacingID = connectionID ?? (server == nil ? preferences.defaultDestinationID?.connectionID : nil)
        let previous = replacingID.flatMap { preferences.oauthConnection($0) }
        let previousToken = previous.flatMap { preferences.oauthToken(for: $0.id) }
        let rawURL = previous?.baseURL ?? server ?? preferences.osBaseURL
        invalidateAccountOperations()
        activityConnectionID = replacingID
        guard (connectionID == nil || previous != nil), OAuthClient.normalizeBaseURL(rawURL) != nil else {
            signInError = OAuthClientError.invalidURL.localizedDescription
            return
        }

        let generation = accountGeneration
        signingIn = true
        let clientName = "Dropmunk (\(Host.current().localizedName ?? "Mac"))"

        signInTask = Task { [weak self, oauthClient] in
            defer {
                if self?.accountGeneration == generation { self?.signingIn = false }
            }
            do {
                let result = try await oauthClient.signIn(
                    rawBaseURL: rawURL, clientName: clientName, openBrowser: openBrowser
                )
                do {
                    guard let self, !Task.isCancelled, self.accountGeneration == generation else {
                        throw CancellationError()
                    }
                    let id = try self.preferences.saveOAuthConnection(result, replacing: previous?.id)
                    self.activityConnectionID = id
                    self.clearIssues(for: id)
                    self.handshakeStatus = HandshakeResult(ok: true, statusCode: 200, latencyMs: 0, message: "Connected")
                } catch {
                    // Some servers reuse the current access token. Never revoke a live connection.
                    let stillUsed = self?.preferences.oauthConnections.contains {
                        $0.baseURL == result.baseURL && self?.preferences.oauthToken(for: $0.id) == result.accessToken
                    } ?? false
                    if !stillUsed {
                        _ = await oauthClient.revokeDetached(
                            revocationEndpoint: result.revocationEndpoint, token: result.accessToken,
                            baseURL: OAuthClient.normalizeBaseURL(result.baseURL),
                            clientID: result.clientID.isEmpty ? nil : result.clientID
                        )
                    }
                    throw error
                }

                // A receiver may recheck authorization when committing an in-flight file.
                if let previous, let previousToken, previousToken != result.accessToken {
                    let upload = self?.currentUpload?()
                    Task {
                        await upload?.value
                        await oauthClient.revoke(
                            revocationEndpoint: previous.revocationEndpoint, token: previousToken,
                            baseURL: OAuthClient.normalizeBaseURL(previous.baseURL),
                            clientID: previous.clientID.isEmpty ? nil : previous.clientID
                        )
                    }
                }
            } catch is CancellationError {
            } catch OAuthClientError.cancelled {
            } catch {
                if self?.accountGeneration == generation { self?.signInError = error.localizedDescription }
            }
        }
    }

    func cancelOAuthSignIn() {
        invalidateAccountOperations()
    }

    func signOut(_ connectionID: UUID? = nil) {
        guard let id = connectionID ?? preferences.defaultDestinationID?.connectionID,
              let connection = preferences.oauthConnection(id) else { return }
        let token = preferences.oauthToken(for: id)
        invalidateAccountOperations()
        let generation = accountGeneration
        clearIssues(for: id)
        do {
            try preferences.signOut(id)
        } catch {
            signInError = "Signed out locally. Keychain could not remove the saved token, so Dropmunk will try again the next time it opens. " + error.localizedDescription
        }
        guard let token else {
            signInError = "Signed out locally. Revoke the session on your server because its token was unavailable."
            return
        }
        Task { [weak self, oauthClient] in
            let revoked = await oauthClient.revoke(
                revocationEndpoint: connection.revocationEndpoint, token: token,
                baseURL: OAuthClient.normalizeBaseURL(connection.baseURL),
                clientID: connection.clientID.isEmpty ? nil : connection.clientID
            )
            guard !revoked, let self, generation == self.accountGeneration, self.signInError == nil else { return }
            self.signInError = "Signed out locally, but the server could not confirm token revocation."
        }
    }

    func requestRetry(_ record: DropRecord, confirming confirmation: LegacyRetryConfirmation? = nil) {
        if let id = preferences.retryDestinationID(for: record), let target = preferences.destination(id),
           !isReady(target) || (signingIn && activityConnectionID == id.connectionID) {
            selectedTab = .destination
        } else if confirmation == nil, let pending = preferences.legacyRetryConfirmation(for: record) {
            retryConfirmation = pending
        } else {
            onRetryDrop?(record, confirmation)
        }
    }

    func reportRejectedUpload(_ error: DropUploadError, job: QueuedDropJob) {
        guard job.authMode == .laravelOS, let id = job.destinationID, preferences.canStart(job) else { return }
        switch error {
        case .unauthorized(isOAuth: true): connectionIssues[id.connectionID] = .expired
        case .insufficientScope: deniedDestinations.insert(id)
        default: return
        }
        if activityConnectionID == id.connectionID { handshakeStatus = nil }
    }

    func runHandshake(for destinationID: DropDestinationID? = nil) {
        guard !signingIn, let id = destinationID ?? preferences.defaultDestinationID,
              let target = preferences.handshakeTarget(for: id) else { return }
        invalidateAccountOperations()
        let generation = accountGeneration
        activityConnectionID = id.connectionID
        testedDestinationName = preferences.destination(id)?.name
        testingHandshake = true
        handshakeTask = Task { [weak self, uploader] in
            let response = await uploader.testHandshake(
                endpointRaw: target.endpoint, auth: target.auth, routeHeader: target.route
            )
            guard let self, !Task.isCancelled, self.accountGeneration == generation else { return }
            defer {
                if self.accountGeneration == generation { self.testingHandshake = false }
            }
            guard let current = self.preferences.handshakeTarget(for: id), current == target else { return }
            guard case .bearer(let token) = target.auth else {
                self.handshakeStatus = response
                return
            }
            guard response.ok else {
                switch response.statusCode {
                case 401: self.connectionIssues[id.connectionID] = .expired
                case 403 where response.insufficientScope: self.deniedDestinations.insert(id)
                default: self.handshakeStatus = response
                }
                return
            }
            await self.fetchDestinations(for: id.connectionID, token: token, generation: generation, ping: response)
        }
    }

    /// Refresh only fetches /api/me. A removed upload URL may already return 404.
    func refreshDestinations(for id: UUID) {
        guard !signingIn, let token = preferences.oauthToken(for: id) else { return }
        invalidateAccountOperations()
        let generation = accountGeneration
        activityConnectionID = id
        testingHandshake = true
        handshakeTask = Task { [weak self] in
            await self?.fetchDestinations(for: id, token: token, generation: generation, ping: nil)
            if self?.accountGeneration == generation { self?.testingHandshake = false }
        }
    }

    private func fetchDestinations(for id: UUID, token: String, generation: UInt64, ping: HandshakeResult?) async {
        guard let connection = preferences.oauthConnection(id),
              let baseURL = OAuthClient.normalizeBaseURL(connection.baseURL) else { return }
        do {
            let profile = try await oauthClient.fetchAccount(
                meEndpoint: baseURL.appendingPathComponent("api/me").absoluteString, token: token, baseURL: baseURL
            )
            guard !Task.isCancelled, generation == accountGeneration, preferences.oauthToken(for: id) == token else { return }
            try preferences.updateDestinations(profile, for: id, token: token)
            clearIssues(for: id)
            handshakeStatus = ping ?? HandshakeResult(ok: true, statusCode: 200, latencyMs: 0, message: "Destinations refreshed")
        } catch {
            guard !Task.isCancelled, generation == accountGeneration, preferences.oauthToken(for: id) == token else { return }
            switch error {
            case OAuthClientError.unauthorized: connectionIssues[id] = .expired
            case OAuthClientError.missingProfilePermission:
                if ping?.ok == true || connectionIssues[id] != .expired {
                    connectionIssues[id] = .profile
                }
            case OAuthClientError.missingDropPermission, OAuthClientError.invalidDestinations, DestinationError.changedAccount:
                try? preferences.clearDestinations(for: id, token: token)
                clearIssues(for: id)
                signInError = error.localizedDescription
            default:
                signInError = error.localizedDescription
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginNotice = nil
        do {
            try loginItem.setEnabled(enabled)
            refreshSystemStatuses()
            if enabled, !launchAtLogin, launchAtLoginNotice == nil {
                launchAtLoginNotice = "Could not update Login Items: macOS did not add Dropmunk."
            }
        } catch {
            refreshSystemStatuses()
            // macOS also throws when it needs approval. Keep the instruction the user can act on.
            guard !enabled || launchAtLoginNotice == nil else { return }
            launchAtLoginNotice = "Could not update Login Items: \(error.localizedDescription)"
        }
    }
}
