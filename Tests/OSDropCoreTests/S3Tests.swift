import Foundation
import XCTest
@testable import OSDropCore

final class S3Tests: XCTestCase {
    private func config() -> S3Settings {
        var s = S3Settings()
        s.bucket = "photos"
        s.accessKey = "ACCESSKEY"
        s.secretKey = "secretValue"
        return s
    }

    // Independently computed with botocore S3SigV4Auth and S3SigV4QueryAuth.
    func testSignatures() throws {
        var settings = config()
        settings.filename = .original
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-21T13:00:00Z"))
        let signer = try S3Signer(settings, now: date)
        let key = "a b/+#%é.txt"
        let hash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        let put = try signer.put(key: key, sha256: hash, mime: "text/plain")
        let path = "https://photos.s3.us-east-1.amazonaws.com/a%20b/%2B%23%25%C3%A9.txt"
        XCTAssertEqual(put.url?.absoluteString, path)
        XCTAssertEqual(put.value(forHTTPHeaderField: "If-None-Match"), "*")
        XCTAssertNil(put.value(forHTTPHeaderField: "x-amz-acl"))
        XCTAssertTrue(try XCTUnwrap(put.value(forHTTPHeaderField: "Authorization"))
            .hasSuffix("Signature=6af9e75811deae7fada3d21a15eae8b9990a8e1c9d018b14974dfed8de3a0b77"))
        let head = try signer.headBucket()
        XCTAssertEqual(head.httpMethod, "HEAD")
        XCTAssertTrue(try XCTUnwrap(head.value(forHTTPHeaderField: "Authorization"))
            .hasSuffix("Signature=0856564d0785792eb328d6332ce78ff37f05abfbda3f0ef83fdb3b8bc5b63221"))
        let get = try signer.downloadURL(key: key, expiry: .day)
        XCTAssertEqual(get.absoluteString, path + "?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=ACCESSKEY%2F20261221%2Fus-east-1%2Fs3%2Faws4_request&X-Amz-Date=20261221T130000Z&X-Amz-Expires=86400&X-Amz-SignedHeaders=host&X-Amz-Signature=2f37daa1da924c7664d88b425861ead90a449da390a53fd154f5486b8be9df13")
    }

    func testEndpointsAndCopyModes() throws {
        var s = config()
        XCTAssertNil(try s.copyValue(for: "file", action: s.afterUpload))
        s.bucket = "my.photos"
        XCTAssertEqual(try s.bucketURL().absoluteString, "https://s3.us-east-1.amazonaws.com/my.photos")
        s.bucket = "photos"
        s.provider = .spaces
        s.region = s.provider.defaultRegion
        XCTAssertEqual(try s.bucketURL().host, "photos.nyc3.digitaloceanspaces.com")
        s.provider = .b2
        s.region = s.provider.defaultRegion
        XCTAssertEqual(try s.bucketURL().absoluteString, "https://s3.us-west-004.backblazeb2.com/photos")
        s.provider = .r2
        s.region = "auto"
        s.endpoint = "https://account.r2.cloudflarestorage.com/"
        s.publicBase = "https://cdn.example.org/files"
        s.prefix = "/2026/receipts/"
        s.filename = .original
        let key = try s.objectKey(for: "invoice 1.pdf")
        XCTAssertEqual(try s.copyValue(for: key, action: .path), "s3://photos/2026/receipts/invoice 1.pdf")
        XCTAssertEqual(try s.copyValue(for: key, action: .publicLink), "https://cdn.example.org/files/2026/receipts/invoice%201.pdf")
        for expiry in S3Expiry.allCases {
            let link = try XCTUnwrap(s.copyValue(for: key, action: .temporary, expiry: expiry))
            XCTAssertTrue(link.hasPrefix("https://account.r2.cloudflarestorage.com/photos/2026/receipts/invoice%201.pdf?"))
            XCTAssertTrue(link.contains("X-Amz-Expires=\(expiry.rawValue)&"))
            XCTAssertFalse(link.contains(s.secretKey))
        }
        s.provider = .minio
        s.endpoint = "http://127.0.0.1:9000"
        XCTAssertEqual(try s.bucketURL().absoluteString, "http://127.0.0.1:9000/photos")
        s.provider = .custom
        s.endpoint = "https://storage.example.com"
        s.virtualHosted = true
        XCTAssertEqual(try s.bucketURL().host, "photos.storage.example.com")
    }

