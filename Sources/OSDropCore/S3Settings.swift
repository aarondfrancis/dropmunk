import Foundation

public struct S3Connection: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public var destinationID: DropDestinationID { .init(connectionID: id, destinationID: "s3") }
}

public enum S3Provider: String, Codable, CaseIterable, Sendable {
    case aws, r2, spaces, b2, minio, custom

    public var label: String {
        switch self {
        case .aws: return "Amazon S3"
        case .r2: return "Cloudflare R2"
        case .spaces: return "DigitalOcean Spaces"
        case .b2: return "Backblaze B2"
        case .minio: return "MinIO"
        case .custom: return "Other S3-compatible"
        }
    }

    public var defaultRegion: String {
        switch self {
        case .r2: return "auto"
        case .spaces: return "nyc3"
        case .b2: return "us-west-004"
        default: return "us-east-1"
        }
    }
}

public enum S3Expiry: Int, Codable, CaseIterable, Sendable {
    case quarterHour = 900, hour = 3600, sixHours = 21600, day = 86400, week = 604800

    public var label: String {
        switch self {
        case .quarterHour: return "15 minutes"
        case .hour: return "1 hour"
        case .sixHours: return "6 hours"
        case .day: return "24 hours"
        case .week: return "7 days"
        }
    }
}

public enum S3Copy: String, Codable, CaseIterable, Sendable {
    case none, temporary, publicLink, path

    public var label: String {
        switch self {
        case .none: return "Upload only"
        case .temporary: return "Copy temporary link"
        case .publicLink: return "Copy public link"
        case .path: return "Copy object path"
        }
    }
}

public enum S3Filename: String, Codable, CaseIterable, Sendable {
    case randomized, original, timestamped
}

/// The entire configuration lives in Keychain, including the origin the keys belong to.
public struct S3Settings: Codable, Equatable, Sendable {
    public var provider: S3Provider = .aws
    public var region = S3Provider.aws.defaultRegion
    public var endpoint = ""
    public var virtualHosted = false
    public var bucket = ""
    public var prefix = ""
    public var accessKey = ""
    public var secretKey = ""
    public var filename: S3Filename = .randomized
    public var afterUpload: S3Copy = .none
    public var expiry: S3Expiry = .day
    public var publicBase = ""

    public init() {}

