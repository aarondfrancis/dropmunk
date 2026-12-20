import Foundation

public struct HandshakeResult: Equatable, Sendable {
    public let ok: Bool
    public let statusCode: Int?
    public let latencyMs: Int
    public let message: String

    public init(ok: Bool, statusCode: Int?, latencyMs: Int, message: String) {
        self.ok = ok
        self.statusCode = statusCode
        self.latencyMs = latencyMs
        self.message = message
    }
}

public struct UploadResponse: Equatable, Sendable {
    public let statusCode: Int
    public let webhookID: String
    public let sha256Hex: String
    public let byteCount: Int64
    public let displayFilename: String
    public let responseSnippet: String?

    public init(
        statusCode: Int,
        webhookID: String,
        sha256Hex: String,
        byteCount: Int64,
        displayFilename: String = "",
        responseSnippet: String? = nil
    ) {
        self.statusCode = statusCode
        self.webhookID = webhookID
        self.sha256Hex = sha256Hex
        self.byteCount = byteCount
        self.displayFilename = displayFilename
        self.responseSnippet = responseSnippet
    }
}

public enum UploadAuth: Equatable, Sendable {
    case bearer(String)
    case hmacSecret(String)
}

public enum DropUploadError: LocalizedError, Sendable {
    case invalidEndpoint
    case unauthorized(isOAuth: Bool)
    case archiveFailed(String)
    case httpFailure(Int, String)
    case transportFailure(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return "Sign in with Laravel OS (or configure an endpoint) in Settings."
        case .unauthorized(let isOAuth):
            return isOAuth
                ? "Session expired or revoked — sign in again in Settings."
                : "Rejected by webhook (HTTP 401) — verify your signing key."
        case .archiveFailed(let name):
            return "Could not archive folder \"\(name)\"."
        case .httpFailure(let code, let detail):
            return detail.isEmpty ? "Server returned HTTP \(code)" : "HTTP \(code): \(detail)"
        case .transportFailure(let msg):
            return msg
        case .cancelled:
            return "Upload was cancelled."
        }
    }
}

public final class DropUploader: NSObject, @unchecked Sendable {
    private let session: URLSession

