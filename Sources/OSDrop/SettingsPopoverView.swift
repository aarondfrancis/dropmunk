import AppKit
import ServiceManagement
import SwiftUI
import OSDropCore

// MARK: - Design Tokens

enum PopoverTheme {
    static let width: CGFloat = 356
    static let height: CGFloat = 544
    static let horizontalInset: CGFloat = 14

    static let surface = DropmunkBrand.midnight
    private static let moonlight = Color(red: 150 / 255, green: 175 / 255, blue: 235 / 255)
    static let cardFill = moonlight.opacity(0.08)
    static let cardBorder = moonlight.opacity(0.14)
    static let hairline = moonlight.opacity(0.16)
    static let footerDivider = moonlight.opacity(0.14)

    static let textPrimary = Color.white.opacity(0.92)
    static let textRow = Color.white.opacity(0.88)
    static let textSecondary = DropmunkBrand.quiet.opacity(0.73)
    static let textValue = DropmunkBrand.quiet.opacity(0.86)
    static let textSubtle = DropmunkBrand.quiet.opacity(0.66)
    static let textFooter = DropmunkBrand.quiet.opacity(0.68)

    static let guideAmber = Color(red: 240 / 255, green: 176 / 255, blue: 58 / 255)
}

// MARK: - Main Popover Shell

