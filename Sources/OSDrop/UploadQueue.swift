import AppKit
import OSDropCore

/// One FIFO across displays. An attempt has a fresh progress token, while the
/// drop keeps the same delivery ID across retries and application launches.
@MainActor
final class UploadQueue {
    struct Batch {
        let jobs: [QueuedDropJob]
        let displayID: CGDirectDisplayID
        let isRetry: Bool
    }

    struct Result {
        let first: QueuedDropJob
        let isRetry: Bool
        let total: Int
        var delivered = 0
        var keys: [String] = []
        var error: String?
    }

    struct Progress {
        private(set) var fraction = 0.0
        mutating func advance(to value: Double) -> Bool {
            guard value.isFinite, value > fraction, value <= 1 else { return false }
            fraction = value
            return true
        }
    }

    private struct Rejection {
        let job: QueuedDropJob
        let message: String
        let entireConnection: Bool

        func blocks(_ other: QueuedDropJob) -> Bool {
            guard job.auth == other.auth, let id = job.destinationID else { return false }
            if entireConnection { return id.connectionID == other.destinationID?.connectionID }
            return id == other.destinationID && job.endpointURL == other.endpointURL
        }
    }

    private let preferences: DropPreferences
    private let uploader: DropUploader
    private var pending: [Batch] = []
    private var attempt: UUID?
    private var progress = Progress()
    private(set) var task: Task<Void, Never>?
    private(set) var quitting = false
    var busy: Bool { task != nil }
    var hasPending: Bool { !pending.isEmpty }
    var started: (CGDirectDisplayID) -> Void = { _ in }
    var advanced: (String, Double) -> Void = { _, _ in }
    var rejected: (DropUploadError, QueuedDropJob) -> Void = { _, _ in }
    var completed: (Result) -> Void = { _ in }

    init(preferences: DropPreferences, uploader: DropUploader) {
        self.preferences = preferences
        self.uploader = uploader
    }

    func enqueue(_ batch: Batch) {
        guard !batch.jobs.isEmpty else { return }
        pending.append(batch)
        startNext()
    }

    private func startNext() {
        guard !busy, !pending.isEmpty else { return }
        let batch = pending.removeFirst()
        progress = Progress()
        started(batch.displayID)
        task = Task {
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Uploading drops")
            defer {
                ProcessInfo.processInfo.endActivity(activity)
                task = nil
                startNext()
            }
            await run(batch)
        }
    }

    private func run(_ batch: Batch) async {
        let start = ContinuousClock.now
        guard let first = batch.jobs.first else { return }
        var result = Result(first: first, isRetry: batch.isRetry, total: batch.jobs.count)
        var rejection: Rejection?
        for (index, job) in batch.jobs.enumerated() {
            guard !Task.isCancelled else { return }
            if let rejection, rejection.blocks(job) {
                await fail(job, rejection.message)
                continue
            }
            let label = result.total > 1 ? "[\(index + 1)/\(result.total)] \(job.displayFilename)" : job.displayFilename
            do {
                let response = try await send(job, label: label, index: index, total: result.total)
                result.delivered += 1
                if let key = response.objectKey { result.keys.append(key) }
                if var record = preferences.recentDrops.first(where: { $0.id == job.id }) {
                    record.byteSize = response.byteCount
                    record.objectKey = response.objectKey
                    record.status = .delivered
                    record.statusDetail = nil
                    await preferences.finishDrop(record)
                }
            } catch {
                guard !Task.isCancelled else { return }
                var message = error.localizedDescription
                if let failure = error as? DropUploadError {
                    rejected(failure, job)
                    switch failure {
                    case .unauthorized(let oauth):
                        rejection = Rejection(job: job, message: message, entireConnection: oauth)
                    case .insufficientScope:
                        rejection = Rejection(job: job, message: message, entireConnection: false)
                    case .httpFailure(let status, _) where job.authMode != .s3:
                        message = "Server returned HTTP \(status)"
                    default: break
                    }
                }
                result.error = message
                await fail(job, message)
            }
        }

        // Every batch belongs to one destination. Remove rejected batches before
        // awaiting writes so a new drop cannot be lost during suspension.
        if let rejection {
            let blocked = pending.filter { $0.jobs.allSatisfy(rejection.blocks) }
            pending.removeAll { $0.jobs.allSatisfy(rejection.blocks) }
            for job in blocked.flatMap(\.jobs) {
                guard !Task.isCancelled else { return }
                await fail(job, rejection.message)
            }
        }
        if result.total == result.delivered {
            advanced(first.displayFilename, 1)
            try? await Task.sleep(until: start + .milliseconds(360), clock: .continuous)
        }
        if !Task.isCancelled { completed(result) }
    }

