import AppKit
import SwiftUI
import OSDropCore

struct DropDetailsPane: View {
    @ObservedObject var controller: SettingsController
    let record: DropRecord
    var board: NSPasteboard = .general
    let back: () -> Void

    @State private var localFile: URL?

    var body: some View {
        VStack(spacing: 10) {
            Text("Drop details")
                .font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity)
                .frame(height: 24)
                .overlay(alignment: .leading) {
                    Button(action: back) {
                        Label("Drops", systemImage: "chevron.left")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(DropmunkBrand.quiet)
                            .frame(height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("Back to Drops")
                }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    fileSummary
                    metadata
                    if record.status == .failed {
                        failure
                    } else if record.status == .delivered, record.authMode == .s3 {
                        S3ShareActions(prefs: controller.preferences, record: record, board: board)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 10)
            }
        }
        .padding(.horizontal, PopoverTheme.horizontalInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: record.status) {
            // Image-only drops lose their saved copy after delivery. Recheck on retry.
            localFile = nil
            let file = await Self.existingFile(record.sourcePath)
            if !Task.isCancelled { localFile = file }
        }
    }

    private static func existingFile(_ path: String?) async -> URL? {
        guard let path, path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    private var fileSummary: some View {
        HStack(spacing: 9) {
            DropFileBadge(fileExtension: record.fileExtension)
            VStack(alignment: .leading, spacing: 4) {
                Text(record.filename)
                    .font(.system(size: 13, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                HStack(spacing: 5) {
                    switch record.status {
                    case .delivered:
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text("Delivered")
                    case .uploading:
                        ProgressView().controlSize(.mini)
                        Text("Uploading")
                    case .failed:
                        Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                        Text("Failed")
                    }
                    if record.byteSize >= 0 {
                        Text("·")
                        Text(record.formattedSize)
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(PopoverTheme.textValue)
            }
            Spacer(minLength: 0)
            if let localFile {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([localFile])
                } label: {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(DropmunkBrand.quiet)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(DropActionStyle())
                .help("Show in Finder")
                .accessibilityLabel("Show in Finder")
            }
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 2)
    }

    private var metadata: some View {
        MacGroupedCard {
            VStack(spacing: 0) {
                detail("Dropped", record.timestamp.formatted(date: .abbreviated, time: .standard))
                Divider()
                detail("Destination", record.routeLabel)
                if let source = record.sourceLabel, !source.isEmpty {
                    Divider()
                    detail(sourceTitle, source)
                }
                if record.authMode == .customWebhook, let route = record.routeHeader, !route.isEmpty {
                    Divider()
                    detail("Route", route)
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private var sourceTitle: String {
        switch record.authMode {
        case .laravelOS: return "Server"
        case .customWebhook: return "Webhook"
        case .s3: return "Bucket"
        case nil: return "Connection"
        }
    }

    private func detail(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).foregroundStyle(PopoverTheme.textValue).fixedSize()
            Spacer(minLength: 0)
            Text(value)
                .foregroundStyle(PopoverTheme.textPrimary)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .font(.system(size: 11.5))
        .padding(.vertical, 6)
    }

    private var failure: some View {
        MacGroupedCard {
            VStack(alignment: .leading, spacing: 10) {
                Text(record.statusDetail ?? "The drop couldn’t be delivered.")
                    .foregroundStyle(PopoverTheme.guideAmber)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if record.sourcePath != nil {
                    Button {
                        controller.requestRetry(record)
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                            .fontWeight(.medium)
                            .foregroundStyle(DropmunkBrand.quiet)
                            .padding(.vertical, 4)
                            .padding(.horizontal, 8)
                            .background(DropmunkBrand.quiet.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(DropActionStyle())
                    .disabled(controller.installingUpdate)
                }
            }
            .font(.system(size: 12))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
    }
}
