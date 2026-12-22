import Foundation

/// Turns an S3 response into fixed text. Error bodies can echo the signed request and
/// access key ID, so only a recognized `<Code>` ever influences what is shown or saved.
enum S3Failure {
    private static let clock = "Your Mac’s clock doesn’t match the server. Set the date and time automatically, then retry."

    static func uploadDetail(_ response: HTTPURLResponse, body: Data, now: Date = .now) -> String {
        switch code(in: body) {
        case "RequestTimeTooSkewed":
            return clock
        case "InvalidAccessKeyId", "SignatureDoesNotMatch":
            return "S3 rejected the access key ID or secret access key."
        case "NoSuchBucket":
            return "S3 bucket not found."
        case "AuthorizationHeaderMalformed", "PermanentRedirect", "TemporaryRedirect":
            return "Check the S3 region and endpoint."
        case "EntityTooLarge":
            return "The file is larger than this S3 provider allows."
        case "SlowDown":
            return "S3 is busy. Try again shortly."
        default:
            break
        }
        switch response.statusCode {
        case 301, 307, 400: return "Check the S3 region and endpoint."
        case 401, 403: return clockIsSkewed(response, now: now) ? clock : "Check S3 credentials and PutObject permission."
        case 404: return "S3 bucket not found."
        case 409: return "Another change to this object was in progress. Try again."
        case 412: return "Object already exists. If an earlier attempt didn’t deliver it, rename the file or use randomized names, then drop the file again."
        case 501: return "This S3 provider doesn’t support the request. If you use original filenames, try randomized names, then drop the file again."
        case 500, 502, 503, 504: return "S3 is temporarily unavailable. Try again shortly."
        default: return "S3 upload failed."
        }
    }

    /// HEAD responses have no body, so a 403 can only be told apart by its Date header.
    static func bucketCheckMessage(_ response: HTTPURLResponse, now: Date = .now) -> String {
        switch response.statusCode {
        case 403 where clockIsSkewed(response, now: now): return clock
        case 403: return "HeadBucket denied. Uploads can still work without ListBucket permission."
        case 404: return "Bucket check failed (HTTP 404). Check the bucket name and endpoint."
        default: return "Bucket check failed (HTTP \(response.statusCode)). Check the region and endpoint."
        }
    }

    private static func code(in body: Data) -> String? {
        let text = String(decoding: body, as: UTF8.self)
        guard let match = text.range(of: "<Code>[A-Za-z]{1,64}</Code>", options: .regularExpression) else { return nil }
        return String(text[match].dropFirst("<Code>".count).dropLast("</Code>".count))
    }

    /// S3 rejects signatures more than 15 minutes from its own time.
    private static func clockIsSkewed(_ response: HTTPURLResponse, now: Date) -> Bool {
        guard let header = response.value(forHTTPHeaderField: "Date") else { return false }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: header) else { return false }
        return abs(date.timeIntervalSince(now)) > 15 * 60
    }
}