    private func send(_ job: QueuedDropJob, label: String, index: Int, total: Int) async throws -> UploadResponse {
        guard preferences.canStart(job) else {
            throw DropUploadError.transportFailure("Destination or account changed. Check settings and retry.")
        }
        try preferences.validateBeforeStaging(job)
        let token = UUID()
        attempt = token
        defer { attempt = nil }
        advanced(label, progress.fraction)
        return try await uploader.uploadFile(
            at: job.sourceURL, displayFilenameOverride: job.displayFilename, endpointRaw: job.endpointURL,
            auth: job.auth, routeHeader: job.routeHeader, dropID: job.id, acceptedAt: job.acceptedAt, source: job.source,
            onArchive: { @MainActor [weak self] url, name, bytes in
                guard let self, self.attempt == token else { throw CancellationError() }
                try self.preferences.validatePreparedUpload(job, byteCount: bytes)
                try await self.preferences.keepArchive(url, filename: name, id: job.id)
            },
            onPrepared: { @MainActor [weak self] filename, bytes in
                guard let self, self.attempt == token else { throw CancellationError() }
                try self.preferences.validatePreparedUpload(job, byteCount: bytes)
                self.preferences.notePreparedPayload(id: job.id, filename: filename, byteCount: bytes)
            }
        ) { [weak self] fraction in
            Task { @MainActor [weak self] in
                let overall = (Double(index) + fraction) / Double(total)
                guard let self, self.attempt == token, self.progress.advance(to: overall) else { return }
                self.advanced(label, overall)
            }
        }
    }

    private func fail(_ job: QueuedDropJob, _ message: String) async {
        guard var record = preferences.recentDrops.first(where: { $0.id == job.id }) else { return }
        record.status = .failed
        record.statusDetail = message
        await preferences.finishDrop(record)
    }

    func stop() {
        attempt = nil
        pending.removeAll()
        task?.cancel()
    }

    enum QuitChoice { case wait, stop, cancel }

    private var askingAboutQuit = false
    private var waitingForUploads = false
    private var pendingReply: ((Bool) -> Void)?

    /// Ask from the AppKit termination callback. A modal run loop started
    /// inside a main-queue task would block the upload continuations.
    func requestQuit(choose: () -> QuitChoice, reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        guard busy || quitting else { return .terminateNow }
        guard !askingAboutQuit else { return .terminateCancel }
        guard !quitting || waitingForUploads else { return .terminateLater }
        quitting = true
        waitingForUploads = false
        askingAboutQuit = true
        let choice = choose()
        askingAboutQuit = false
        if choice == .cancel {
            quitting = false
            let cancel = pendingReply
            pendingReply = nil
            cancel?(false)
            return .terminateCancel
        }
        if pendingReply == nil { pendingReply = reply }
        waitingForUploads = choice == .wait
        if choice == .stop { stop() }
        Task {
            if choice == .wait {
                while waitingForUploads, let task { await task.value }
                guard waitingForUploads else { return }
                waitingForUploads = false
            } else {
                let deadline = ContinuousClock.now + .seconds(3)
                while busy && ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                preferences.markInFlightDropsInterrupted()
            }
            let finish = pendingReply
            pendingReply = nil
            finish?(true)
        }
        return .terminateLater
    }
}

extension S3Clipboard {
    static func copyBatch(_ result: UploadQueue.Result, settings: S3Settings,
                          from preferences: DropPreferences, to board: NSPasteboard) throws -> String? {
        guard preferences.canStart(result.first), let id = result.first.destinationID,
              let current = preferences.s3Settings(for: id.connectionID),
              result.keys.count == result.delivered else { throw DestinationError.unavailable }
        guard current.afterUpload == settings.afterUpload,
              settings.afterUpload != .publicLink || current.publicBase == settings.publicBase else { return nil }
        let title = try copy(result.keys, settings: settings, action: settings.afterUpload, to: board)
        if result.delivered == result.total { return title }
        let noun = settings.afterUpload == .path ? "paths" : "links"
        return "\(result.delivered) of \(result.total) \(noun) copied"
    }
}
