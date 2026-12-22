import AppKit
import SwiftUI
import OSDropCore

struct DestinationsPane: View {
    @ObservedObject var controller: SettingsController
    @ObservedObject var prefs: DropPreferences

    private enum Editor: Equatable {
        case server
        case webhook(UUID?)
        case s3(UUID?, duplicate: Bool = false)
    }

    private struct Removal: Identifiable {
        let id: UUID
        let name: String
        let kind: AuthMode
        var isServer: Bool { kind == .laravelOS }
    }

    @State private var editor: Editor?
    @State private var removal: Removal?
    @State private var confirmingReset = false
    @State private var localError: String?
    @State private var server = ""
    @State private var hoveringAdd = false

    private var busy: Bool { controller.signingIn || controller.testingHandshake }
    private var empty: Bool { prefs.oauthConnections.isEmpty && prefs.webhookConnections.isEmpty && prefs.s3Connections.isEmpty }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                if let message = localError ?? controller.signInError {
                    notice(message)
                }
                if prefs.destinationLoadFailed {
                    notice(DestinationError.invalidCatalog.localizedDescription)
                    Button("Back Up and Reset…") { confirmingReset = true }
                        .alert("Reset saved destinations?", isPresented: $confirmingReset) {
                            Button("Cancel", role: .cancel) {}
                            Button("Back Up and Reset", role: .destructive) {
                                do {
                                    let backup = try prefs.recoverDestinations()
                                    localError = nil
                                    NSWorkspace.shared.activateFileViewerSelecting([backup])
                                } catch {
                                    localError = error.localizedDescription
                                }
                            }
                        } message: {
                            Text("Dropmunk will back up the unreadable settings and start with an empty list. You’ll need to set up your destinations again. Your drop history and Keychain items will stay on this Mac.")
                        }
                } else {
                    switch editor {
                    case .server:
                        connectServer
                    case .s3(let id, let duplicate):
                        S3Editor(prefs: prefs, source: id, duplicate: duplicate) { editor = nil }
                    case .webhook(let id):
                        WebhookEditor(prefs: prefs, id: id) { editor = nil }
                    case nil:
                        if empty {
                            onboarding
                        } else {
                            connections
                        }
                    }
                }
            }
            .padding(.horizontal, PopoverTheme.horizontalInset)
            .padding(.bottom, 12)
            .frame(width: PopoverTheme.width, alignment: .leading)
        }
        .controlSize(.small)
        .alert(item: $removal) { item in
            Alert(
                title: Text(item.isServer ? "Sign out of \(item.name)?" : "Remove \(item.name)?"),
                message: Text("This removes \(item.isServer ? "the account and its destinations" : "the destination") from this Mac. To send any failed drops there again, you’ll need to drop the files again."),
                primaryButton: .destructive(Text(item.isServer ? "Sign Out" : "Remove")) {
                    if item.isServer {
                        controller.signOut(item.id)
                    } else {
                        controller.invalidateAccountOperations()
                        do {
                            if item.kind == .s3 { try prefs.removeS3(item.id) }
                            else { try prefs.removeWebhook(item.id) }
                        }
                        catch { localError = error.localizedDescription }
                    }
                },
                secondaryButton: .cancel()
            )
        }
        .onChange(of: controller.setupRequest, initial: true) { _, choice in
            guard let choice else { return }
            controller.setupRequest = nil
            switch choice {
            case .server: edit(.server)
            case .webhook: edit(.webhook(nil))
            case .s3: edit(.s3(nil))
            }
        }
        .onChange(of: controller.signingIn, initial: true) { _, signingIn in
            if !signingIn, editor == .server, controller.handshakeStatus?.ok == true {
                editor = nil
            }
        }
    }

    private func notice(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .lineSpacing(1)
            .foregroundStyle(PopoverTheme.guideAmber)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func edit(_ newEditor: Editor?) {
        guard controller.beginDestinationEdit() else { return }
        localError = nil
        if newEditor == .server { server = prefs.oauthConnections.isEmpty ? prefs.osBaseURL : "" }
        editor = newEditor
    }

    private var onboarding: some View {
        VStack(alignment: .leading, spacing: 12) {
            DropmunkPortrait()
                .frame(height: 166)
                .background(DropmunkBrand.backdrop)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            Text("Where should your drops go?")
                .font(.system(size: 15, weight: .semibold))
            Text("Your first destination becomes the default.")
                .font(.system(size: 12))
                .foregroundStyle(PopoverTheme.textValue)
                .fixedSize(horizontal: false, vertical: true)
            if controller.signingIn {
                waiting
            } else {
                MacGroupedCard {
                    VStack(spacing: 0) {
                        addRow("Connect a Server", detail: "Sign in with Laravel OS or another compatible server.", icon: "person.crop.circle", action: .server)
                        Divider()
                        addRow("Add S3 Storage", detail: "Upload to a bucket and optionally copy a link.", icon: "externaldrive", action: .s3(nil))
                        Divider()
                        addRow("Add a Webhook", detail: "Send files to a URL with an optional signing key.", icon: "link", action: .webhook(nil))
                    }
                }
            }
        }
    }

    private func addRow(_ title: String, detail: String, icon: String, action: Editor) -> some View {
        Button { edit(action) } label: {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 19)).frame(width: 24).foregroundStyle(DropmunkBrand.quiet)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 13, weight: .medium))
                    Text(detail).font(.system(size: 11.5)).foregroundStyle(PopoverTheme.textValue)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 2)
                Image(systemName: "chevron.right").foregroundStyle(PopoverTheme.textSubtle)
            }
            .padding(12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var waiting: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Waiting for sign-in in your browser…").font(.system(size: 11.5))
            Spacer(minLength: 2)
            Button("Cancel") { controller.cancelOAuthSignIn() }
        }
    }

    private var connectServer: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect a Server").font(.system(size: 15, weight: .semibold))
            Text("Enter the address of your Laravel OS workspace or a compatible server. Sign in once to see all the destinations you can use.")
                .font(.system(size: 12))
                .foregroundStyle(PopoverTheme.textValue)
                .fixedSize(horizontal: false, vertical: true)
            TextField("https://home.example.com", text: $server)
                .textFieldStyle(.roundedBorder)
                .controlSize(.regular)
                .disableAutocorrection(true)
                .disabled(controller.signingIn)
                .onSubmit { controller.startOAuthSignIn(server: server) }
                .accessibilityLabel("Server URL")
            if controller.signingIn {
                waiting
            } else {
                HStack {
                    Button("Cancel") { edit(nil) }
                    Spacer()
                    Button("Sign In…") { controller.startOAuthSignIn(server: server) }
                        .disabled(server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .keyboardShortcut(.defaultAction)
                }
                .controlSize(.regular)
            }
        }
    }

    private var connections: some View {
        let groups = Dictionary(grouping: prefs.destinations, by: { $0.id.connectionID })
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(prefs.isConfigured ? "Default destination" : "Choose a default")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                addDestinationMenu
            }
            Text("Click to set the default. Hold ⌥ Option when you drop to choose a different destination once.")
                .font(.system(size: 11.5))
                .foregroundStyle(PopoverTheme.textValue)
                .fixedSize(horizontal: false, vertical: true)
            if controller.signingIn { waiting }
            ForEach(prefs.oauthConnections) { account in
                serverCard(account, targets: groups[account.id] ?? [])
            }
            ForEach(prefs.webhookConnections) { hook in
                if let target = groups[hook.id]?.first { singleCard(target) }
            }
            ForEach(prefs.s3Connections) { bucket in
                if let target = groups[bucket.id]?.first { singleCard(target) }
            }
        }
    }

    private var addDestinationMenu: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return Menu {
            Button("Connect a Server…", systemImage: "person.crop.circle") { edit(.server) }
            Button("Add S3 Storage…", systemImage: "externaldrive") { edit(.s3(nil)) }
            Button("Add a Webhook…", systemImage: "link") { edit(.webhook(nil)) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DropmunkBrand.quiet)
                Text("Add")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(PopoverTheme.textPrimary)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(PopoverTheme.textValue)
            }
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(.white.opacity(hoveringAdd && !busy ? 0.14 : 0.08), in: shape)
            .overlay(shape.strokeBorder(PopoverTheme.cardBorder, lineWidth: 0.5))
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hoveringAdd = $0 }
        .accessibilityLabel("Add Destination")
        .disabled(busy)
    }

    private func serverCard(_ account: OAuthConnection, targets: [DropDestination]) -> some View {
        let id = account.id
        let address = [account.profile.userEmail, account.baseURL].filter { !$0.isEmpty }.joined(separator: " · ")
        return MacGroupedCard {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(targets.first?.source ?? account.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                        Text(address).font(.system(size: 10.5)).lineLimit(1).foregroundStyle(PopoverTheme.textValue)
                    }.help(address)
                    Spacer(minLength: 2)
                    Button { controller.refreshDestinations(for: id) } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                    .help("Refresh Destinations")
                    .accessibilityLabel("Refresh Destinations")
                    .disabled(busy || prefs.oauthToken(for: id) == nil)
                    Menu {
                        Button("Refresh Destinations") { controller.refreshDestinations(for: id) }
                            .disabled(prefs.oauthToken(for: id) == nil)
                        Button("Sign In Again…") { controller.startOAuthSignIn(replacing: id) }
                        Divider()
                        Button("Sign Out…", role: .destructive) {
                            removal = Removal(id: id, name: account.name, kind: .laravelOS)
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .disabled(busy)
                        .accessibilityLabel("Manage \(account.name)")
                }
                .padding(.vertical, 9)
                ForEach(targets) { target in
                    Divider()
                    destinationRow(target)
                }
                if let issue = controller.connectionIssues[id]?.rawValue ?? prefs.credentialError(for: id) ??
                    (targets.isEmpty ? "No destinations available. Refresh or sign in again." : nil) {
                    notice(issue).padding(.bottom, 6)
                }
                if controller.connectionIssues[id] != nil || prefs.credentialError(for: id) != nil ||
                    targets.isEmpty || targets.contains(where: { controller.deniedDestinations.contains($0.id) }) {
                    HStack {
                        if prefs.credentialError(for: id) != nil {
                            Button("Retry Keychain") { prefs.reloadCredentials(for: id) }
                        }
                        Button("Sign In Again…") { controller.startOAuthSignIn(replacing: id) }
                    }
                    .disabled(busy)
                    .padding(.bottom, 9)
                }
                feedback(id)
            }
            .padding(.horizontal, 10)
        }
    }

    private func singleCard(_ target: DropDestination) -> some View {
        let id = target.id.connectionID
        let storage = target.authMode == .s3
        return MacGroupedCard {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    destinationRow(target)
                    Menu {
                        if storage {
                            Button("Edit S3 Storage…") { edit(.s3(id)) }.disabled(!target.isAvailable)
                            Button("Duplicate…") { edit(.s3(id, duplicate: true)) }.disabled(!target.isAvailable)
                        } else {
                            Button("Edit Webhook…") { edit(.webhook(id)) }
                                .disabled(prefs.webhookSettings(for: id) == nil)
                        }
                        Divider()
                        Button(storage ? "Remove S3 Storage…" : "Remove Webhook…", role: .destructive) {
                            removal = Removal(id: id, name: target.name, kind: target.authMode)
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .disabled(busy)
                        .accessibilityLabel("Manage \(target.name)")
                }
                if let error = prefs.credentialError(for: id) {
                    notice(error)
                    Button("Retry Keychain") { prefs.reloadCredentials(for: id) }.padding(.vertical, 6)
                }
                feedback(id)
            }
            .padding(.horizontal, 10)
        }
    }

    @ViewBuilder
    private func feedback(_ id: UUID) -> some View {
        if controller.activityConnectionID == id {
            if controller.testingHandshake {
                ProgressView().controlSize(.small).padding(.bottom, 8)
            } else if let response = controller.handshakeStatus {
                Text([controller.testedDestinationName, response.message].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11))
                    .foregroundStyle(response.ok ? Color.green : PopoverTheme.guideAmber)
                    .lineLimit(3)
                    .help(response.message)
                    .padding(.bottom, 8)
            }
        }
    }

    private func destinationRow(_ target: DropDestination) -> some View {
        let selected = prefs.defaultDestinationID == target.id
        let available = controller.isReady(target)
        let denied = controller.issue(for: target.id) == .denied
        return HStack(spacing: 5) {
            Button {
                do {
                    try prefs.setDefaultDestination(target.id)
                    localError = nil
                } catch { localError = error.localizedDescription }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15))
                        .foregroundStyle(selected ? DropmunkBrand.amber : PopoverTheme.textFooter)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(target.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                        if denied {
                            Text("Access denied").font(.system(size: 10.5)).foregroundStyle(PopoverTheme.guideAmber)
                        } else if let storage = prefs.s3Settings(for: target.id.connectionID) {
                            Text("\(storage.bucket) · \(storage.afterUpload.label)")
                                .font(.system(size: 10.5)).foregroundStyle(PopoverTheme.textValue).lineLimit(1)
                        } else if target.authMode == .customWebhook {
                            Text("Webhook · " + target.source)
                                .font(.system(size: 10.5)).foregroundStyle(PopoverTheme.textValue).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 2)
                    if let label = target.sizeLimitLabel {
                        Text(label)
                            .font(.system(size: 10.5)).foregroundStyle(PopoverTheme.textSecondary)
                    }
                }
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!available)
            .accessibilityAddTraits(selected ? [.isSelected] : [])
            .help(selected ? "\(target.name) is the default" : "Make \(target.name) the default")
            Button("Test") { controller.runHandshake(for: target.id) }
                .buttonStyle(.plain)
                .foregroundStyle(DropmunkBrand.quiet)
                .font(.system(size: 11))
                .disabled(!target.isAvailable || busy)
                .help("Test Connection to \(target.name)")
                .accessibilityLabel("Test Connection to \(target.name)")
        }
    }
}

