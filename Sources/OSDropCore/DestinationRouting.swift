import Foundation

extension DropPreferences {
    public func makeQueuedDropJob(
        for sourceURL: URL, displayFilename: String? = nil, id: UUID = UUID(),
        to destinationID: DropDestinationID? = nil
    ) -> QueuedDropJob? {
        guard let targetID = destinationID ?? defaultDestinationID, let target = destination(targetID) else { return nil }
        return queuedJob(for: sourceURL, displayFilename: displayFilename, id: id, target: target)
    }

    private func credentials(for target: DropDestination) -> UploadAuth? {
        guard target.isAvailable else { return nil }
        switch target.authMode {
        case .s3:
            return s3Settings(for: target.id.connectionID).map(UploadAuth.s3)
        case .laravelOS:
            return oauthToken(for: target.id.connectionID).map(UploadAuth.bearer)
        case .customWebhook:
            return webhookSettings(for: target.id.connectionID).map { .hmacSecret($0.signingKey) }
        }
    }

    public func handshakeTarget(for id: DropDestinationID) -> (endpoint: String, auth: UploadAuth, route: String?)? {
        guard let target = destination(id), let auth = credentials(for: target) else { return nil }
        return (target.endpoint, auth, target.routeHeader)
    }

    func queuedJob(
        for sourceURL: URL, displayFilename: String?, id: UUID, target: DropDestination,
        retry: DropRecord? = nil
    ) -> QueuedDropJob? {
        guard var auth = credentials(for: target) else { return nil }
        if case .s3(var settings) = auth, let naming = retry?.naming {
            settings.filename = naming
            auth = .s3(settings)
        }
        // No header is itself a recorded Auto route. Do not substitute a newly selected route.
        let job = QueuedDropJob(
            id: id, sourceURL: sourceURL, source: retry?.source, acceptedAt: retry?.timestamp ?? .now,
            displayFilename: displayFilename, endpointURL: target.endpoint,
            auth: auth, routeHeader: retry == nil ? target.routeHeader : retry?.routeHeader,
            destinationLabel: retry?.routeLabel ?? target.name, hostLabel: target.source,
            authMode: target.authMode, destinationID: target.id, maxBytes: target.maxBytes, account: target.account
        )
        if case .s3 = auth {
            guard let key = job.objectKey, retry?.objectKey == nil || retry?.objectKey == key else { return nil }
        }
        return job
    }

    private func matchesOwner(_ owner: DropAccount?, of target: DropDestination) -> Bool {
        if target.authMode == .s3 { return owner != nil && owner == target.account }
        if target.authMode == .customWebhook { return owner == nil }
        guard let owner, let connection = oauthConnection(target.id.connectionID) else { return false }
        return connection.matches(owner)
    }

    /// Defaults only apply when accepting new files. Revalidate this job's own
    /// connection before staging and again before sending the prepared payload.
    public func canStart(_ job: QueuedDropJob) -> Bool {
        guard let id = job.destinationID, let target = destination(id) else { return false }
        guard target.authMode == job.authMode, target.endpoint == job.endpointURL,
              matchesOwner(job.account, of: target), let current = credentials(for: target) else { return false }
        if case .s3(let saved) = job.auth, case .s3(let now) = current {
            return saved.region == now.region && saved.folder == now.folder &&
                saved.accessKey == now.accessKey && saved.secretKey == now.secretKey
        }
        return current == job.auth
    }

    public func validateBeforeStaging(_ job: QueuedDropJob) throws {
        guard let source = job.source else { throw WebhookSignerError.unreadableFile(job.sourceURL) }
        try validatePreparedUpload(job, byteCount: source.directory ? 0 : source.size)
    }

    public func validatePreparedUpload(_ job: QueuedDropJob, byteCount: Int64) throws {
        guard canStart(job), let id = job.destinationID else { throw DestinationError.unavailable }
        if let target = destination(id), let limit = target.maxBytes, byteCount > limit, let size = target.sizeLimitLabel {
            throw DropUploadError.transportFailure("\(job.destinationLabel) accepts files up to \(size).")
        }
    }

    /// Pre-migration records had one possible webhook and one Inbox. Never
    /// search unrelated connections by URL or friendly name to fill in a missing ID.
    public func retryDestinationID(for record: DropRecord) -> DropDestinationID? {
        if let id = record.destinationID { return id }
        switch record.authMode {
        case .customWebhook: return .webhook(DestinationCatalog.legacyWebhookID)
        case .laravelOS:
            if record.account == nil { return legacyRetryConfirmation(for: record)?.destinationID }
            return DropDestinationID(connectionID: DestinationCatalog.legacyAccountID, destinationID: "inbox")
        case .s3, nil: return nil
        }
    }

    public func makeRetryJob(for record: DropRecord) -> (job: QueuedDropJob?, error: String?) {
        guard record.status == .failed, let sourcePath = record.sourcePath else {
            return (nil, "Original file path is unavailable.")
        }
        guard FileManager.default.fileExists(atPath: sourcePath) else {
            return (nil, "Original file no longer exists on disk.")
        }
        guard let id = retryDestinationID(for: record), let target = destination(id),
              record.authMode == target.authMode, matchesOwner(record.account, of: target),
              record.endpointFingerprint.map({ $0 == DropDestination.fingerprint(target.endpoint) })
                ?? (record.endpointURL == target.endpoint),
              target.authMode == .customWebhook || record.routeHeader == nil ||
                (id.destinationID == "inbox" && record.routeHeader == "inbox") else {
            return (nil, "The original destination or account changed. Drop the file again to choose where to send it.")
        }
        guard let job = queuedJob(
            for: URL(fileURLWithPath: sourcePath), displayFilename: record.filename, id: record.id,
            target: target, retry: record
        ) else { return (nil, DestinationError.unavailable.localizedDescription) }
        return (job, nil)
    }

    /// Re-sign only for the original bucket, key owner and folder. Never persist a bearer URL.
    public func storageForDeliveredDrop(_ record: DropRecord) -> S3Settings? {
        guard record.status == .delivered, record.authMode == .s3, let key = record.objectKey,
              let id = record.destinationID, let target = destination(id), target.authMode == .s3,
              record.endpointFingerprint == DropDestination.fingerprint(target.endpoint),
              matchesOwner(record.account, of: target), let settings = s3Settings(for: id.connectionID),
              key.hasPrefix(settings.folder) else { return nil }
        return settings
    }

    public func legacyRetryConfirmation(for record: DropRecord) -> LegacyRetryConfirmation? {
        guard record.status == .failed, record.account == nil, record.destinationID == nil,
              record.authMode == .laravelOS, record.routeHeader == nil || record.routeHeader == "inbox",
              let target = defaultDestination, target.isAvailable, target.authMode == .laravelOS,
              target.id.destinationID == "inbox", record.endpointURL == target.endpoint,
              let connection = oauthConnection(target.id.connectionID), !connection.profile.userEmail.isEmpty,
              let path = record.sourcePath, FileManager.default.fileExists(atPath: path) else { return nil }
        return LegacyRetryConfirmation(
            record: record, email: connection.profile.userEmail, workspace: connection.name,
            server: connection.baseURL, account: connection.account, destinationID: target.id
        )
    }
}
