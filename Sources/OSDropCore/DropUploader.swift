import Foundation

public struct HandshakeResult: Equatable, Sendable {
    public let ok: Bool
    public let statusCode: Int?
    public let latencyMs: Int
    public let message: String
    public let insufficientScope: Bool

    public init(ok: Bool, statusCode: Int?, latencyMs: Int, message: String, insufficientScope: Bool = false) {
        self.ok = ok
        self.statusCode = statusCode
        self.latencyMs = latencyMs
        self.message = message
        self.insufficientScope = insufficientScope
    }
}

public struct UploadResponse: Equatable, Sendable {
    public let statusCode: Int
    public let webhookID: String
    public let sha256Hex: String
    public let byteCount: Int64
    public let displayFilename: String
    public let objectKey: String?
    public let responseSnippet: String?

    public init(
        statusCode: Int,
        webhookID: String,
        sha256Hex: String,
        byteCount: Int64,
        displayFilename: String = "",
        objectKey: String? = nil,
        responseSnippet: String? = nil
    ) {
        self.statusCode = statusCode
        self.webhookID = webhookID
        self.sha256Hex = sha256Hex
        self.byteCount = byteCount
        self.displayFilename = displayFilename
        self.objectKey = objectKey
        self.responseSnippet = responseSnippet
    }
}

public enum UploadAuth: Equatable, Sendable {
    case bearer(String)
    case hmacSecret(String)
    case s3(S3Settings)
}