/// Edits stay local until Save. A partially typed URL must never receive a drop.
private struct WebhookEditor: View {
    let prefs: DropPreferences
    let id: UUID?
    let done: () -> Void
    @State private var name: String
    @State private var endpoint: String
    @State private var signingKey: String
    @State private var route: DropRoute
    @State private var showKey = false
    @State private var message: String?

    @MainActor
    init(prefs: DropPreferences, id: UUID?, done: @escaping () -> Void) {
        self.prefs = prefs
        self.id = id
        self.done = done
        let hook = prefs.webhookConnections.first { $0.id == id }
        let settings = id.flatMap { prefs.webhookSettings(for: $0) }
        _name = State(initialValue: hook.map { $0.name.isEmpty ? $0.route.label : $0.name } ?? "")
        _endpoint = State(initialValue: settings?.endpoint ?? "")
        _signingKey = State(initialValue: settings?.signingKey ?? "")
        _route = State(initialValue: hook?.route ?? .auto)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(id == nil ? "Add a Webhook" : "Edit Webhook")
                .font(.system(size: 15, weight: .semibold))
            VStack(alignment: .leading, spacing: 5) {
                Text("Name")
                TextField("Receipts", text: $name)
                Text("Upload URL").padding(.top, 4)
                TextField("https://example.com/drops", text: $endpoint)
                Text("Signing key").padding(.top, 4)
                HStack {
                    if showKey {
                        TextField("Optional shared secret", text: $signingKey)
                    } else {
                        SecureField("Optional shared secret", text: $signingKey)
                    }
                    Button { showKey.toggle() } label: {
                        Image(systemName: showKey ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showKey ? "Hide signing key" : "Show signing key")
                }
                Picker("Route header", selection: $route) {
                    ForEach(DropRoute.allCases) { route in
                        Text(route == .auto ? "None" : route.label).tag(route)
                    }
                }
                .padding(.top, 6)
            }
            .textFieldStyle(.roundedBorder)
            .disableAutocorrection(true)
            .font(.system(size: 12))
            Text("Dropmunk sends the file as the POST body. Add a signing key if your server verifies HMAC signatures. Only set a route if it uses X-Drop-Route.")
                .foregroundStyle(PopoverTheme.textValue)
                .font(.system(size: 11))
                .fixedSize(horizontal: false, vertical: true)
            if let message {
                Text(message).foregroundStyle(PopoverTheme.guideAmber).font(.system(size: 11))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Cancel", action: done).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save") {
                    do {
                        try prefs.saveWebhook(id: id, name: name, endpoint: endpoint, signingKey: signingKey, route: route)
                        done()
                    } catch { message = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || endpoint.isEmpty)
            }
        }
        .controlSize(.regular)
        .onReceive(NotificationCenter.default.publisher(for: NSPopover.didCloseNotification)) { _ in showKey = false }
    }
}
