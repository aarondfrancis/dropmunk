import Foundation
import CryptoKit
import UniformTypeIdentifiers

public struct SignedPayloadMetadata: Equatable, Sendable {
    public let webhookID: String
    public let timestamp: String
    public let signature: String?
    public let sha256Hex: String
    public let byteCount: Int64

    public init(webhookID: String, timestamp: String, signature: String?, sha256Hex: String, byteCount: Int64) {
        self.webhookID = webhookID
        self.timestamp = timestamp
        self.signature = signature
        self.sha256Hex = sha256Hex
        self.byteCount = byteCount
    }
}

public enum WebhookSignerError: LocalizedError, Sendable {
    case invalidEndpoint(String)
    case unreadableFile(URL)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint(let reason): return reason
        case .unreadableFile(let url): return "Could not read file: \(url.lastPathComponent)"
        case .cancelled: return "Upload was cancelled."
        }
    }
}

public enum WebhookSigner {
    /// Validates an endpoint URL.
    /// Allows HTTPS anywhere, and HTTP on localhost / 127.0.0.1 / ::1 / *.local / *.internal / *.test for local dev.
    public static func validateEndpoint(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty,
              components.user == nil, components.password == nil, components.fragment == nil,
              let url = components.url else {
            return nil
        }

        if scheme == "https" {
            return url
        }
        if scheme == "http" {
            if host == "localhost"
                || host == "127.0.0.1"
                || host == "::1" || host == "[::1]"
                || host.hasSuffix(".local")
                || host.hasSuffix(".internal")
                || host.hasSuffix(".test") {
                return url
            }
        }
        return nil
    }

    /// Computes Dropmunk / Laravel OS custom webhook v1 HMAC-SHA256 signature (UTF-8 key, lowercase hex):
    ///   input = "{webhookID}.{timestamp}." + rawBodyBytes
    ///   header = "v1," + lowercaseHex(HMAC-SHA256(utf8(secret), input))
    public static func sign(
        data: Data,
        secret: String,
        webhookID: String = UUID().uuidString.lowercased(),
        timestamp: Int64 = Int64(Date().timeIntervalSince1970)
    ) -> SignedPayloadMetadata {
        let tsString = String(timestamp)
        let sha = SHA256.hash(data: data).hexString

        let sig: String?
        if secret.isEmpty {
            sig = nil
        } else {
            let key = SymmetricKey(data: Data(secret.utf8))
            var mac = HMAC<SHA256>(key: key)
            mac.update(data: Data("\(webhookID).\(tsString).".utf8))
            mac.update(data: data)
            let code = mac.finalize()
            sig = "v1,\(code.hexString)"
        }

        return SignedPayloadMetadata(
            webhookID: webhookID,
            timestamp: tsString,
            signature: sig,
            sha256Hex: sha,
            byteCount: Int64(data.count)
        )
    }

    /// Streams a file from disk in 256 KB chunks to compute both SHA-256 and HMAC-SHA256 in O(1) memory.
    public static func signFile(
        at fileURL: URL,
        secret: String,
        webhookID: String = UUID().uuidString.lowercased(),
        timestamp: Int64 = Int64(Date().timeIntervalSince1970)
    ) throws -> SignedPayloadMetadata {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            throw WebhookSignerError.unreadableFile(fileURL)
        }
        defer { try? handle.close() }

        let tsString = String(timestamp)
        var sha = SHA256()
        var mac: HMAC<SHA256>? = secret.isEmpty ? nil : HMAC<SHA256>(key: SymmetricKey(data: Data(secret.utf8)))
        mac?.update(data: Data("\(webhookID).\(tsString).".utf8))

        let chunkSize = 256 * 1024
        var totalBytes: Int64 = 0

        while true {
            if Task.isCancelled {
                throw WebhookSignerError.cancelled
            }
            let chunk: Data
            do {
                guard let read = try handle.read(upToCount: chunkSize), !read.isEmpty else {
                    break
                }
                chunk = read
            } catch {
                throw WebhookSignerError.unreadableFile(fileURL)
            }
            totalBytes += Int64(chunk.count)
            sha.update(data: chunk)
            mac?.update(data: chunk)
        }

        let shaHex = sha.finalize().hexString
        let sig = mac.map { "v1,\($0.finalize().hexString)" }

        return SignedPayloadMetadata(
            webhookID: webhookID,
            timestamp: tsString,
            signature: sig,
            sha256Hex: shaHex,
            byteCount: totalBytes
        )
    }

    /// Verifies a signature header against raw bytes (primarily for tests & receiver parity).
    public static func verify(
        data: Data,
        secret: String,
        webhookID: String,
        timestamp: String,
        signatureHeader: String
    ) -> Bool {
        guard !secret.isEmpty, signatureHeader.hasPrefix("v1,") else { return false }
        let expected = sign(
            data: data,
            secret: secret,
            webhookID: webhookID,
            timestamp: Int64(timestamp) ?? -1
        ).signature
        guard let expected else { return false }
        return constantTimeEqual(Array(expected.utf8), Array(signatureHeader.utf8))
    }

    public static func mimeType(for fileURL: URL) -> String {
        let ext = fileURL.pathExtension
        if !ext.isEmpty, let ut = UTType(filenameExtension: ext), let mime = ut.preferredMIMEType {
            return mime
        }
        return "application/octet-stream"
    }

    /// Sanitizes and percent-encodes a filename safely for HTTP header transport.
    public static func encodeFilenameHeader(_ filename: String) -> String {
        let cleaned = filename
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: ";\"\\")
        return cleaned.addingPercentEncoding(withAllowedCharacters: allowed) ?? "drop.bin"
    }

    private static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }
}

private extension Sequence where Element == UInt8 {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