    func testR2DashboardURLSplitsBucketWithoutDuplicatingThePath() throws {
        let origin = "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com"
        var s = config()
        s.provider = .r2
        s.region = "auto"
        s.bucket = ""
        for suffix in ["/dropmunk-test", "/dropmunk-test/"] {
            s.endpoint = " \(origin)\(suffix)\n"
            let resolved = try s.resolvingR2Endpoint()
            XCTAssertEqual(resolved.endpoint, origin)
            XCTAssertEqual(resolved.bucket, "dropmunk-test")
            XCTAssertEqual(try resolved.bucketURL().absoluteString, origin + "/dropmunk-test")
            XCTAssertEqual(try resolved.resolvingR2Endpoint(), resolved)
        }
        s.bucket = "other"
        XCTAssertThrowsError(try s.resolvingR2Endpoint())
        s.bucket = "dropmunk-test"
        XCTAssertEqual(try s.resolvingR2Endpoint().endpoint, origin)
    }

    func testR2PasteDoesNotDiscardPathsOrURLCredentials() throws {
        var s = config()
        s.provider = .r2
        let host = "account.r2.cloudflarestorage.com"
        for input in ["https://\(host)/photos/key", "https://\(host)/photos?query",
                      "https://\(host)/photos#fragment", "https://user@\(host)/photos",
                      "https://\(host)/photos%2Fkey", "https://example.com/photos"] {
            s.endpoint = input
            XCTAssertEqual(try s.resolvingR2Endpoint(), s)
            XCTAssertThrowsError(try s.validate())
        }
        s.endpoint = "https://\(host)/photos"
        s.provider = .custom
        XCTAssertEqual(try s.resolvingR2Endpoint(), s)
    }

    func testValidationAndObjectNames() throws {
        var s = config()
        s.provider = .custom
        for endpoint in ["http://example.com", "https://a:b@example.com", "https://example.org/path",
                         "https://example.org/?q=test", "https://example.org/#frag"] {
            s.endpoint = endpoint
            XCTAssertThrowsError(try s.validate())
        }
        s.endpoint = "https://example.org"
        s.prefix = "a/../b"
        XCTAssertThrowsError(try s.validate())
        s.prefix = "images"
        let key = try s.objectKey(for: "private name.zip")
        XCTAssertTrue(key.hasPrefix("images/") && key.hasSuffix(".zip"))
        XCTAssertFalse(key.contains("private"))
        XCTAssertNotEqual(try s.objectKey(for: "private name.zip"), key)
        s.filename = .timestamped
        XCTAssertTrue(try s.objectKey(for: "archive.zip").hasSuffix("-archive.zip"))
        s.afterUpload = .publicLink
        XCTAssertThrowsError(try s.validate())
    }

    @MainActor
    func testPersistenceRetryAndHistoryBinding() throws {
        let suite = "dropmunk.s3.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let secrets = InMemorySecretStore()
        let prefs = DropPreferences(defaults: defaults, keychain: secrets, historyDirectory: dir)
        var s = config()
        s.afterUpload = .temporary
        let id = try prefs.saveS3(name: "Share", settings: s)
        try prefs.saveWebhook(name: "Hook", endpoint: "https://example.org", signingKey: "")
        XCTAssertEqual(prefs.defaultDestinationID?.connectionID, id)
        let job = try XCTUnwrap(prefs.acceptDrops([.png(Data([1,2]))]).first)
        XCTAssertTrue(prefs.canStart(job))
        var record = try XCTUnwrap(prefs.recentDrops.first)
        record.status = .failed
        XCTAssertNotNil(prefs.makeRetryJob(for: record).job)
        record.status = .delivered
        record.objectKey = "photo.png"
        prefs.addOrUpdateDrop(record)
        let reopened = DropPreferences(defaults: defaults, keychain: secrets, historyDirectory: dir)
        XCTAssertEqual(reopened.storageForDeliveredDrop(try XCTUnwrap(reopened.recentDrops.first)), s)
        for data in [try XCTUnwrap(defaults.data(forKey: "osdrop.destinations.v1")),
                     try Data(contentsOf: dir.appendingPathComponent("drops.json"))] {
            let text = String(decoding: data, as: UTF8.self)
            for token in [s.secretKey, s.accessKey, "X-Amz-Signature"] { XCTAssertFalse(text.contains(token)) }
        }
        for field in [\S3Settings.prefix, \S3Settings.bucket, \S3Settings.accessKey] {
            var changed = s
            changed[keyPath: field] = "changed"
            try reopened.saveS3(id: id, name: "Share", settings: changed)
            XCTAssertFalse(reopened.canStart(job))
            XCTAssertNil(reopened.storageForDeliveredDrop(record))
            var failed = record
            failed.status = .failed
            XCTAssertNil(reopened.makeRetryJob(for: failed).job)
        }
        XCTAssertNotNil(try secrets.readSecret(account: "dropmunk.s3." + id.uuidString))
        try reopened.removeS3(id)
        XCTAssertNil(reopened.defaultDestinationID)
        XCTAssertNil(try secrets.readSecret(account: "dropmunk.s3." + id.uuidString))
    }
}

