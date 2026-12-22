import CryptoKit
import Foundation

/// S3 Signature Version 4. Sign the same percent-encoded path URLSession will send.
/// Presigned GETs use only the host header so the recipient can open them in a browser.
struct S3Signer {
    private let settings: S3Settings
    private let base: URL
    private let timestamp: String
    private let scope: String

    init(_ settings: S3Settings, now: Date = .now) throws {
        try settings.validate()
        self.settings = settings
        base = try settings.bucketURL()
        timestamp = Self.timestamp(now)
        scope = "\(timestamp.prefix(8))/\(settings.region)/s3/aws4_request"
    }

    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withYear, .withMonth, .withDay, .withTime, .withTimeZone]
        return formatter.string(from: date)
    }

    func put(key: String, sha256: String, mime: String) throws -> URLRequest {
        var headers = ["content-type": mime]
        if settings.filename == .original { headers["if-none-match"] = "*" }
        return try signed("PUT", key: key, headers: headers, hash: sha256)
    }

    func headBucket() throws -> URLRequest {
        try signed("HEAD", key: nil, headers: [:], hash: SHA256.hash(data: Data()).hexString)
    }

    func downloadURL(key: String, expiry: S3Expiry) throws -> URL {
        let request = try signed("GET", key: key, headers: [:], hash: "UNSIGNED-PAYLOAD", expiry: expiry)
        guard let url = request.url else { throw DestinationError.invalidEndpoint }
        return url
    }

    private func signed(_ method: String, key: String?, headers: [String: String], hash: String,
                        expiry: S3Expiry? = nil) throws -> URLRequest {
        guard var parts = URLComponents(url: base, resolvingAgainstBaseURL: false), let host = parts.host else {
            throw DestinationError.invalidEndpoint
        }
        if let key { parts.percentEncodedPath += "/" + S3Settings.encode(key) }
        if parts.percentEncodedPath.isEmpty { parts.percentEncodedPath = "/" }
        var fields = headers
        fields["host"] = host + (parts.port.map { ":\($0)" } ?? "")
        let algorithm = "AWS4-HMAC-SHA256"
        let credential = "\(settings.accessKey)/\(scope)"
        if let expiry {
            parts.percentEncodedQuery = [
                "X-Amz-Algorithm=\(algorithm)",
                "X-Amz-Credential=" + S3Settings.encode(credential).replacingOccurrences(of: "/", with: "%2F"),
                "X-Amz-Date=\(timestamp)", "X-Amz-Expires=\(expiry.rawValue)", "X-Amz-SignedHeaders=host"
            ].joined(separator: "&")
        } else {
            fields["x-amz-content-sha256"] = hash
            fields["x-amz-date"] = timestamp
        }
        let names = fields.keys.sorted()
        let signedHeaders = names.joined(separator: ";")
        let canonicalHeaders = names.map { "\($0):\(fields[$0]!)\n" }.joined()
        let canonical = [method, parts.percentEncodedPath, parts.percentEncodedQuery ?? "",
                         canonicalHeaders, signedHeaders, hash].joined(separator: "\n")
        let digest = SHA256.hash(data: Data(canonical.utf8)).hexString
        let message = [algorithm, timestamp, scope, digest].joined(separator: "\n")
        var signingKey = SymmetricKey(data: Data(("AWS4" + settings.secretKey).utf8))
        for segment in scope.split(separator: "/") {
            let mac = HMAC<SHA256>.authenticationCode(for: Data(segment.utf8), using: signingKey)
            signingKey = SymmetricKey(data: Data(mac))
        }
        let signature = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: signingKey).hexString
        if expiry != nil {
            parts.percentEncodedQuery? += "&X-Amz-Signature=" + signature
        } else {
            fields["Authorization"] = "\(algorithm) Credential=\(credential), SignedHeaders=\(signedHeaders), Signature=\(signature)"
        }
        guard let url = parts.url else { throw DestinationError.invalidEndpoint }
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (name, value) in fields where name != "host" { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }
}