    /// Cloudflare's dashboard can include the bucket in the S3 API URL.
    /// Keep the signing origin and bucket separate and never discard an object path.
    public func resolvingR2Endpoint() throws -> Self {
        guard provider == .r2,
              let url = try? Self.baseURL(endpoint, allowPath: true),
              url.scheme == "https", url.host?.lowercased().hasSuffix(".r2.cloudflarestorage.com") == true,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return self }
        let path = parts.percentEncodedPath
        let name = String(path.dropFirst().dropLast(path.hasSuffix("/") ? 1 : 0))
        guard Self.validBucket(name) else { return self }
        guard bucket.isEmpty || bucket == name else {
            throw DropUploadError.transportFailure("The URL points to “\(name)”. Clear the Bucket field to use it, or remove the bucket from the URL.")
        }
        parts.path = ""
        guard let origin = parts.string else { throw DestinationError.invalidEndpoint }
        var result = self
        result.endpoint = origin
        result.bucket = name
        return result
    }

    private static let version = 1

    private enum CodingKeys: String, CodingKey {
        case version, provider, region, endpoint, virtualHosted, bucket, prefix, accessKey, secretKey
        case filename, afterUpload, expiry, publicBase
    }

    /// Where files go and which keys sign them must decode exactly. A preference this build
    /// doesn't recognize falls back to the most private choice instead of hiding the credentials.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        provider = try values.decode(S3Provider.self, forKey: .provider)
        region = try values.decode(String.self, forKey: .region)
        endpoint = try values.decode(String.self, forKey: .endpoint)
        virtualHosted = try values.decode(Bool.self, forKey: .virtualHosted)
        bucket = try values.decode(String.self, forKey: .bucket)
        prefix = try values.decode(String.self, forKey: .prefix)
        accessKey = try values.decode(String.self, forKey: .accessKey)
        secretKey = try values.decode(String.self, forKey: .secretKey)
        filename = (try? values.decode(S3Filename.self, forKey: .filename)) ?? .randomized
        afterUpload = (try? values.decode(S3Copy.self, forKey: .afterUpload)) ?? S3Copy.none
        expiry = (try? values.decode(S3Expiry.self, forKey: .expiry)) ?? .quarterHour
        publicBase = (try? values.decode(String.self, forKey: .publicBase)) ?? ""
        if afterUpload == .publicLink, publicBase.isEmpty { afterUpload = .none }
    }

    /// Builds without versioning ignore the extra key, so downgrading keeps working.
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(Self.version, forKey: .version)
        try values.encode(provider, forKey: .provider)
        try values.encode(region, forKey: .region)
        try values.encode(endpoint, forKey: .endpoint)
        try values.encode(virtualHosted, forKey: .virtualHosted)
        try values.encode(bucket, forKey: .bucket)
        try values.encode(prefix, forKey: .prefix)
        try values.encode(accessKey, forKey: .accessKey)
        try values.encode(secretKey, forKey: .secretKey)
        try values.encode(filename, forKey: .filename)
        try values.encode(afterUpload, forKey: .afterUpload)
        try values.encode(expiry, forKey: .expiry)
        try values.encode(publicBase, forKey: .publicBase)
    }

    var owner: DropAccount {
        DropAccount(email: "", workspace: folder, registration: DropDestination.fingerprint(accessKey),
                    userID: nil, workspaceID: nil)
    }

    var folder: String {
        let trimmed = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.isEmpty ? "" : trimmed + "/"
    }

    private static func validPath(_ path: String) -> Bool {
        !path.contains("\\") && !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && path.components(separatedBy: "/").allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    static func encode(_ path: String) -> String {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")
        return path.addingPercentEncoding(withAllowedCharacters: safe)!
    }

    private static func baseURL(_ raw: String, allowPath: Bool) throws -> URL {
        guard let url = WebhookSigner.validateEndpoint(raw), url.query == nil,
              let host = url.host, !host.contains("%"),
              url.scheme == "https" || ["localhost", "127.0.0.1", "[::1]"].contains(host),
              url.port.map({ (1...65535).contains($0) }) ?? true,
              url.path.isEmpty || url.path == "/" || (allowPath && validPath(String(url.path.dropFirst()))) else {
            throw DropUploadError.transportFailure(allowPath
                ? "Enter the public bucket URL without a query or fragment."
                : "Enter the HTTPS service origin without a bucket or path. HTTP works on localhost.")
        }
        return url
    }

    private static func validBucket(_ name: String) -> Bool {
        name.range(of: "^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", options: .regularExpression) != nil
            && !name.contains(where: \.isWhitespace) && !name.contains("..")
    }

    func bucketURL() throws -> URL {
        guard region.range(of: "^[a-z0-9][a-z0-9-]{0,62}$", options: .regularExpression) != nil,
              !region.contains(where: \.isWhitespace) else {
            throw DropUploadError.transportFailure("Enter a region such as us-east-1.")
        }
        guard Self.validBucket(bucket) else {
            throw DropUploadError.transportFailure("Enter a bucket name, without a URL or folder.")
        }

        let origin: String
        let hosted: Bool
        switch provider {
        case .aws:
            let suffix = region.hasPrefix("cn-") ? "amazonaws.com.cn" : "amazonaws.com"
            origin = "https://s3.\(region).\(suffix)"
            hosted = !bucket.contains(".")
        case .spaces:
            origin = "https://\(region).digitaloceanspaces.com"
            hosted = true
        case .b2:
            origin = "https://s3.\(region).backblazeb2.com"
            hosted = false
        case .r2, .minio, .custom:
            origin = endpoint
            hosted = provider == .custom && virtualHosted
        }
        let url = try Self.baseURL(origin, allowPath: false)
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false), let host = parts.host else {
            throw DestinationError.invalidEndpoint
        }
        parts.host = (hosted ? bucket + "." : "") + host.lowercased()
        if parts.port == (parts.scheme == "https" ? 443 : 80) { parts.port = nil }
        parts.path = hosted ? "" : "/" + bucket
        guard let result = parts.url else { throw DestinationError.invalidEndpoint }
        return result
    }

    func validate() throws {
        _ = try bucketURL()
        guard !accessKey.isEmpty, !secretKey.isEmpty,
              accessKey.utf8.allSatisfy({ (33...126).contains($0) }), !accessKey.contains("/"),
              !secretKey.contains(where: \.isWhitespace) else {
            throw DropUploadError.transportFailure("Enter the access key ID and secret access key.")
        }
        guard folder.isEmpty || (folder.utf8.count <= 960 && Self.validPath(String(folder.dropLast()))) else {
            throw DropUploadError.transportFailure("Use a folder like screenshots/ without empty, . or .. segments.")
        }
        if afterUpload == .publicLink { _ = try Self.baseURL(publicBase, allowPath: true) }
    }

    func objectKey(for name: String, date: Date = .now, id: UUID = UUID()) throws -> String {
        let token = id.uuidString.lowercased()
        let leaf: String
        switch filename {
        case .randomized:
            let ext = (name as NSString).pathExtension
            leaf = token + (ext.isEmpty ? "" : "." + ext)
        case .timestamped:
            leaf = "\(S3Signer.timestamp(date))-\(token.prefix(8))-\(name)"
        case .original: leaf = name
        }
        let key = folder + leaf
        guard !leaf.contains("/"), Self.validPath(key), key.utf8.count <= 1024 else {
            throw DropUploadError.transportFailure("Choose a shorter prefix or a randomized filename.")
        }
        return key
    }

    public func copyValue(for key: String, action: S3Copy, expiry: S3Expiry? = nil) throws -> String? {
        guard Self.validPath(key), key.utf8.count <= 1024 else { throw DestinationError.unavailable }
        switch action {
        case .none: return nil
        case .path: return "s3://\(bucket)/\(key)"
        case .temporary: return try S3Signer(self).downloadURL(key: key, expiry: expiry ?? self.expiry).absoluteString
        case .publicLink:
            let base = try Self.baseURL(publicBase, allowPath: true).absoluteString
            return base + (base.hasSuffix("/") ? "" : "/") + Self.encode(key)
        }
    }
}