struct SettingsPopoverView: View {
    @ObservedObject var controller: SettingsController
    @ObservedObject var prefs: DropPreferences
    @ObservedObject private var well: DisplayWell

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmClearSavedCopies = false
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
                                Text("Dropmunk will try reading the history again. If it is damaged, Dropmunk will save a backup and start a new history. Saved images will be kept.")
                            }
                    }
                }
                .padding(.horizontal, PopoverTheme.horizontalInset)
            }

            Group {
                switch controller.selectedTab {
                case .destination:
                    DestinationsPane(controller: controller, prefs: prefs)
                case .recent:
                    recentDropsPane
                        .alert(item: $controller.retryConfirmation) { confirmation in
                            Alert(
                                title: Text("Send “\(confirmation.record.filename)” to the Inbox?"),
                                message: Text("Dropmunk didn’t save the original account for this file. Confirm the destination before sending.\n\n\(confirmation.email)\n\(confirmation.workspace) · \(confirmation.server)"),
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
        .tint(DropmunkBrand.quiet)
        .focusEffectDisabled(!controller.showsFocusRings)
        .preferredColorScheme(.dark)
    }

    // MARK: - Header & Segmented Tabs

    private var header: some View {
        let needsSignIn = controller.sessionIssue?.blocksUpload == true
        return HStack(spacing: 8) {
            DropmunkMark.silhouette
                .foregroundStyle(DropmunkBrand.quiet)
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)

            Text("Dropmunk")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.90))
                .fixedSize()

            Spacer()

            HStack(spacing: 6) {
                Circle()
                    .fill(needsSignIn ? PopoverTheme.guideAmber : (prefs.isConfigured ? Color.green : Color.white.opacity(0.28)))
                    .frame(width: 6, height: 6)
                Text(needsSignIn ? "Sign-in required" : (prefs.isConfigured ? prefs.activeDestinationLabel + " · " + prefs.endpointHostLabel : "No default"))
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
            style: .topBar,
            name: "Settings sections"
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
                        .fill(DropmunkBrand.amber)
                        .frame(width: 5, height: 5)
                        .accessibilityElement()
                        .accessibilityLabel("Update available")
                }
            }
        }
        .padding(.horizontal, PopoverTheme.horizontalInset)
        .padding(.bottom, 14)
    }

    // MARK: - Drops Pane

    private var recentDropsPane: some View {
        let selected = controller.selectedDrop
        return ZStack(alignment: .top) {
            // Keep the scroll view mounted so Back restores the exact position.
            dropHistory
                .offset(x: selected == nil ? 0 : -PopoverTheme.width)
                .disabled(selected != nil)
                .allowsHitTesting(selected == nil)
                .accessibilityHidden(selected != nil)

            if let selected {
                DropDetailsPane(controller: controller, record: selected) { showDropDetails(nil) }
                    .id(selected.id)
                    .transition(.move(edge: .trailing))
            }
        }
        .clipped()
        .onChange(of: selected?.id) { _, id in
            if id == nil, controller.selectedDropID != nil { controller.selectedDropID = nil }
        }
    }

    @MainActor
    private func showDropDetails(_ id: UUID?) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            controller.selectedDropID = id
        }
    }

    private var dropHistory: some View {
        Group {
            if prefs.recentDrops.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Spacer(minLength: 0)

                    DropmunkPortrait()
                        .frame(height: 176)
                        .background(DropmunkBrand.backdrop)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                    VStack(alignment: .leading, spacing: 3) {
                        Text("No drops yet")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(PopoverTheme.textPrimary)
                        Text("Drag a file, folder, or image onto the chipmunk on your desktop. You’ll see each drop here.")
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
                            if let summary = prefs.failedDropSummary {
                                Text(summary).font(.caption).foregroundStyle(PopoverTheme.textSecondary)
                            }
                            Spacer()
                            Button("Clear History") {
                                if prefs.recentDrops.contains(where: { prefs.savedRetryPayload(for: $0) != nil }) {
                                    confirmClearSavedCopies = true
                                } else {
                                    prefs.clearHistory()
                                }
                            }
                            .alert("Clear history and saved copies?", isPresented: $confirmClearSavedCopies) {
                                Button("Cancel", role: .cancel) {}
                                Button("Clear History", role: .destructive) { prefs.clearHistory() }
                            } message: {
                                Text("This deletes the saved images and ZIPs for failed drops. Active drops and original files are kept.")
                            }
                            .disabled(!prefs.recentDrops.contains { $0.status != .uploading })
                            .help("Clear completed and failed drops, including saved retry copies")
                            .buttonStyle(.plain)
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
        let canRetry = drop.status == .failed && drop.sourcePath != nil
        return Button { showDropDetails(drop.id) } label: {
            HStack(spacing: 8) {
                DropFileBadge(fileExtension: drop.fileExtension)

                VStack(alignment: .leading, spacing: 2) {
                    Text(drop.filename)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(PopoverTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text([drop.routeLabel, drop.sourceLabel].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 11))
                        .foregroundStyle(PopoverTheme.textValue)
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

                Spacer(minLength: 0)
                switch drop.status {
                case .failed:
                    if canRetry {
                        // Reserve space for the separate Retry button over this row.
                        Color.clear.frame(width: 44, height: 24)
                    } else {
                        Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                    }
                case .uploading:
                    ProgressView().controlSize(.small)
                case .delivered:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Color.green.opacity(0.85))
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(PopoverTheme.textSubtle)
                    .frame(width: 8)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(DropActionStyle())
        .accessibilityHint("Show drop details")
        .overlay(alignment: .trailing) {
            if canRetry {
                Button { controller.requestRetry(drop) } label: {
                    Text("Retry")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DropmunkBrand.quiet)
                        .frame(width: 44, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(DropActionStyle())
                .disabled(controller.installingUpdate)
                .help(drop.statusDetail ?? "Retry this drop")
                .padding(.trailing, 26)
            }
        }
        .contextMenu {
            if let image = prefs.savedRetryPayload(for: drop) {
                Button("Show Saved Copy in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([image])
                }
            }
        }
    }

    // MARK: - Appearance Pane

    private var blendDescription: String {
        if prefs.backdropMode == .glass {
            return prefs.showBlendMigrationNotice
                ? "Glass replaces screen snapshots. Wallpaper now uses a static image."
                : "See through the well as windows move behind it."
        }
        if well.wallpaperState == .unavailable {
            return "Using Glass. No matching static wallpaper is available on this display."
        }
        return "Bends the wallpaper at rest. Uses Glass while floating."
    }

    private var appearancePane: some View {
        let position = prefs.position(displayID: well.displayID, screenFrame: well.screen.frame)
        return ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                AppearanceDesktopPreview(
                    corner: position.corner,
                    isCustomPosition: position.offset != nil,
                    widgetSize: prefs.widgetSize,
                    depth: prefs.gravity,
                    cornerInset: prefs.cornerInset
                ) { selectedCorner in
                    prefs.selectCorner(selectedCorner, displayID: well.displayID)
                    controller.onCornerChanged?()
                }

                MacGroupedCard {
                    VStack(spacing: 0) {
                        // Blend
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 10) {
                                Text("Blend")
                                    .font(.system(size: 13))
                                    .foregroundStyle(PopoverTheme.textRow)
                                    .frame(width: 86, alignment: .leading)

                                MacSegmentedControl(
                                    items: BackdropMode.allCases,
                                    selection: $prefs.backdropMode,
                                    style: .control,
                                    name: "Blend"
                                ) { mode in
                                    Text(mode.title)
                                }
                                .onChange(of: prefs.backdropMode) { _, _ in
                                    prefs.dismissBlendMigrationNotice()
                                    controller.onBackdropModeChanged?()
                                }
                            }
                            .frame(height: 22)

                            Text(blendDescription)
                                .font(.system(size: 11))
                                .foregroundStyle(PopoverTheme.textSubtle)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.leading, 96)
                                .padding(.top, 4)

                            if prefs.backdropMode == .wallpaper && well.wallpaperState == .unavailable {
                                Button("Retry Wallpaper") { controller.onRetryWallpaper?(well) }
                                    .buttonStyle(.plain)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(DropmunkBrand.quiet)
                                    .padding(.leading, 96)
                                    .padding(.top, 3)
                            }
                        }
                        .onDisappear { prefs.dismissBlendMigrationNotice() }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)

                        rowDivider

                        Toggle(isOn: Binding(
                            get: { prefs.windowLayer == .autoFloat },
                            set: { prefs.windowLayer = $0 ? .autoFloat : .desktop }
                        )) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Float when dragging")
                                    .font(.system(size: 13))
                                    .foregroundStyle(PopoverTheme.textRow)
                                Text("Bring Dropmunk above your windows when dragging files.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(PopoverTheme.textSubtle)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .toggleStyle(.switch)
                        .tint(DropmunkBrand.control)
                        .controlSize(.small)
                        .accessibilityLabel("Float when dragging")
                        .onChange(of: prefs.windowLayer) { _, _ in
                            controller.onWindowLayerChanged?()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)

                        rowDivider

                        // Size slider row
                        sliderRow(
                            title: "Size",
                            value: $prefs.widgetSize,
                            range: DropPreferences.widgetSizeRange,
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
                            range: DropPreferences.cornerInsetRange,
                            step: 1,
                            formatted: "\(Int(prefs.cornerInset)) pt",
                            isApplied: position.offset == nil
                        ) {
                            if position.offset != nil {
                                prefs.selectCorner(position.corner, displayID: well.displayID)
                            }
                            controller.onLayoutChanged?()
                        }

                        rowDivider

                        sliderRow(
                            title: "Depth",
                            value: $prefs.gravity,
                            range: DropPreferences.depthRange,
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

                // System settings
                MacGroupedCard {
                    VStack(spacing: 0) {
                        HStack {
                            Text("Chewing Sounds")
                                .font(.system(size: 13))
                                .foregroundStyle(PopoverTheme.textRow)
                                .accessibilityHidden(true)
                            Spacer()
                            Toggle("Chewing Sounds", isOn: $prefs.chewingSounds)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .tint(DropmunkBrand.control)
                                .controlSize(.small)
                                .onChange(of: prefs.chewingSounds) { _, _ in
                                    controller.onRendererSettingsChanged?()
                                }
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 32)

                        rowDivider

                        HStack {
                            Text("Show Menu Bar Icon")
                                .font(.system(size: 13))
                                .foregroundStyle(PopoverTheme.textRow)
                                .accessibilityHidden(true)
                            Spacer()
                            Toggle("Show Menu Bar Icon", isOn: $prefs.showMenuBarIcon)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .tint(DropmunkBrand.control)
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
                                    .accessibilityHidden(true)
                                Spacer()
                                Toggle("Launch at Login", isOn: Binding(
                                    get: { controller.launchAtLogin },
                                    set: { controller.setLaunchAtLogin($0) }
                                ))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .tint(DropmunkBrand.control)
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
                            DropmunkMark.silhouette
                                .foregroundStyle(DropmunkBrand.quiet)
                                .frame(width: 31, height: 31)
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text("Dropmunk")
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
                                            Text(controller.quittingAfterUpdate ? "Finishing update, then quitting…" :
                                                 controller.installingUpdate ? "Installing…" : "Install v\(targetVer) & Relaunch")
                                                .font(.system(size: 12.5, weight: .semibold))
                                                .foregroundStyle(DropmunkBrand.onAmber)
                                                .frame(maxWidth: .infinity)
                                                .frame(height: 26)
                                                .background(
                                                    RoundedRectangle(cornerRadius: 6)
                                                        .fill(DropmunkBrand.amber)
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
                                        .disabled(controller.installingUpdate || controller.checkingForUpdates)

                                        if controller.updateInfo?.dmgURL != nil {
                                            Button("DMG") {
                                                controller.openUpdateDMG()
                                            }
                                            .buttonStyle(.plain)
                                            .font(.system(size: 12))
                                            .foregroundStyle(DropmunkBrand.quiet)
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
                        if let url = URL(string: AppUpdater.repositoryURL + "/releases") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(DropmunkBrand.quiet)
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
                        .fill(DropmunkBrand.amber)
                        .frame(width: 6, height: 6)
                    Text("v\(newVer) is available")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DropmunkBrand.quiet)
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
        isApplied: Bool = true,
        onChange: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(PopoverTheme.textRow)
                .frame(width: 86, alignment: .leading)
                .accessibilityHidden(true)

            MacSlider(title: title, formatted: isApplied ? formatted : "Custom position", value: value, range: range, step: step, isApplied: isApplied, onChange: onChange)

            Text(isApplied ? formatted : "—")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(PopoverTheme.textValue)
                .frame(width: 40, alignment: .trailing)
                .accessibilityHidden(true)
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
                if controller.selectedTab == .recent {
                    Button("Choose Files…") { controller.onChooseFiles?() }
                        .keyboardShortcut("o")
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(PopoverTheme.textPrimary)
                        .disabled(controller.installingUpdate)
                } else {
                    Text("Drag the well anywhere to move it")
                        .font(.system(size: 11))
                        .foregroundStyle(PopoverTheme.textValue)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button("Quit") {
                    controller.onQuit?()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(Color.white.opacity(0.75))
            }
            .padding(.horizontal, PopoverTheme.horizontalInset)
            .frame(height: 35)
        }
    }
}

struct DropActionStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(.white.opacity(configuration.isPressed ? 0.12 : hovering ? 0.06 : 0),
                        in: RoundedRectangle(cornerRadius: 7))
            .onHover { hovering = $0 }
    }
}

struct DropFileBadge: View {
    let fileExtension: String

    var body: some View {
        Text(fileExtension.uppercased().prefix(4))
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 4.5).fill(badgeColor(for: fileExtension)))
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

struct MacGroupedCard<Content: View>: View {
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

struct MacSegmentedControl<Item: Identifiable & Equatable, Label: View>: View {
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
    let name: String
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
                        .contentShape(.focusEffect, RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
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
        .accessibilityElement(children: .contain)
        .accessibilityLabel(name)
    }
}

struct MacSlider: View {
    let title: String
    let formatted: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let isApplied: Bool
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
                    .fill(DropmunkBrand.control)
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
                        set(rawVal)
                    }
            )
        }
        .frame(height: 20)
        // Like a native slider, take focus only when keyboard navigation is on.
        .focusable(interactions: .activate)
        .onKeyPress(keys: [.leftArrow, .downArrow, .rightArrow, .upArrow], phases: [.down, .repeat]) { press in
            move(by: press.key == .rightArrow || press.key == .upArrow ? 1 : -1)
            return .handled
        }
        .accessibilityRepresentation {
            Slider(value: Binding(get: { value }, set: { set($0) }), in: range) { Text(title) }
                .accessibilityValue(formatted)
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: move(by: 1)
                    case .decrement: move(by: -1)
                    @unknown default: break
                    }
                }
        }
    }

    func move(by steps: Double) { set(value + steps * step) }

    private func set(_ raw: Double) {
        let snapped = (raw / step).rounded() * step
        let clamped = min(range.upperBound, max(range.lowerBound, snapped))
        // Setting the current inset also snaps a manually placed well.
        guard !isApplied || abs(clamped - value) > 1e-6 else { return }
        value = clamped
        onChange()
    }
}

// MARK: - Interactive Appearance Desktop Preview (frame:wz9hd2qh46)

private struct AppearanceDesktopPreview: View {
    let corner: DropCorner
    let isCustomPosition: Bool
    let widgetSize: Double
    let depth: Double
    let cornerInset: Double
    let onSelectCorner: (DropCorner) -> Void

    private let canvasHeight: CGFloat = 132
    private let menuBarHeight: CGFloat = 10

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height

                let sizes = DropPreferences.widgetSizeRange
                let fraction = (widgetSize - sizes.lowerBound) / (sizes.upperBound - sizes.lowerBound)
                let wellD = CGFloat(24 + fraction * 36)
                // Leave room around the ears for the dashed snap target.
                let ringD = wellD * 1.16 + 3
                let margin = isCustomPosition ? (ringD - wellD) / 2 + 1 : 4
                let insetPx = margin + (22 - margin) * CGFloat(cornerInset / DropPreferences.cornerInsetRange.upperBound)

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

                    Group {
                        // An inset only describes a snapped well.
                        if !isCustomPosition {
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

                            Text("\(Int(cornerInset)) pt")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(PopoverTheme.guideAmber)
                                .offset(
                                    x: corner.isRight ? max(10, wellX - 30) : min(w - 40, wellX + wellD + 6),
                                    y: corner.isTop ? max(12, wellY - 10) : min(h - 14, wellY + wellD - 2)
                                )
                        }

                        DropmunkMark.silhouette
                            .foregroundStyle(LinearGradient(
                                colors: [Color.black.opacity(0.38), Color.white.opacity(0.59)],
                                startPoint: .topLeading, endPoint: .bottomTrailing
                            ))
                            .overlay {
                                DropmunkMark().stroke(LinearGradient(
                                    colors: [.black.opacity(0.50), .white.opacity(0.86)],
                                    startPoint: .topLeading, endPoint: .bottomTrailing
                                ), lineWidth: 0.85)
                            }
                            .frame(width: wellD, height: wellD)
                            .opacity(0.35 + 0.65 * min(1, depth / 0.4))
                            .offset(x: wellX, y: wellY)
                            .allowsHitTesting(false)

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
                    .accessibilityHidden(true)

                    // For a custom position, wrap its nearest snap target around the preview.
                    ForEach(DropCorner.allCases) { targetCorner in
                        let current = targetCorner == corner
                        if !current || isCustomPosition {
                            let cx = current ? wellX + wellD / 2 : (targetCorner.isRight ? w - 21 : 21)
                            let cy = current ? wellY + wellD / 2 : (targetCorner.isTop ? 31 : h - 19)
                            CornerTargetButton(label: targetCorner.sentenceLabel, diameter: current ? ringD : 18) {
                                onSelectCorner(targetCorner)
                            }
                            .position(x: cx, y: cy)
                        }
                    }
                }
            }
            .frame(height: canvasHeight)
            .clipped()

            // Position caption
            HStack {
                Text(isCustomPosition ? "Custom position" : corner.sentenceLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.85))
                Spacer()
                if isCustomPosition {
                    Button("Snap to \(corner.sentenceLabel.lowercased())") {
                        onSelectCorner(corner)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DropmunkBrand.quiet)
                }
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
    let diameter: CGFloat
    let action: () -> Void
    @State private var hovered = false
    @State private var pushedCursor = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(Color.white.opacity(hovered ? 0.12 : 0.001))
                    .frame(width: diameter + 6, height: diameter + 6)
                Circle()
                    .stroke(
                        Color.white.opacity(hovered ? 0.72 : 0.32),
                        style: StrokeStyle(lineWidth: hovered ? 1.25 : 1, dash: [3, 2.5])
                    )
                    .frame(width: diameter, height: diameter)
            }
            .frame(width: max(36, diameter), height: max(36, diameter))
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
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
        .accessibilityLabel("Move to \(label)")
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
        .tint(DropmunkBrand.quiet)
        .textSelection(.enabled)
    }

    private func inlineText(_ raw: String) -> Text {
        // Turn bare https:// URLs into markdown links so AttributedString makes them clickable.
        let linked = Self.autolinkBareURLs(in: raw)
        if var attr = try? AttributedString(
            markdown: linked,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            // The quiet link color is close to body text, so underline links too.
            for (link, range) in attr.runs[AttributeScopes.FoundationAttributes.LinkAttribute.self] where link != nil {
                attr[range][AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] = .single
            }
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
            // Published release notes can still link to the original repository name.
            let prefixes = [AppUpdater.repositoryURL + "/", "https://github.com/aarondfrancis/os-drop/"]
            let shortLabel = prefixes.first(where: url.hasPrefix).map { String(url.dropFirst($0.count)) } ?? url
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
                    .tint(DropmunkBrand.amber)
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
                        .fill(DropmunkBrand.amber)
                        .frame(width: geometry.size.width * (configuration.fractionCompleted ?? 0))
                }
        }
        .frame(height: 4)
        .transaction { $0.animation = nil }
    }
}
