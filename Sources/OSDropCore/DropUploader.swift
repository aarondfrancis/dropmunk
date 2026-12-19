import Foundation

public struct HandshakeResult: Equatable {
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

public struct UploadResponse: Equatable {
    public let statusCode: Int
    public let webhookID: String
    public let sha256Hex: String
    public let byteCount: Int64
    public let responseSnippet: String?
}

public enum UploadAuth: Equatable, Sendable {
    case bearer(String)
    case hmacSecret(String)
}

public enum DropUploadError: LocalizedError {
    case invalidEndpoint
    case unauthorized
    case archiveFailed(String)
    case httpFailure(Int, String)
    case transportFailure(String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return "Sign in with your Laravel OS (or configure an endpoint) in Settings."
        case .unauthorized:
            return "Session expired or revoked — sign in again in Settings."
        case .archiveFailed(let name):
            return "Could not archive folder \"\(name)\"."
        case .httpFailure(let code, let detail):
            return detail.isEmpty ? "Server returned HTTP \(code)" : "HTTP \(code): \(detail)"
        case .transportFailure(let msg):
            return msg
        }
    }
}

public final class DropUploader: NSObject {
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

    /// Builds an authenticated URLRequest for uploading a file (Bearer OAuth or Standard Webhooks HMAC).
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
        request.setValue("os-drop/0.2", forHTTPHeaderField: "User-Agent")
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

    /// Streams a file (or auto-zipped folder) with Bearer OAuth or HMAC authentication.
    public func uploadFile(
        at sourceURL: URL,
        endpointRaw: String,
        auth: UploadAuth,
        routeHeader: String?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> UploadResponse {
        guard let endpoint = WebhookSigner.validateEndpoint(endpointRaw) else {
            throw DropUploadError.invalidEndpoint
        }

        let (payloadURL, displayName, cleanupTempURL) = try preparePayload(for: sourceURL)
        defer {
            if let temp = cleanupTempURL {
                try? FileManager.default.removeItem(at: temp)
            }
        }

        let (request, meta) = try Self.buildUploadRequest(
            endpoint: endpoint,
            fileURL: payloadURL,
            displayFilename: displayName,
            auth: auth,
            routeHeader: routeHeader
        )

        let delegate = UploadProgressDelegate(onProgress: onProgress)
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.upload(for: request, fromFile: payloadURL, delegate: delegate)
        } catch {
            throw DropUploadError.transportFailure(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw DropUploadError.transportFailure("Unexpected server response")
        }

        if http.statusCode == 401 {
            throw DropUploadError.unauthorized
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

    private func preparePayload(for url: URL) throws -> (payloadURL: URL, displayName: String, tempURL: URL?) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw WebhookSignerError.unreadableFile(url)
        }
        guard isDir.boolValue else {
            return (url, url.lastPathComponent, nil)
        }

        // Automatically archive dropped folders into a clean zip using macOS ditto
        let zipName = "\(url.lastPathComponent).zip"
        let tempDir = FileManager.default.temporaryDirectory
        let tempZip = tempDir.appendingPathComponent("osdrop-\(UUID().uuidString)-\(zipName)")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", url.path, tempZip.path]
        try proc.run()
        proc.waitUntilExit()

        guard proc.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: tempZip)
            throw DropUploadError.archiveFailed(url.lastPathComponent)
        }
        return (tempZip, zipName, tempZip)
    }
}

private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void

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
        // Refuse redirects so HMAC signatures and file bytes are never forwarded to another host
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
        onProgress(ratio)
    }
}
