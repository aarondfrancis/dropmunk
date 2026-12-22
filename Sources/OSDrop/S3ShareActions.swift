import SwiftUI
import OSDropCore

extension S3Expiry {
    var shortLabel: String {
        switch self {
        case .quarterHour: return "15 min"
        case .hour: return "1 hr"
        case .sixHours: return "6 hr"
        case .day: return "24 hr"
        case .week: return "7 days"
        }
    }
}

struct S3ShareActions: View {
    @ObservedObject var prefs: DropPreferences
    let record: DropRecord
    var board: NSPasteboard = .general

    private struct Confirmation {
        let id = UUID()
        let action: S3Copy
        let expiry: S3Expiry?
        let message: String
    }

    @State private var copied: Confirmation?
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let settings = prefs.storageForDeliveredDrop(record), let key = record.objectKey {
                let hasPublicLink = settings.afterUpload == .publicLink
                MacGroupedCard {
                    VStack(spacing: 0) {
                        if hasPublicLink {
                            copyRow(.publicLink, icon: "globe", detail: settings.publicBase)
                            Divider().padding(.horizontal, 12)
                        }
                        copyRow(.path, icon: "folder", detail: "s3://\(settings.bucket)/\(key)")
                    }
                }
                temporaryLinks(publicLink: hasPublicLink)
                if let errorMessage { notice(errorMessage) }
            } else {
                notice("The original S3 destination is unavailable. Check Destinations to restore access.")
            }
        }
        .task(id: copied?.id) {
            guard copied != nil else { return }
            do { try await Task.sleep(for: .seconds(1.6)) } catch { return }
            copied = nil
        }
    }

    private func copyRow(_ action: S3Copy, icon: String, detail: String) -> some View {
        let success = copied?.action == action
        return Button { copy(action) } label: {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .foregroundStyle(DropmunkBrand.quiet)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 3) {
                    Text(heading(for: action))
                        .font(.system(size: 12.5, weight: .medium))
                    Text(detail)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(PopoverTheme.textValue)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: success ? "checkmark.circle.fill" : "doc.on.doc")
                    .foregroundStyle(success ? Color.green : PopoverTheme.textValue)
                    .frame(width: 16)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(DropActionStyle())
        .help(detail)
    }

    private func temporaryLinks(publicLink: Bool) -> some View {
        MacGroupedCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "clock")
                        .foregroundStyle(DropmunkBrand.quiet)
                        .frame(width: 18)
                    Text(heading(for: .temporary))
                        .font(.system(size: 12.5, weight: .medium))
                }
                HStack(spacing: 6) {
                    ForEach(S3Expiry.allCases, id: \.self) { duration in
                        let success = copied?.expiry == duration
                        Button { copy(.temporary, expiry: duration) } label: {
                            Text(duration.shortLabel)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(success ? Color.green : DropmunkBrand.quiet)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity)
                                .frame(height: 28)
                                .background((success ? Color.green : DropmunkBrand.quiet).opacity(0.11),
                                            in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(DropActionStyle())
                        .accessibilityLabel("Copy link that expires in \(duration.label)")
                    }
                }
                Text(publicLink
                     ? "Only the temporary link expires. The public link will still work."
                     : "Anyone with the link can download the file until it expires. The file stays in your bucket.")
                    .font(.system(size: 11))
                    .foregroundStyle(PopoverTheme.textValue)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
    }

    private func heading(for action: S3Copy) -> String {
        guard let copied, copied.action == action else { return action.label }
        return copied.message
    }

    private func notice(_ message: String) -> some View {
        Text(message).font(.system(size: 11.5)).foregroundStyle(PopoverTheme.guideAmber)
            .fixedSize(horizontal: false, vertical: true)
    }

    @MainActor
    private func copy(_ action: S3Copy, expiry: S3Expiry? = nil) {
        do {
            let label = try S3Clipboard.copyDelivered(record, from: prefs, action: action, expiry: expiry, to: board)
            errorMessage = nil
            copied = Confirmation(action: action, expiry: expiry,
                                  message: expiry.map { "\(label) · Expires in \($0.label)" } ?? label)
        } catch {
            copied = nil
            errorMessage = error.localizedDescription
        }
    }
}