    public init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 1800
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
        super.init()
    }

    /// Builds an authenticated URLRequest for uploading a file (Bearer OAuth or OS Drop HMAC-SHA256 webhook).
    public static func buildUploadRequest(
        endpoint: URL,
        fileURL: URL,
        displayFilename: String,
        auth: UploadAuth,
        routeHeader: String?
    ) throws -> (URLRequest, SignedPayloadMetadata) {
        let hmacKey: String
        switch auth {
        case .bearer: hmacKey = ""
        case .hmacSecret(let s): hmacKey = s
        }
        let meta = try WebhookSigner.signFile(at: fileURL, secret: hmacKey)
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue(WebhookSigner.mimeType(for: fileURL), forHTTPHeaderField: "Content-Type")
        request.setValue(WebhookSigner.encodeFilenameHeader(displayFilename), forHTTPHeaderField: "X-Drop-Filename")
        request.setValue(String(meta.byteCount), forHTTPHeaderField: "X-Drop-Size")
        request.setValue(meta.sha256Hex, forHTTPHeaderField: "X-Drop-SHA256")
        request.setValue("os-drop/\(AppUpdater.bundleShortVersion())", forHTTPHeaderField: "User-Agent")
        if let routeHeader, !routeHeader.isEmpty {
            request.setValue(routeHeader, forHTTPHeaderField: "X-Drop-Route")
        }
        switch auth {
        case .bearer(let token):
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        case .hmacSecret:
            request.setValue(meta.webhookID, forHTTPHeaderField: "Webhook-Id")
            request.setValue(meta.timestamp, forHTTPHeaderField: "Webhook-Timestamp")
            if let sig = meta.signature {
                request.setValue(sig, forHTTPHeaderField: "Webhook-Signature")
            }
        }
        return (request, meta)
    }

    /// Backwards-compatible webhook HMAC upload request builder.
    public static func buildUploadRequest(
        endpoint: URL,
        fileURL: URL,
        displayFilename: String,
        secret: String,
        route: DropRoute
    ) throws -> (URLRequest, SignedPayloadMetadata) {
        try buildUploadRequest(
            endpoint: endpoint,
            fileURL: fileURL,
            displayFilename: displayFilename,
            auth: .hmacSecret(secret),
            routeHeader: route.headerValue
        )
    }

    /// Streams an immutable snapshot of a file (or auto-zipped folder) with Bearer OAuth or HMAC authentication.
    public func uploadFile(
        at sourceURL: URL,
        displayFilenameOverride: String? = nil,
        endpointRaw: String,
        auth: UploadAuth,
        routeHeader: String?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> UploadResponse {
        guard let endpoint = WebhookSigner.validateEndpoint(endpointRaw) else {
            throw DropUploadError.invalidEndpoint
        }

        let staged = try await prepareImmutablePayload(for: sourceURL, displayFilenameOverride: displayFilenameOverride)
        defer {
            try? FileManager.default.removeItem(at: staged.stagingDir)
        }

        try Task.checkCancellation()

        let (request, meta) = try Self.buildUploadRequest(
            endpoint: endpoint,
            fileURL: staged.payloadURL,
            displayFilename: staged.displayName,
            auth: auth,
            routeHeader: routeHeader
        )

        let delegate = UploadProgressDelegate(onProgress: onProgress)
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.upload(for: request, fromFile: staged.payloadURL, delegate: delegate)
        } catch is CancellationError {
            throw DropUploadError.cancelled
        } catch {
            throw DropUploadError.transportFailure(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw DropUploadError.transportFailure("Unexpected server response")
        }

        if http.statusCode == 401 {
            let isOAuth: Bool
            if case .bearer = auth { isOAuth = true } else { isOAuth = false }
            throw DropUploadError.unauthorized(isOAuth: isOAuth)
        }

        let snippet = String(data: data.prefix(240), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard (200...299).contains(http.statusCode) else {
            throw DropUploadError.httpFailure(http.statusCode, snippet ?? "")
        }

        return UploadResponse(
            statusCode: http.statusCode,
            webhookID: meta.webhookID,
            sha256Hex: meta.sha256Hex,
            byteCount: meta.byteCount,
            displayFilename: staged.displayName,
            responseSnippet: snippet
        )
    }

    /// Backwards-compatible HMAC upload helper.
    public func uploadFile(
        at sourceURL: URL,
        endpointRaw: String,
        secret: String,
        route: DropRoute,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> UploadResponse {
        try await uploadFile(
            at: sourceURL,
            endpointRaw: endpointRaw,
            auth: .hmacSecret(secret),
            routeHeader: route.headerValue,
            onProgress: onProgress
        )
    }

    /// Sends a ping handshake using Bearer OAuth or HMAC signing to verify connectivity & auth.
    public func testHandshake(endpointRaw: String, auth: UploadAuth) async -> HandshakeResult {
        guard let endpoint = WebhookSigner.validateEndpoint(endpointRaw) else {
            return HandshakeResult(
                ok: false,
                statusCode: nil,
                latencyMs: 0,
                message: "Use https:// or http://localhost"
            )
        }

        let payload = Data("{\"ping\":true,\"client\":\"os-drop\"}".utf8)
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.httpBody = payload
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "X-Drop-Ping")

        switch auth {
        case .bearer(let token):
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        case .hmacSecret(let secret):
            let meta = WebhookSigner.sign(data: payload, secret: secret)
            request.setValue(meta.webhookID, forHTTPHeaderField: "Webhook-Id")
            request.setValue(meta.timestamp, forHTTPHeaderField: "Webhook-Timestamp")
            if let sig = meta.signature {
                request.setValue(sig, forHTTPHeaderField: "Webhook-Signature")
            }
        }

        let started = CFAbsoluteTimeGetCurrent()
        let noRedirectDelegate = UploadProgressDelegate(onProgress: { _ in })
        do {
            let (data, response) = try await session.data(for: request, delegate: noRedirectDelegate)
            let ms = max(1, Int(round((CFAbsoluteTimeGetCurrent() - started) * 1000)))
            guard let http = response as? HTTPURLResponse else {
                return HandshakeResult(ok: false, statusCode: nil, latencyMs: ms, message: "Invalid HTTP response")
            }
            if (200...299).contains(http.statusCode) {
                return HandshakeResult(
                    ok: true,
                    statusCode: http.statusCode,
                    latencyMs: ms,
                    message: "\(http.statusCode) OK · \(ms)ms"
                )
            }
            let body = String(data: data.prefix(120), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return HandshakeResult(
                ok: false,
                statusCode: http.statusCode,
                latencyMs: ms,
                message: body.isEmpty ? "HTTP \(http.statusCode) · \(ms)ms" : "HTTP \(http.statusCode): \(body)"
            )
        } catch {
            let ms = max(1, Int(round((CFAbsoluteTimeGetCurrent() - started) * 1000)))
            return HandshakeResult(
                ok: false,
                statusCode: nil,
                latencyMs: ms,
                message: error.localizedDescription
            )
        }
    }

    /// Backwards-compatible HMAC handshake helper.
    public func testHandshake(endpointRaw: String, secret: String) async -> HandshakeResult {
        await testHandshake(endpointRaw: endpointRaw, auth: .hmacSecret(secret))
    }

    private struct StagedPayload: Sendable {
        let payloadURL: URL
        let displayName: String
        let stagingDir: URL
    }

    /// Stages an immutable snapshot (APFS copy-on-write clone for files, or cancellation-aware zip for folders)
    /// so hashing/signing and URLSession upload always read the exact same bytes.
    private func prepareImmutablePayload(
        for url: URL,
        displayFilenameOverride: String?
    ) async throws -> StagedPayload {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw WebhookSignerError.unreadableFile(url)
        }

        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osdrop-stage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        if !isDir.boolValue {
            let displayName = displayFilenameOverride ?? url.lastPathComponent
            let snapshotURL = stagingDir.appendingPathComponent(url.lastPathComponent)
            do {
                try FileManager.default.copyItem(at: url, to: snapshotURL)
            } catch {
                try? FileManager.default.removeItem(at: stagingDir)
                throw WebhookSignerError.unreadableFile(url)
            }
            return StagedPayload(payloadURL: snapshotURL, displayName: displayName, stagingDir: stagingDir)
        }

        let baseName = displayFilenameOverride ?? url.lastPathComponent
        let zipName = baseName.hasSuffix(".zip") ? baseName : "\(baseName).zip"
        let tempZip = stagingDir.appendingPathComponent(zipName)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", url.path, tempZip.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        let exitStatus: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                proc.terminationHandler = { process in
                    cont.resume(returning: process.terminationStatus)
                }
                do {
                    try proc.run()
                } catch {
                    proc.terminationHandler = nil
                    cont.resume(throwing: error)
                }
            }
        } onCancel: {
            if proc.isRunning {
                proc.terminate()
            }
        }

        if Task.isCancelled {
            try? FileManager.default.removeItem(at: stagingDir)
            throw DropUploadError.cancelled
        }

        guard exitStatus == 0 else {
            try? FileManager.default.removeItem(at: stagingDir)
            throw DropUploadError.archiveFailed(url.lastPathComponent)
        }
        return StagedPayload(payloadURL: tempZip, displayName: zipName, stagingDir: stagingDir)
    }
}

private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var lastReportedPercent: Int = -1
    private var lastReportedTime: CFTimeInterval = 0

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Refuse redirects so Bearer tokens, HMAC signatures, and file bytes are never forwarded to another host.
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        guard totalBytesExpectedToSend > 0 else { return }
        let ratio = min(0.98, max(0.02, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
        let pct = Int(round(ratio * 100))
        let now = CFAbsoluteTimeGetCurrent()

        lock.lock()
        let shouldEmit = (pct != lastReportedPercent && (now - lastReportedTime >= 0.08 || pct >= 98))
        if shouldEmit {
            lastReportedPercent = pct
            lastReportedTime = now
        }
        lock.unlock()

        if shouldEmit {
            onProgress(ratio)
        }
    }
}