private final class StorageResponse: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("AWS4-HMAC-SHA256 ") == true)
        for header in ["X-Drop-Ping", "X-Drop-Filename", "X-Drop-Route", "Webhook-Id", "x-amz-acl"] {
            XCTAssertNil(request.value(forHTTPHeaderField: header))
        }
        let url = request.url!
        if request.httpMethod == "PUT" {
            XCTAssertEqual(url.path, "/archive/My folder.zip")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/zip")
        } else {
            XCTAssertEqual(request.httpMethod, "HEAD")
        }
        let code = url.host?.hasPrefix("denied.") == true ? 403 : 200
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("<Error>private request detail</Error>".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension S3Tests {
    func testUploadUsesFinalZipNameAndRedactsServerResponse() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StorageResponse.self]
        let uploader = DropUploader(configuration: configuration)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("hello".utf8).write(to: dir.appendingPathComponent("hello.txt"))
        var settings = config()
        settings.filename = .original
        settings.prefix = "archive"
        for bucket in ["photos", "denied"] {
            settings.bucket = bucket
            let endpoint = try settings.bucketURL().absoluteString
            let auth = UploadAuth.s3(settings)
            let ping = await uploader.testHandshake(endpointRaw: endpoint, auth: auth)
            XCTAssertEqual(ping.ok, bucket == "photos")
            XCTAssertFalse(ping.message.contains("private request detail"))
            do {
                let result = try await uploader.uploadFile(
                    at: dir, displayFilenameOverride: "My folder", endpointRaw: endpoint,
                    auth: auth, routeHeader: nil, onProgress: { _ in }
                )
                XCTAssertEqual(bucket, "photos")
                XCTAssertEqual(result.objectKey, "archive/My folder.zip")
                XCTAssertNil(result.responseSnippet)
            } catch DropUploadError.httpFailure(let status, let message) {
                XCTAssertEqual(bucket, "denied")
                XCTAssertEqual(status, 403)
                XCTAssertFalse(message.contains("private request detail"))
            }
        }
    }
}