public enum DropUploadError: LocalizedError, Sendable {
    case invalidEndpoint
    case unauthorized(isOAuth: Bool)
    case insufficientScope
    case archiveFailed(String)
    case httpFailure(Int, String)
    case transportFailure(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return "Choose an available destination in Settings."
        case .unauthorized(let isOAuth):
            return isOAuth
                ? "Session expired or revoked — sign in again in Settings."
                : "Rejected by webhook (HTTP 401) — verify your signing key."
        case .insufficientScope:
            return "Drop permission was removed — reconnect in Settings."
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

public final class DropUploader: Sendable {
    private let session: URLSession

    public init(
        configuration: URLSessionConfiguration = .ephemeral,
        idleTimeout: TimeInterval = 120,
        resourceTimeout: TimeInterval = 604_800
    ) {
        configuration.timeoutIntervalForRequest = idleTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    /// Builds the request from the staged file. The S3 object key uses the final (possibly zipped) name.
    public static func buildUploadRequest(
        endpoint: URL,
        fileURL: URL,
        displayFilename: String,
        auth: UploadAuth,
        routeHeader: String?
    ) throws -> (URLRequest, SignedPayloadMetadata) {
        let (request, meta, _) = try prepareRequest(endpoint: endpoint, fileURL: fileURL,
            displayFilename: displayFilename, auth: auth, routeHeader: routeHeader)
        return (request, meta)
    }

    private static func prepareRequest(
        endpoint: URL, fileURL: URL, displayFilename: String, auth: UploadAuth, routeHeader: String?,
        dropID: UUID = UUID(), acceptedAt: Date = .now
    ) throws -> (URLRequest, SignedPayloadMetadata, String?) {
        let hmacKey: String
        if case .hmacSecret(let secret) = auth { hmacKey = secret } else { hmacKey = "" }
        let meta = try WebhookSigner.signFile(at: fileURL, secret: hmacKey, webhookID: dropID.uuidString.lowercased())
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue(WebhookSigner.mimeType(for: fileURL), forHTTPHeaderField: "Content-Type")
        request.setValue(WebhookSigner.encodeFilenameHeader(displayFilename), forHTTPHeaderField: "X-Drop-Filename")
        request.setValue(String(meta.byteCount), forHTTPHeaderField: "X-Drop-Size")
        request.setValue(meta.sha256Hex, forHTTPHeaderField: "X-Drop-SHA256")
        // Preserve the identifier used by existing webhook receivers.
        request.setValue("os-drop/\(AppUpdater.bundleShortVersion())", forHTTPHeaderField: "User-Agent")
        if let routeHeader, !routeHeader.isEmpty {
            request.setValue(routeHeader, forHTTPHeaderField: "X-Drop-Route")
        }
        switch auth {
        case .bearer(let token):
            request.setValue(meta.webhookID, forHTTPHeaderField: "Idempotency-Key")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        case .s3(let settings):
            guard endpoint == (try settings.bucketURL()) else { throw DropUploadError.invalidEndpoint }
            let key = try settings.objectKey(for: displayFilename, date: acceptedAt, id: dropID)
            let put = try S3Signer(settings).put(
                key: key, sha256: meta.sha256Hex, mime: WebhookSigner.mimeType(for: fileURL)
            )
            return (put, meta, key)
        case .hmacSecret:
            request.setValue(meta.webhookID, forHTTPHeaderField: "Webhook-Id")
            request.setValue(meta.timestamp, forHTTPHeaderField: "Webhook-Timestamp")
            if let sig = meta.signature {
                request.setValue(sig, forHTTPHeaderField: "Webhook-Signature")
            }
        }
        return (request, meta, nil)
    }

    /// Streams an immutable snapshot of a file (or auto-zipped folder) to the chosen destination.
    public func uploadFile(
        at sourceURL: URL,
        displayFilenameOverride: String? = nil,
        endpointRaw: String,
        auth: UploadAuth,
        routeHeader: String?,
        dropID: UUID = UUID(),
        acceptedAt: Date = .now,
        source: UploadSource? = nil,
        onArchive: (@Sendable (URL, String, Int64) async throws -> Void)? = nil,
        onPrepared: (@Sendable (String, Int64) async throws -> Void)? = nil,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> UploadResponse {
        guard let endpoint = WebhookSigner.validateEndpoint(endpointRaw) else {
            throw DropUploadError.invalidEndpoint
        }

        try Task.checkCancellation()
        let original = try source ?? UploadSource.read(sourceURL)
        try original.validate(sourceURL)
        let staged = try await prepareImmutablePayload(for: sourceURL, displayFilenameOverride: displayFilenameOverride)
        defer {
            try? FileManager.default.removeItem(at: staged.stagingDir)
        }

        try Task.checkCancellation()

        try original.validate(sourceURL)
        let (request, meta, objectKey) = try Self.prepareRequest(
            endpoint: endpoint,
            fileURL: staged.payloadURL,
            displayFilename: staged.displayName,
            auth: auth,
            routeHeader: routeHeader, dropID: dropID, acceptedAt: acceptedAt
        )

        if original.directory { try await onArchive?(staged.payloadURL, staged.displayName, meta.byteCount) }
        try await onPrepared?(staged.displayName, meta.byteCount)
        try Task.checkCancellation()
        let delegate = UploadDelegate(onProgress: onProgress)
        let (data, response): (Data, URLResponse)
        do {
            let task = session.uploadTask(with: request, fromFile: staged.payloadURL)
            (data, response) = try await delegate.send(task)
        } catch where Task.isCancelled || error is CancellationError {
            throw DropUploadError.cancelled
        } catch let error as URLError where error.code == .appTransportSecurityRequiresSecureConnection {
            throw DropUploadError.transportFailure("macOS requires HTTPS for this destination.")
        } catch let error as URLError where [.networkConnectionLost, .notConnectedToInternet, .timedOut].contains(error.code) {
            throw DropUploadError.transportFailure("\(error.localizedDescription) Check delivery before retrying.")
        } catch {
            throw DropUploadError.transportFailure(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw DropUploadError.transportFailure("Unexpected server response")
        }

        if let objectKey {
            guard http.statusCode == 200 else {
                let detail = S3Failure.uploadDetail(http, body: data)
                throw DropUploadError.httpFailure(http.statusCode, detail)
            }
            return UploadResponse(statusCode: http.statusCode, webhookID: "", sha256Hex: meta.sha256Hex,
                                  byteCount: meta.byteCount, displayFilename: staged.displayName, objectKey: objectKey)
        }

        if http.statusCode == 401 {
            let isOAuth: Bool
            if case .bearer = auth { isOAuth = true } else { isOAuth = false }
            throw DropUploadError.unauthorized(isOAuth: isOAuth)
        }

        guard (200...299).contains(http.statusCode) else {
            let failure = ServerFailure(http, data: data, auth: auth, limit: 240)
            if failure.insufficientScope { throw DropUploadError.insufficientScope }
            throw DropUploadError.httpFailure(http.statusCode, failure.detail)
        }

        let snippet = String(decoding: data.prefix(240), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return UploadResponse(
            statusCode: http.statusCode,
            webhookID: meta.webhookID,
            sha256Hex: meta.sha256Hex,
            byteCount: meta.byteCount,
            displayFilename: staged.displayName,
            responseSnippet: snippet
        )
    }

    /// Sends a ping handshake using Bearer OAuth or HMAC signing to verify connectivity & auth.
    public func testHandshake(endpointRaw: String, auth: UploadAuth, routeHeader: String? = nil) async -> HandshakeResult {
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
        request.setValue(routeHeader, forHTTPHeaderField: "X-Drop-Route")

        switch auth {
        case .bearer(let token):
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        case .s3(let settings):
            do {
                guard endpoint == (try settings.bucketURL()) else { throw DropUploadError.invalidEndpoint }
                request = try S3Signer(settings).headBucket()
                request.timeoutInterval = 15
            } catch {
                return HandshakeResult(ok: false, statusCode: nil, latencyMs: 0, message: error.localizedDescription)
            }
        case .hmacSecret(let secret):
            let meta = WebhookSigner.sign(data: payload, secret: secret)
            request.setValue(meta.webhookID, forHTTPHeaderField: "Webhook-Id")
            request.setValue(meta.timestamp, forHTTPHeaderField: "Webhook-Timestamp")
            if let sig = meta.signature {
                request.setValue(sig, forHTTPHeaderField: "Webhook-Signature")
            }
        }

        let started = CFAbsoluteTimeGetCurrent()
        let delegate = UploadDelegate(onProgress: { _ in })
        do {
            let (data, response) = try await delegate.send(session.dataTask(with: request))
            let ms = max(1, Int(round((CFAbsoluteTimeGetCurrent() - started) * 1000)))
            guard let http = response as? HTTPURLResponse else {
                return HandshakeResult(ok: false, statusCode: nil, latencyMs: ms, message: "Invalid HTTP response")
            }
            if case .s3 = auth {
                let message = http.statusCode == 200
                    ? "Bucket reachable · \(ms)ms" : S3Failure.bucketCheckMessage(http)
                return HandshakeResult(ok: http.statusCode == 200, statusCode: http.statusCode,
                                       latencyMs: ms, message: message)
            }
            if (200...299).contains(http.statusCode) {
                return HandshakeResult(
                    ok: true,
                    statusCode: http.statusCode,
                    latencyMs: ms,
                    message: "\(http.statusCode) OK · \(ms)ms"
                )
            }
            let failure = ServerFailure(http, data: data, auth: auth, limit: 120)
            return HandshakeResult(
                ok: false,
                statusCode: http.statusCode,
                latencyMs: ms,
                message: failure.detail.isEmpty
                    ? "HTTP \(http.statusCode) · \(ms)ms" : "HTTP \(http.statusCode): \(failure.detail)",
                insufficientScope: failure.insufficientScope
            )
        } catch {
            let ms = max(1, Int(round((CFAbsoluteTimeGetCurrent() - started) * 1000)))
            return HandshakeResult(
                ok: false,
                statusCode: nil,
                latencyMs: ms,
                message: (error as? URLError)?.code == .appTransportSecurityRequiresSecureConnection
                    ? "macOS requires HTTPS for this destination." : error.localizedDescription
            )
        }
    }

    struct StagedPayload: Sendable {
        let payloadURL: URL
        let displayName: String
        let stagingDir: URL
    }

    /// Stages an immutable snapshot (APFS copy-on-write clone for files, or cancellation-aware zip for folders)
    /// so hashing/signing and URLSession upload always read the exact same bytes.
    func prepareImmutablePayload(
        for url: URL,
        displayFilenameOverride: String?
    ) async throws -> StagedPayload {
        try Task.checkCancellation()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw WebhookSignerError.unreadableFile(url)
        }

        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osdrop-stage-\(getpid())-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: stagingDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        var handedOff = false
        defer {
            if !handedOff { try? FileManager.default.removeItem(at: stagingDir) }
        }

        if !isDir.boolValue {
            let displayName = displayFilenameOverride ?? url.lastPathComponent
            let snapshotURL = stagingDir.appendingPathComponent(url.lastPathComponent)
            do {
                // Copy the file contents even when Finder supplied a symbolic link.
                let original = url.resolvingSymlinksInPath()
                guard try original.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw WebhookSignerError.unreadableFile(url)
                }
                try FileManager.default.copyItem(at: original, to: snapshotURL)
            } catch {
                throw WebhookSignerError.unreadableFile(url)
            }
            try Task.checkCancellation()
            handedOff = true
            return StagedPayload(payloadURL: snapshotURL, displayName: displayName, stagingDir: stagingDir)
        }

        let baseName = displayFilenameOverride ?? url.lastPathComponent
        let zipName = baseName.hasSuffix(".zip") ? baseName : "\(baseName).zip"
        let tempZip = stagingDir.appendingPathComponent("payload.zip")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", url.path, tempZip.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        let exitStatus: Int32 = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { cont in
                proc.terminationHandler = { process in
                    cont.resume(returning: process.terminationStatus)
                }
                do {
                    try proc.run()
                    // Cancellation can arrive after the check but before the process starts.
                    if Task.isCancelled && proc.isRunning { proc.terminate() }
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

        try Task.checkCancellation()
        guard exitStatus == 0 else { throw DropUploadError.archiveFailed(url.lastPathComponent) }
        handedOff = true
        return StagedPayload(payloadURL: tempZip, displayName: zipName, stagingDir: stagingDir)
    }
}

/// A policy rejection and a revoked scope can both return 403. Only an explicit
/// OAuth scope error should disable a destination, for uploads and pings alike.
private struct ServerFailure {
    let detail: String
    let insufficientScope: Bool

    init(_ response: HTTPURLResponse, data: Data, auth: UploadAuth, limit: Int) {
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let message = (json?["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let plain = String(decoding: data.prefix(limit), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        detail = message.isEmpty ? plain : String(message.prefix(limit))

        if response.statusCode == 403, case .bearer = auth {
            let challenge = response.value(forHTTPHeaderField: "WWW-Authenticate")?.lowercased() ?? ""
            insufficientScope = challenge.contains("insufficient_scope") ||
                (json?["error"] as? String ?? plain) == "insufficient_scope"
        } else {
            insufficientScope = false
        }
    }
}

/// Keep enough bytes to decode small JSON errors before clipping their display
/// text, without buffering an unbounded response from a webhook.
/// Delegate callbacks run on the session's serial queue after send() resumes the task.
private final class UploadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let snippetLimit = 4096
    private var snippet = Data()
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    private let onProgress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var started = false
    private var lastReportedPercent: Int = -1
    private var lastReportedTime: CFTimeInterval = 0

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func send(_ task: URLSessionTask) async throws -> (Data, URLResponse) {
        defer { withExtendedLifetime(self) {} }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                task.delegate = self
                task.resume()
                lock.withLock { started = true }
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            // A task may already be cancelled before registration. Don't let its
            // completion race ahead of the delegate and continuation above.
            if self.lock.withLock({ self.started }) { task.cancel() }
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        snippet.append(data.prefix(snippetLimit - snippet.count))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { continuation = nil }
        if let error {
            continuation?.resume(throwing: error)
        } else if let response = task.response {
            continuation?.resume(returning: (snippet, response))
        } else {
            continuation?.resume(throwing: DropUploadError.transportFailure("Missing server response"))
        }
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
