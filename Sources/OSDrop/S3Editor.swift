import SwiftUI
import OSDropCore

struct S3Editor: View {
    let prefs: DropPreferences
    let id: UUID?
    let done: () -> Void
    @State private var name: String
    @State private var draft: S3Settings
    @State private var message: String?
    @FocusState private var editingEndpoint: Bool

    @MainActor
    init(prefs: DropPreferences, source: UUID?, duplicate: Bool, done: @escaping () -> Void) {
        self.prefs = prefs
        id = duplicate ? nil : source
        self.done = done
        let existing = prefs.s3Connections.first { $0.id == source }
        _name = State(initialValue: duplicate ? "" : existing?.name ?? "")
        _draft = State(initialValue: source.flatMap { prefs.s3Settings(for: $0) } ?? S3Settings())
    }

    var body: some View {
        let resolved = (try? draft.resolvingR2Endpoint()) ?? draft
        VStack(alignment: .leading, spacing: 10) {
            Text(id == nil ? "Add S3 Storage" : "Edit S3 Storage")
                .font(.system(size: 15, weight: .semibold))
            MacGroupedCard {
                VStack(spacing: 7) {
                    row("Name") { TextField("Screenshots", text: $name) }
                    row("Provider") {
                        Picker("Provider", selection: $draft.provider) {
                            ForEach(S3Provider.allCases, id: \.self) { Text($0.label).tag($0) }
                        }.labelsHidden()
                    }
                    if [.r2, .minio, .custom].contains(draft.provider) {
                        row("Endpoint") {
                            TextField(draft.provider == .r2 ? "https://…r2.cloudflarestorage.com" : "https://s3.example.com",
                                      text: $draft.endpoint)
                                .focused($editingEndpoint)
                                .onChange(of: draft.endpoint) { old, new in
                                    // Split a pasted URL immediately. Let someone typing a bucket finish first.
                                    if new.count > old.count + 1 { applyEndpoint(resolved) }
                                }
                                .onChange(of: editingEndpoint) { _, editing in
                                    if !editing { applyEndpoint(resolved) }
                                }
                        }
                    }
                    if draft.provider == .custom {
                        row("Addressing") { Toggle("Bucket in hostname", isOn: $draft.virtualHosted) }
                    }
                    if draft.provider != .r2 {
                        row("Region") { TextField(draft.provider.defaultRegion, text: $draft.region) }
                    }
                    row("Bucket") { TextField("my-files", text: $draft.bucket) }
                        .onChange(of: draft.bucket) { _, bucket in
                            if bucket.isEmpty { applyEndpoint(resolved) }
                        }
                    row("Access key") { TextField("Access key ID", text: $draft.accessKey) }
                    row("Secret key") { SecureField("Secret access key", text: $draft.secretKey) }
                }
                .padding(10)
            }
            MacGroupedCard {
                VStack(alignment: .leading, spacing: 7) {
                    row("Folder") { TextField("Optional, e.g. screenshots/", text: $draft.prefix) }
                    row("Filename") {
                        Picker("Filename", selection: $draft.filename) {
                            ForEach(S3Filename.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                        }.labelsHidden()
                    }
                    if draft.filename == .original {
                        hint("Use unique names. Providers that ignore conditional writes may replace an existing file.")
                    }
                    row("After upload") {
                        Picker("After upload", selection: $draft.afterUpload) {
                            ForEach(S3Copy.allCases, id: \.self) { Text($0.label).tag($0) }
                        }.labelsHidden()
                    }
                    if draft.afterUpload == .temporary {
                        row("Expires in") {
                            Picker("Expires in", selection: $draft.expiry) {
                                ForEach(S3Expiry.allCases, id: \.self) { Text($0.label).tag($0) }
                            }.labelsHidden()
                        }
                        hint("Use a private bucket with read access. Anyone with the link can download until it expires. The file stays in the bucket.")
                    } else if draft.afterUpload == .publicLink {
                        row("Public URL") { TextField("https://files.example.com", text: $draft.publicBase) }
                        hint("Enter the public URL for the bucket root. Dropmunk appends the folder and filename. Your bucket must already allow public reads.")
                    } else {
                        hint("Bucket permissions control who can read files. Dropmunk leaves them unchanged.")
                    }
                }
                .padding(10)
            }
            if let message {
                Text(message).foregroundStyle(PopoverTheme.guideAmber).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Cancel", action: done).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save") {
                    do {
                        try prefs.saveS3(id: id, name: name, settings: draft.resolvingR2Endpoint())
                        done()
                    } catch { message = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || resolved.bucket.isEmpty ||
                          draft.accessKey.isEmpty || draft.secretKey.isEmpty)
            }
            .controlSize(.regular)
        }
        .textFieldStyle(.roundedBorder)
        .disableAutocorrection(true)
        .font(.system(size: 12))
        .onChange(of: draft.provider) { _, provider in
            draft.region = provider.defaultRegion
            draft.endpoint = ""
            draft.virtualHosted = false
            draft.accessKey = ""
            draft.secretKey = ""
        }
    }

    private func applyEndpoint(_ settings: S3Settings) {
        guard settings.endpoint != draft.endpoint else { return }
        draft.endpoint = settings.endpoint
        draft.bucket = settings.bucket
        message = nil
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 6) {
            Text(title).frame(width: 82, alignment: .leading)
            content().frame(maxWidth: .infinity, alignment: .leading).accessibilityLabel(title)
        }
    }

    private func hint(_ string: String) -> some View {
        Text(string).font(.system(size: 11)).foregroundStyle(PopoverTheme.textValue)
            .fixedSize(horizontal: false, vertical: true)
    }
}