/// Replies per bucket host, so the responses need no shared mutable state.
private final class StorageFailure: URLProtocol, @unchecked Sendable {
    static let accessKey = "AKIAEXAMPLEECHO"
    static let cases: [String: (status: Int, code: String, date: String?)] = [
        "skewed": (403, "RequestTimeTooSkewed", nil),
        "old-date": (403, "", "Wed, 21 Oct 2015 07:28:00 GMT"),
        "denied": (403, "AccessDenied", nil),
        "badkey": (403, "SignatureDoesNotMatch", nil),
        "conflict": (409, "ConditionalRequestConflict", nil),
        "exists": (412, "PreconditionFailed", nil),
        "unsupported": (501, "NotImplemented", nil),
        "missing": (404, "NoSuchBucket", nil),
        "outage": (503, "ServiceUnavailable", nil),
        "unknown": (418, "SomethingNew", nil)
    ]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let reply = Self.cases[String(url.host!.prefix { $0 != "." })]!
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil,
                                       headerFields: reply.date.map { ["Date": $0] })!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if request.httpMethod == "PUT" {
            let body = "<Error><Code>\(reply.code)</Code><Message>private detail</Message>"
                + "<AWSAccessKeyId>\(Self.accessKey)</AWSAccessKeyId></Error>"
            client?.urlProtocol(self, didLoad: Data(body.utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension S3Tests {
    func testFailuresNameTheirCauseWithoutEchoingTheResponse() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StorageFailure.self]
        let uploader = DropUploader(configuration: configuration)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).txt")
        try Data("hello".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let expected = [
            "skewed": "clock", "old-date": "clock", "denied": "PutObject permission",
            "badkey": "rejected the access key", "conflict": "in progress", "exists": "already exists. If an earlier attempt",
            "unsupported": "randomized names", "missing": "bucket not found",
            "outage": "temporarily unavailable", "unknown": "S3 upload failed."
        ]
        XCTAssertEqual(Set(expected.keys), Set(StorageFailure.cases.keys))
        var settings = config()
        settings.accessKey = StorageFailure.accessKey
        for (bucket, phrase) in expected {
            settings.bucket = bucket
            do {
                _ = try await uploader.uploadFile(
                    at: file, endpointRaw: settings.bucketURL().absoluteString,
                    auth: .s3(settings), routeHeader: nil, onProgress: { _ in }
                )
                XCTFail("\(bucket) should fail")
            } catch DropUploadError.httpFailure(let status, let message) {
                XCTAssertEqual(status, StorageFailure.cases[bucket]?.status)
                XCTAssertTrue(message.contains(phrase), "\(bucket): \(message)")
                for secret in [StorageFailure.accessKey, "private detail", "<", "SomethingNew"] {
                    XCTAssertFalse(message.contains(secret), "\(bucket): \(message)")
                }
            }
        }
    }

    func testBucketCheckSeparatesClockSkewFromMissingPermission() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StorageFailure.self]
        let uploader = DropUploader(configuration: configuration)
        var settings = config()
        for (bucket, phrase) in ["old-date": "clock", "denied": "HeadBucket denied", "missing": "bucket name"] {
            settings.bucket = bucket
            let result = await uploader.testHandshake(endpointRaw: try settings.bucketURL().absoluteString,
                                                      auth: .s3(settings))
            XCTAssertFalse(result.ok)
            XCTAssertTrue(result.message.contains(phrase), "\(bucket): \(result.message)")
        }
    }

    func testClockSkewAllowsTheSigningWindow() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com"))
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil,
                                                     headerFields: ["Date": "Mon, 21 Dec 2026 13:00:00 GMT"]))
        let server = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-21T13:00:00Z"))
        for (offset, skewed) in [(0.0, false), (840, false), (-840, false), (960, true), (-960, true)] {
            let detail = S3Failure.uploadDetail(response, body: Data(), now: server.addingTimeInterval(offset))
            XCTAssertEqual(detail.contains("clock"), skewed, "\(offset)")
        }
    }

    /// Retries reuse a stored key, whichever policy produced it.
    func testConditionalWriteFollowsThePolicyRatherThanTheKey() throws {
        var settings = config()
        let key = "2026/report.pdf"
        for policy in S3Filename.allCases {
            settings.filename = policy
            let put = try S3Signer(settings).put(key: key, sha256: "hash", mime: "application/pdf")
            XCTAssertEqual(put.value(forHTTPHeaderField: "If-None-Match"), policy == .original ? "*" : nil)
            let signed = try XCTUnwrap(put.value(forHTTPHeaderField: "Authorization")).contains("if-none-match")
            XCTAssertEqual(signed, policy == .original)
        }
    }

    private func savedFields(_ settings: S3Settings) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
    }

    private func decode(_ fields: [String: Any]) throws -> S3Settings {
        try JSONDecoder().decode(S3Settings.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    func testSettingsFromEarlierAndLaterBuildsStayUsable() throws {
        // The exact shape written before settings carried a version.
        let legacy = Data(#"""
        {"provider":"r2","region":"auto","endpoint":"https://account.r2.cloudflarestorage.com","virtualHosted":false,
         "bucket":"photos","prefix":"shots/","accessKey":"ACCESSKEY","secretKey":"secretValue","filename":"original",
         "afterUpload":"publicLink","expiry":3600,"publicBase":"https://cdn.example.com"}
        """#.utf8)
        var expected = config()
        expected.provider = .r2
        expected.region = "auto"
        expected.endpoint = "https://account.r2.cloudflarestorage.com"
        expected.prefix = "shots/"
        expected.filename = .original
        expected.afterUpload = .publicLink
        expected.expiry = .hour
        expected.publicBase = "https://cdn.example.com"
        let decoded = try JSONDecoder().decode(S3Settings.self, from: legacy)
        XCTAssertEqual(decoded, expected)

        var fields = try savedFields(decoded)
        XCTAssertEqual(fields["version"] as? Int, 1)
        XCTAssertEqual(try decode(fields), expected)
        fields["version"] = 2
        fields["storageClass"] = "COLD"
        XCTAssertEqual(try decode(fields), expected)

        fields["filename"] = "dated-folders"
        fields["afterUpload"] = "qr-code"
        fields["expiry"] = 60
        let later = try decode(fields)
        XCTAssertEqual(later.filename, .randomized)
        XCTAssertEqual(later.afterUpload, S3Copy.none)
        XCTAssertEqual(later.expiry, .quarterHour)
        XCTAssertEqual(later.accessKey, "ACCESSKEY")
        XCTAssertEqual(later.secretKey, "secretValue")
        XCTAssertNoThrow(try later.validate())

        for key in ["filename", "afterUpload", "expiry", "publicBase", "version"] { fields[key] = nil }
        XCTAssertNoThrow(try decode(fields).validate())
        fields["afterUpload"] = "publicLink"
        XCTAssertEqual(try decode(fields).afterUpload, S3Copy.none)
    }

    func testSettingsNeverGuessWhereCredentialsBelong() throws {
        let fields = try savedFields(config())
        for key in ["provider", "region", "endpoint", "virtualHosted", "bucket", "prefix", "accessKey", "secretKey"] {
            var damaged = fields
            damaged[key] = nil
            XCTAssertThrowsError(try decode(damaged), key)
        }
        var unknown = fields
        unknown["provider"] = "newcloud"
        XCTAssertThrowsError(try decode(unknown))
    }
}
