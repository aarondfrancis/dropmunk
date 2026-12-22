import CryptoKit
@preconcurrency import Foundation

/// Streams an update archive to disk, enforcing the size limit and hashing as
/// chunks arrive. Mutable state is only touched on the session's serial delegate queue.
final class UpdateDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Event: Sendable {
        let downloaded: Int64
        let total: Int64?
        /// Present only on the last event, once the whole body is on disk.
        let sha256: String?
    }

    /// Only the newest event is buffered, so a slow observer can't grow memory.
    let events: AsyncThrowingStream<Event, Error>

    private let continuation: AsyncThrowingStream<Event, Error>.Continuation
    private let handle: FileHandle
    private let maxBytes: Int64
    private let write: @Sendable (FileHandle, Data) throws -> Void
    private var hasher = SHA256()
    private var downloaded: Int64 = 0
    private var total: Int64?
    private var failure: Error?

    init(
        destination: URL, maxBytes: Int64,
        write: @escaping @Sendable (FileHandle, Data) throws -> Void
    ) throws {
        try Data().write(to: destination, options: .withoutOverwriting)
        handle = try FileHandle(forWritingTo: destination)
        self.maxBytes = maxBytes
        self.write = write
        (events, continuation) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse {
            if !(200..<300).contains(http.statusCode) {
                failure = AppUpdaterError.httpError(http.statusCode)
            } else if http.expectedContentLength > maxBytes {
                failure = AppUpdaterError.archiveTooLarge
            }
        } else {
            failure = AppUpdaterError.networkError("Invalid download response.")
        }
        total = response.expectedContentLength > 0 ? response.expectedContentLength : nil
        completionHandler(failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        downloaded += Int64(data.count)
        guard downloaded <= maxBytes else {
            failure = AppUpdaterError.archiveTooLarge
            dataTask.cancel()
            return
        }
        do {
            try write(handle, data)
        } catch {
            fail(saving: error)
            dataTask.cancel()
            return
        }
        hasher.update(data: data)
        continuation.yield(Event(downloaded: downloaded, total: total, sha256: nil))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if failure == nil, let error {
            failure = AppUpdaterError.networkError("Could not download update archive: \(error.localizedDescription)")
        }
        do {
            if failure == nil { try handle.synchronize() }
            try handle.close()
        } catch {
            if failure == nil { fail(saving: error) }
        }
        if let failure {
            continuation.finish(throwing: failure)
            return
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        continuation.yield(Event(downloaded: downloaded, total: total, sha256: digest))
        continuation.finish()
    }

    private func fail(saving error: Error) {
        failure = AppUpdaterError.installFailed("Could not save the update archive: \(error.localizedDescription)")
    }
}
