import Foundation

private struct HTTPRangeWorkerResult: Sendable {
    let lastResult: HTTPDownloadResult?
    let bytesWritten: Int64
}

private struct HTTPRangeRequestResult: Sendable {
    let result: HTTPDownloadResult
    let elapsed: Duration
}

private enum SourcePatchMetadata: Sendable {
    case http(HTTPResourceMetadata)
    case hls(HLSResolvedPlaylist)
}

public actor DownloadService {
    private let store: DownloadStore
    private var downloader: HTTPDownloader
    private var hlsDownloader: HLSDownloader
    private var defaultFolder: URL
    private var schedulerConfiguration: DownloadSchedulerConfiguration
    private var retryPolicy: DownloadRetryPolicy
    private let rangeConnectionBudget: HTTPRangeConnectionBudget
    private let retryBudget: HTTPRetryBudget
    private let fileDescriptorBudget: HTTPFileDescriptorBudget
    private let globalRateLimiter: DownloadRateLimiter
    private let hostPerformanceStore: HostPerformanceStore?
    private let metrics: any DownloadMetricsSink
    private let metricsEnabled: Bool
    private let rangeStrategy: HTTPRangeStrategy
    private var rangeRuns: [DownloadID: UUID] = [:]
    private var rangeRequests: [DownloadID: [Int: UUID]] = [:]
    private var rangePartHighWater: [DownloadID: Int] = [:]
    private var rangeRecentRates: [DownloadID: HTTPRangeHelperEstimate] = [:]
    private var rangeStructuralUpdates: Set<DownloadID> = []
    private var rangeSaveCostSeconds = 0.01
    private var records: [DownloadID: DownloadRecord] = [:]
    private var tasks: [DownloadID: Task<Void, Never>] = [:]
    private var activeRateLimiters: [DownloadID: DownloadRateLimiter] = [:]
    private var activeIDs: Set<DownloadID> = []
    private var queuedIDs: [DownloadID] = []
    private var queueConcurrencyLimits: [DownloadID: Int] = [:]
    private var queuePolicies: [DownloadID: DownloadQueuePolicy] = [:]
    private var activeQueueIDs: Set<DownloadID> = []
    private var queueStartGenerations: [DownloadID: UUID] = [:]
    private var perHostSettings: [PerHostSettingsItem] = []
    private var hostPerformance: [HostPerformanceKey: HostPerformanceRecord] = [:]
    private var subscribers: [UUID: AsyncStream<DownloadEvent>.Continuation] = [:]
    private var queueEventSubscribers: [UUID: AsyncStream<DownloadQueueEvent>.Continuation] = [:]
    private var lastProgressPersistence: [DownloadID: ContinuousClock.Instant] = [:]
    private var lastProgressPersistenceBytes: [DownloadID: Int64] = [:]
    private var lastProgressEvent: [DownloadID: ContinuousClock.Instant] = [:]
    private var activeConnectionCounts: [DownloadID: Int] = [:]
    private var shuttingDown = false
    private var finalizingIDs: Set<DownloadID> = []
    private var removingIDs: Set<DownloadID> = []
    private var pendingDestinations: [DownloadID: Set<URL>] = [:]
    // Preview names remain automatic only during this service session. Older
    // custom names without a source hint must retain their existing meaning.
    private var previewAutomaticNames: [DownloadID: String] = [:]

    private static let progressPersistenceInterval: Duration = .seconds(2)
    // Avoid turning fast local or multi-gigabit transfers into an fsync loop.
    // The time limit and state-transition flushes still bound stale progress.
    private static let progressPersistenceByteInterval: Int64 = 64 * 1024 * 1024
    private static let progressEventInterval: Duration = .milliseconds(250)

    public init(
        store: DownloadStore,
        downloader: HTTPDownloader = HTTPDownloader(),
        hlsDownloader: HLSDownloader? = nil,
        defaultFolder: URL,
        schedulerConfiguration: DownloadSchedulerConfiguration = .init(),
        retryPolicy: DownloadRetryPolicy = .init(),
        metrics: any DownloadMetricsSink = NoopDownloadMetricsSink(),
        hostPerformanceStore: HostPerformanceStore? = nil,
        rangeStrategy: HTTPRangeStrategy = .splitAndReassign
    ) {
        self.store = store
        self.downloader = downloader
        self.hlsDownloader = hlsDownloader ?? HLSDownloader()
        self.defaultFolder = defaultFolder.standardizedFileURL
        self.schedulerConfiguration = schedulerConfiguration
        self.retryPolicy = retryPolicy
        self.metrics = metrics
        self.metricsEnabled = metrics.isEnabled
        self.rangeStrategy = rangeStrategy
        self.rangeConnectionBudget = HTTPRangeConnectionBudget(
            limit: schedulerConfiguration.maxTotalConnections
        )
        self.retryBudget = HTTPRetryBudget(
            limit: schedulerConfiguration.maxConcurrentRetries
        )
        self.fileDescriptorBudget = HTTPFileDescriptorBudget(
            limit: schedulerConfiguration.maxOpenFileDescriptors
        )
        self.globalRateLimiter = DownloadRateLimiter(
            bytesPerSecond: schedulerConfiguration.speedLimit
        )
        self.hostPerformanceStore = hostPerformanceStore
    }

    public func boot() async throws {
        shuttingDown = false
        activeConnectionCounts.removeAll(keepingCapacity: true)
        await store.updateMetrics(metrics)
        var loaded = Dictionary(
            uniqueKeysWithValues: try await store.load().map { ($0.id, $0) }
        )
        // A process cannot safely continue a live task after a restart. Keep
        // its part file and expose it as resumable instead of leaving a stale
        // "downloading" state that has no associated task.
        for id in Array(loaded.keys) {
            guard var record = loaded[id] else { continue }
            var changed = false
            if record.status == .downloading || record.status == .preparing || record.status == .retrying {
                record.status = .paused
                record.updatedAt = Date()
                record.revision += 1
                changed = true
            }
            if changed {
                loaded[id] = record
                try await store.save(record)
            }
        }
        records = loaded
        if let hostPerformanceStore {
            do {
                let entries = try await hostPerformanceStore.load()
                hostPerformance = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0) })
            } catch {
                // Performance hints are disposable cache data. A corrupt or
                // locked cache must not prevent the core from starting.
                hostPerformance.removeAll(keepingCapacity: true)
                fputs(
                    "CoolDownloadCore: unable to load host performance cache: \(error)\n",
                    stderr
                )
            }
        } else {
            hostPerformance.removeAll(keepingCapacity: true)
        }
    }

    /// Changes only the shared limiter; active HTTP/HLS tasks retain their identity.
    public func updateGlobalSpeedLimit(bytesPerSecond: Int64) async {
        await globalRateLimiter.updateLimit(bytesPerSecond: bytesPerSecond)
    }

    /// Applies settings that affect future scheduling and new destinations.
    /// Active jobs are normally left intact; lowering the FD budget can pause
    /// the newest excess jobs so every remaining task retains one part-file
    /// reservation and one request reservation without deadlocking.
    public func updateConfiguration(
        schedulerConfiguration: DownloadSchedulerConfiguration? = nil,
        retryPolicy: DownloadRetryPolicy? = nil,
        defaultFolder: URL? = nil,
        networkConfiguration: HTTPNetworkConfiguration? = nil
    ) async {
        if let schedulerConfiguration {
            self.schedulerConfiguration = schedulerConfiguration
            // Update the FD budget before re-evaluating task admission. The
            // shrink step cancels excess jobs while their existing leases can
            // still be released deterministically.
            await fileDescriptorBudget.updateLimit(schedulerConfiguration.maxOpenFileDescriptors)
            await enforceFileDescriptorTaskLimit()
            await rangeConnectionBudget.updateLimit(schedulerConfiguration.maxTotalConnections)
            await retryBudget.updateLimit(schedulerConfiguration.maxConcurrentRetries)
            await globalRateLimiter.updateLimit(bytesPerSecond: schedulerConfiguration.speedLimit)
        }
        if let retryPolicy {
            self.retryPolicy = retryPolicy
        }
        if let defaultFolder {
            self.defaultFolder = defaultFolder.standardizedFileURL
        }
        if let networkConfiguration {
            downloader = HTTPDownloader(networkConfiguration: networkConfiguration)
            hlsDownloader = HLSDownloader(networkConfiguration: networkConfiguration)
        }
        if !shuttingDown {
            launchQueuedDownloads()
        }
    }

    /// Replaces the host override table used for subsequently started jobs.
    /// Active URLSession tasks retain the headers and credentials with which
    /// they were created; changing this table therefore cannot race a writer.
    public func updatePerHostSettings(_ settings: [PerHostSettingsItem]) async {
        perHostSettings = settings
        for (id, rateLimiter) in activeRateLimiters {
            guard let record = records[id] else { continue }
            await rateLimiter.update(
                bytesPerSecond: effectiveLocalSpeedLimit(record),
                parent: globalRateLimiter
            )
        }
    }

    /// Persists per-task overrides. Active jobs adopt speed-limit changes
    /// immediately; connection-count changes apply when a new part layout is
    /// created so an in-flight writer is never repartitioned.
    @discardableResult
    public func updateTaskSettings(
        id: DownloadID,
        settings: DownloadTaskSettings?
    ) async throws -> DownloadRecord {
        guard var record = records[id] else {
            throw DownloadCoreError.notFound(id)
        }
        let validated = try settings?.validated()
        record.taskSettings = validated
        record.updatedAt = Date()
        record.revision += 1
        records[id] = record
        try await store.save(record)
        if let rateLimiter = activeRateLimiters[id] {
            await rateLimiter.update(
                bytesPerSecond: effectiveLocalSpeedLimit(record),
                parent: globalRateLimiter
            )
        }
        emit(.updated(record))
        return record
    }

    /// Updates queue-specific concurrency without making the downloader depend
    /// on a UI store. A missing queue entry uses the global scheduler limit.
    public func updateQueueConcurrency(_ limits: [DownloadID: Int]) {
        queueConcurrencyLimits = limits.mapValues { max(1, $0) }
        if !shuttingDown {
            launchQueuedDownloads()
        }
    }

    /// Replaces the queue policies used by the scheduler. Existing active
    /// jobs keep running; queued jobs are re-evaluated against the new limits.
    public func updateQueuePolicies(_ policies: [DownloadID: DownloadQueuePolicy]) {
        queuePolicies = policies
        queueConcurrencyLimits = policies.mapValues { $0.maxConcurrent }
        if !shuttingDown {
            launchQueuedDownloads()
        }
    }

    /// Stop scheduling and persist resumable states before the process exits.
    /// The store lock is released when the service and store are deallocated.
    public func shutdown() async {
        guard !shuttingDown else { return }
        shuttingDown = true

        // Queued work has no task that can persist its state after cancellation.
        // Mark it paused first, then cancel active tasks so their cancellation
        // handlers preserve the current part file and progress.
        let queued = Set(queuedIDs)
        queuedIDs.removeAll()
        for id in queued {
            guard var record = records[id], record.status == .preparing else { continue }
            record.status = .paused
            record.updatedAt = Date()
            record.revision += 1
            records[id] = record
            do {
                try await store.save(record)
            } catch {
                reportPersistenceFailure("queued state", id: id, error: error)
            }
            emit(.updated(record))
        }

        let taskIDs = Array(tasks.keys)
        for id in taskIDs {
            if let record = records[id], record.status == .retrying {
                var paused = record
                paused.status = .paused
                paused.error = nil
                paused.updatedAt = Date()
                paused.revision += 1
                records[id] = paused
                do {
                    try await store.save(paused)
                } catch {
                    reportPersistenceFailure("retry state", id: id, error: error)
                }
                emit(.updated(paused))
            }
        }

        let runningTasks = Array(tasks.values)
        runningTasks.forEach { $0.cancel() }
        for task in runningTasks {
            await task.value
        }
        tasks.removeAll()
        activeIDs.removeAll()
        activeQueueIDs.removeAll()
        queueStartGenerations.removeAll()
        previewAutomaticNames.removeAll()
        activeConnectionCounts.removeAll(keepingCapacity: true)
        subscribers.values.forEach { $0.finish() }
        subscribers.removeAll()
        queueEventSubscribers.values.forEach { $0.finish() }
        queueEventSubscribers.removeAll()
    }

    public func events() -> AsyncStream<DownloadEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            subscribers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id) }
            }
        }
    }

    public func queueEvents() -> AsyncStream<DownloadQueueEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            queueEventSubscribers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeQueueEventSubscriber(id) }
            }
        }
    }

    public func snapshot() -> DownloadSnapshot {
        DownloadSnapshot(downloads: records.values.sorted { $0.id < $1.id })
    }

    /// Removes completed records whose destination was deleted outside the
    /// manager. This mirrors the historical "track deleted files" option and
    /// keeps the persisted queue in sync with the filesystem.
    @discardableResult
    public func removeCompletedDownloadsMissingFiles() async throws -> [DownloadID] {
        let missing = records.values
            .filter { $0.status == .completed && !FileManager.default.fileExists(atPath: $0.destinationURL.path) }
            .map(\.id)
        for id in missing {
            guard let record = records[id], record.status == .completed else { continue }
            try await store.remove(id: id)
            records[id] = nil
            emit(.removed(id: id))
            if let queueID = record.queueID {
                reconcileQueue(queueID)
            }
        }
        return missing
    }

    /// Resolves metadata with the same credentials and network policy as a
    /// download, without reserving an ID or creating a record or part file.
    public func preview(source: DownloadSource) async throws -> DownloadPreview {
        try Task.checkCancellation()
        guard !shuttingDown else { throw DownloadCoreError.cancelled }
        let source = try DownloadSourceSecurity.validatedForPersistence(source)
        let networkSource = try await effectiveSource(source)
        try Task.checkCancellation()
        let preview: DownloadPreview
        switch source.kind {
        case .http:
            let metadata = try await downloader.probe(
                source: networkSource,
                fileDescriptorBudget: fileDescriptorBudget
            )
            preview = DownloadPreview(
                source: source,
                fileName: metadata.fileName ?? DownloadFileNameResolver.fromURL(source.link),
                totalBytes: metadata.totalBytes,
                supportsResume: metadata.supportsRanges
            )
        case .hls:
            let resolved = try await hlsDownloader.resolvePlaylist(
                source: networkSource,
                fileDescriptorBudget: fileDescriptorBudget
            )
            preview = DownloadPreview(
                source: source,
                fileName: DownloadFileNameResolver.fromURL(source.link),
                hlsSegmentCount: resolved.playlist.segments.count,
                hlsDuration: resolved.playlist.segments.reduce(0) { $0 + $1.duration }
            )
        }
        try Task.checkCancellation()
        guard !shuttingDown else { throw DownloadCoreError.cancelled }
        return preview
    }

    public func stageBrowserDownload(_ source: DownloadSource, start: Bool) async throws -> PendingBrowserDownload {
        guard !shuttingDown else { throw DownloadCoreError.cancelled }
        let source = try DownloadSourceSecurity.validatedForPersistence(source)
        if let name = source.suggestedName?.nilIfBlank { _ = try validatedName(name) }
        return try await store.stageBrowserDownload(source, start: start)
    }

    public func pendingBrowserDownloads() async throws -> [PendingBrowserDownload] {
        try await store.pendingBrowserDownloads()
    }

    public func acceptBrowserCapture(id: String, source: DownloadSource, silent: Bool, start: Bool) async throws -> BrowserCapture {
        guard !shuttingDown else { throw DownloadCoreError.cancelled }
        let source = try DownloadSourceSecurity.validatedForPersistence(source)
        if let name = source.suggestedName?.nilIfBlank { _ = try validatedName(name) }
        return try await store.acceptBrowserCapture(id: id, source: source, silent: silent, start: start)
    }

    public func browserCaptureStatus(id: String, releaseIfMissing: Bool = false) async throws -> BrowserCaptureReceipt? {
        try await store.browserCaptureStatus(id: id, releaseIfMissing: releaseIfMissing)
    }

    public func pendingBrowserCaptures() async throws -> [BrowserCapture] {
        try await store.pendingBrowserCaptures()
    }

    public func finishBrowserCapture(id: String) async throws {
        try await store.finishBrowserCapture(id: id)
    }

    public func discardPendingBrowserDownload(id: DownloadID) async throws {
        try await store.discardPendingBrowserDownload(id: id)
    }

    public func resolveBrowserDownload(_ input: DownloadSource) async throws -> BrowserDownloadResolution {
        let networkSource = try await effectiveSource(input)
        let downloader = downloader
        let budget = fileDescriptorBudget
        let metadata = try await withThrowingTaskGroup(of: HTTPResourceMetadata.self) { group in
            group.addTask { try await downloader.probe(source: networkSource, fileDescriptorBudget: budget) }
            group.addTask {
                try await Task.sleep(for: .seconds(3))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
        let type = metadata.contentType?.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespaces).lowercased()
        let isPage = !metadata.isAttachment && (type == "text/html" || type == "application/xhtml+xml")
        let isFile = !isPage && !metadata.isNoContent
        var source = input
        if let request = metadata.effectiveRequest, let finalURL = request.url, isFile {
            source.link = finalURL.absoluteString
            if source.link != input.link { source.browserEntryLink = input.link }
            source.headers = HTTPRequestHeaderPolicy.prepare(request).allHTTPHeaderFields?
                .filter { !["range", "if-range"].contains($0.key.lowercased()) }
            try DownloadSourceSecurity.validate(source)
        }
        return .init(preview: DownloadPreview(source: source, fileName: metadata.fileName,
                                               totalBytes: metadata.totalBytes, supportsResume: metadata.supportsRanges),
                     verified: metadata.effectiveRequest?.url != nil && isFile, isPage: isPage,
                     isNoContent: metadata.isNoContent, etag: metadata.etag)
    }

    public func rememberBrowserEntry(_ link: String, for id: DownloadID, finalLink: String) async throws {
        guard var record = records[id], record.source.link == finalLink,
              record.source.browserEntryLink == nil, !removingIDs.contains(id) else { return }
        record.source.browserEntryLink = link
        try DownloadSourceSecurity.validate(record.source)
        record.revision += 1
        records[id] = record
        try await store.save(record)
        if records[id]?.revision == record.revision { emit(.updated(record)) }
    }

    public func add(_ request: AddDownloadRequest, preview: DownloadPreview? = nil) async throws -> DownloadID {
        try await addRecord(request, preview: preview, pendingID: nil)
    }

    public func promoteBrowserDownload(_ pending: PendingBrowserDownload, preview: DownloadPreview?, captureID: String? = nil) async throws -> DownloadID {
        try await addRecord(.init(source: preview?.source ?? pending.source, start: false, browserCaptureID: captureID),
                            preview: preview, pendingID: pending.id)
    }

    private func addRecord(_ request: AddDownloadRequest, preview: DownloadPreview?, pendingID: DownloadID?) async throws -> DownloadID {
        guard !shuttingDown else { throw DownloadCoreError.cancelled }
        let id: DownloadID
        if let pendingID { id = pendingID } else { id = try await store.reserveNextID() }
        guard !shuttingDown else { throw DownloadCoreError.cancelled }
        var source = try DownloadSourceSecurity.validatedForPersistence(request.source)

        let folderURL = URL(fileURLWithPath: request.folder ?? defaultFolder.path, isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        guard FileManager.default.isWritableFile(atPath: folderURL.path) else {
            throw DownloadCoreError.permissionDenied(folderURL.path)
        }

        let requestedName = request.name?.nilIfBlank
        let suggestedName = source.suggestedName?.nilIfBlank
        let previewName = preview?.source == source ? preview?.fileName?.nilIfBlank : nil
        let browserFileSize = pendingID != nil && preview?.source == source ? preview?.totalBytes : nil
        // Persist the chosen name as the source hint as well. This lets later
        // HTTP metadata updates distinguish a user/browser-provided name from
        // an automatic URL fallback without adding a new record field.
        source.suggestedName = requestedName ?? suggestedName
        let candidateName = requestedName
            ?? suggestedName
            ?? previewName
            ?? DownloadFileNameResolver.fromURL(request.source.link)
            ?? "download-\(id)"
        let name = availableFileName(
            for: try validatedName(candidateName),
            in: folderURL
        )

        let now = Date()
        let record = DownloadRecord(
            id: id,
            source: source,
            folder: folderURL.path,
            name: name,
            totalBytes: browserFileSize.flatMap { $0 > 0 ? $0 : nil },
            queueID: request.queueID,
            categoryID: request.categoryID,
            createdAt: now,
            updatedAt: now,
            taskSettings: try request.taskSettings?.validated(),
            incompleteFileName: schedulerConfiguration.appendExtensionToIncompleteDownloads
                ? "\(name).cooldm.part"
                : nil
        )
        pendingDestinations[id] = [record.destinationURL.standardizedFileURL,
                                   record.incompleteURL.standardizedFileURL]
        defer { pendingDestinations[id] = nil }
        try await store.save(record, browserCaptureID: request.browserCaptureID)
        records[id] = record
        if requestedName == nil, suggestedName == nil, previewName != nil {
            previewAutomaticNames[id] = name
        }
        emit(.created(record))

        if request.start {
            try await start(id: id)
        }
        return id
    }

    public func patchSource(
        id: DownloadID,
        patch: DownloadSourcePatch
    ) async throws -> DownloadSourcePatchResult {
        if finalizingIDs.contains(id), let task = tasks[id] { await task.value }
        guard !removingIDs.contains(id) else { throw DownloadCoreError.cancelled }
        guard var record = records[id] else {
            throw DownloadCoreError.notFound(id)
        }
        guard record.status != .completed, record.status != .cancelled else {
            throw DownloadCoreError.invalidState(id, record.status)
        }

        let shouldContinue = record.status == .preparing
            || record.status == .downloading
            || record.status == .retrying
            || record.status == .waitingForSourceRefresh
        let pausedForPatch = record.status == .preparing
            || record.status == .downloading
            || record.status == .retrying
        if pausedForPatch {
            queuedIDs.removeAll { $0 == id }
            record.status = .paused
            record.updatedAt = Date()
            record.revision += 1
            records[id] = record
            try await store.save(record)
            emit(.updated(record))
        }
        if let task = tasks[id] {
            task.cancel()
            await task.value
        }
        guard let baseline = records[id] else {
            throw DownloadCoreError.notFound(id)
        }
        var continueAfterPatch = shouldContinue
        var current = baseline
        do {
            let candidate = DownloadSource(
                kind: baseline.source.kind,
                link: patch.link,
                headers: patch.headers,
                downloadPage: baseline.source.downloadPage,
                suggestedName: baseline.source.suggestedName
            )
            let persistedSource = try DownloadSourceSecurity.validatedForPersistence(candidate)
            let networkSource = try await effectiveSource(persistedSource)
            let metadata: SourcePatchMetadata
            switch candidate.kind {
            case .http:
                metadata = .http(try await downloader.probe(
                    source: networkSource,
                    metrics: metrics,
                    downloadID: id,
                    fileDescriptorBudget: fileDescriptorBudget,
                    activity: requestActivityHandler(for: id)
                ))
            case .hls:
                metadata = .hls(try await hlsDownloader.resolvePlaylist(
                    source: networkSource,
                    fileDescriptorBudget: fileDescriptorBudget,
                    downloadID: id,
                    activity: requestActivityHandler(for: id)
                ))
            }

            guard !shuttingDown else {
                throw DownloadCoreError.cancelled
            }
            guard let latest = records[id] else {
                throw DownloadCoreError.notFound(id)
            }
            current = latest
            if current.revision != baseline.revision {
                guard current.status == .paused,
                      current.source == baseline.source else {
                    throw DownloadCoreError.invalidState(id, current.status)
                }
                continueAfterPatch = false
            }
            try validateSourceIdentity(record: current, metadata: metadata)

            current.source = persistedSource
            current.sourceRefreshReason = nil
            current.error = nil
            switch metadata {
            case .http(let resource):
                current.totalBytes = resource.totalBytes ?? current.totalBytes
                current.etag = resource.etag
                current.lastModified = resource.lastModified
                current.supportsResume = resource.supportsRanges
            case .hls(let resolved):
                current.hlsRenditions = resolved.renditions
                if current.downloadedBytes == 0,
                   !current.parts.contains(where: { $0.downloaded > 0 }) {
                    current.hlsResumeSnapshot = HLSResumeSnapshot(
                        fingerprint: resolved.fingerprint,
                        completedSegmentSequence: nil,
                        outputByteBoundary: 0
                    )
                }
            }
            if continueAfterPatch || current.status == .failed {
                // A validated replacement clears the failure without starting
                // an ordinary failed task until the user chooses to continue.
                current.status = .paused
            }
            current.updatedAt = Date()
            current.revision += 1
            records[id] = current
            try await store.save(current)
        } catch {
            if current.source != baseline.source,
               records[id]?.revision == current.revision {
                records[id] = baseline
            }
            await resumeAfterFailedSourcePatch(
                id: id,
                baseline: baseline,
                pausedForPatch: pausedForPatch
            )
            throw error
        }
        guard let committed = records[id], !removingIDs.contains(id) else {
            throw DownloadCoreError.notFound(id)
        }
        if committed.revision != current.revision { continueAfterPatch = false }
        emit(.updated(committed))

        var continued = false
        if continueAfterPatch, !shuttingDown {
            try await start(id: id)
            continued = true
        }
        let finalStatus = records[id]?.status ?? current.status
        return DownloadSourcePatchResult(id: id, status: finalStatus, continued: continued)
    }

    private func resumeAfterFailedSourcePatch(
        id: DownloadID,
        baseline: DownloadRecord,
        pausedForPatch: Bool
    ) async {
        guard pausedForPatch,
              !shuttingDown,
              let current = records[id],
              current.status == .paused,
              current.revision == baseline.revision,
              current.source == baseline.source else {
            return
        }
        do {
            try await start(id: id)
        } catch {
            fputs("CoolDownloadCore: unable to resume previous source for \(id)\n", stderr)
        }
    }

    public func start(id: DownloadID) async throws {
        guard !shuttingDown, !removingIDs.contains(id) else {
            throw DownloadCoreError.cancelled
        }
        guard var record = records[id] else {
            throw DownloadCoreError.notFound(id)
        }
        if let reason = record.sourceRefreshReason {
            throw DownloadCoreError.sourceRefreshRequired(reason)
        }
        guard record.status != .completed, tasks[id] == nil else {
            if record.status == .completed {
                throw DownloadCoreError.invalidState(id, record.status)
            }
            return
        }

        record.status = .preparing
        record.error = nil
        record.updatedAt = Date()
        record.revision += 1
        records[id] = record
        do {
            try await store.save(record)
        } catch {
            reportPersistenceFailure("start state", id: id, error: error)
            throw error
        }
        guard !shuttingDown, !removingIDs.contains(id),
              let latest = records[id], latest.status == .preparing,
              latest.revision == record.revision else { return }
        emit(.updated(record))

        if canLaunch(id) {
            launch(id: id)
        } else if !queuedIDs.contains(id) {
            queuedIDs.append(id)
        }
    }

    public func resume(ids: [DownloadID]) async throws {
        for id in ids {
            try await start(id: id)
        }
    }

    public func startQueue(id queueID: DownloadID, orderedIDs: [DownloadID]? = nil) async throws {
        let available = Set(records.values
            .filter { $0.queueID == queueID && $0.status != .completed }
            .map(\.id))
        let ids: [DownloadID]
        if let orderedIDs {
            ids = orderedIDs.filter { available.contains($0) }
                + available.subtracting(orderedIDs).sorted()
        } else {
            ids = available.sorted()
        }
        activeQueueIDs.insert(queueID)
        let generation = UUID()
        queueStartGenerations[queueID] = generation
        for id in ids {
            guard queueStartGenerations[queueID] == generation else { return }
            try await start(id: id)
        }
        reconcileQueue(queueID)
    }

    /// Stops a queue and pauses every task that belongs to it. The queue is
    /// removed from the active set before cancellation so completion checks
    /// cannot immediately restart work while the pause operation is running.
    public func stopQueue(id queueID: DownloadID) async throws {
        activeQueueIDs.remove(queueID)
        queueStartGenerations[queueID] = nil
        let ids = records.values
            .filter { $0.queueID == queueID && ($0.status == .preparing || $0.status == .downloading || $0.status == .retrying) }
            .map(\.id)
        if !ids.isEmpty {
            try await pauseRecords(ids: ids, failOnCompleted: false)
        }
    }

    /// Withdraw all waiting work before cancellation can yield to completion
    /// handlers. A stopped queue cannot emit its configured completion action.
    public func stopAll() async throws {
        activeQueueIDs.removeAll()
        queueStartGenerations.removeAll()
        let ids = records.values.filter {
            $0.status == .preparing || $0.status == .downloading || $0.status == .retrying
        }.map(\.id)
        try await pauseRecords(ids: ids, failOnCompleted: false)
    }

    public func pause(ids: [DownloadID]) async throws {
        try await pauseRecords(ids: ids, failOnCompleted: true)
    }

    private func pauseRecords(ids: [DownloadID], failOnCompleted: Bool) async throws {
        let targets = Set(ids)
        for id in targets {
            guard let record = records[id] else {
                throw DownloadCoreError.notFound(id)
            }
            if failOnCompleted, record.status == .completed {
                throw DownloadCoreError.invalidState(id, record.status)
            }
        }
        queuedIDs.removeAll { targets.contains($0) }
        let finishing = targets.intersection(finalizingIDs)
        let finishingTasks = finishing.compactMap { tasks[$0] }
        var pausedIDs: [DownloadID] = []
        var cancelledTasks: [Task<Void, Never>] = []
        // Do not await between these mutations: every selected task must be
        // ineligible for scheduling before any cancelled job can release a slot.
        for id in targets.sorted() where !finishing.contains(id) {
            guard var record = records[id], record.status != .completed else { continue }
            record.status = .paused
            record.updatedAt = Date()
            record.revision += 1
            records[id] = record
            pausedIDs.append(id)
            if let task = tasks[id] {
                task.cancel()
                cancelledTasks.append(task)
            }
        }
        var firstFailure: (any Error)?
        for id in pausedIDs {
            guard let record = records[id], record.status == .paused else { continue }
            do {
                try await store.save(record)
            } catch {
                reportPersistenceFailure("paused state", id: id, error: error)
                if firstFailure == nil { firstFailure = error }
            }
            if let latest = records[id] { emit(.updated(latest)) }
        }
        for task in cancelledTasks { await task.value }
        for task in finishingTasks { await task.value }
        if let firstFailure { throw firstFailure }
        if failOnCompleted, let completed = finishing.sorted().first(where: { records[$0]?.status == .completed }) {
            throw DownloadCoreError.invalidState(completed, .completed)
        }
    }

    public func retry(ids: [DownloadID]) async throws {
        for id in ids {
            guard var record = records[id] else {
                throw DownloadCoreError.notFound(id)
            }
            if let reason = record.sourceRefreshReason {
                throw DownloadCoreError.sourceRefreshRequired(reason)
            }
            if let task = tasks[id] {
                if !finalizingIDs.contains(id) { task.cancel() }
                await task.value
            }
            guard !shuttingDown, !removingIDs.contains(id), let latest = records[id] else {
                throw DownloadCoreError.cancelled
            }
            record = latest
            record.status = .added
            record.error = nil
            record.updatedAt = Date()
            record.revision += 1
            records[id] = record
            try await store.save(record)
            emit(.updated(record))
            try await start(id: id)
        }
    }

    /// Starts a completed task from scratch. The existing destination and
    /// partial file are removed before the record is reset so the normal
    /// duplicate-destination guard cannot reject the new run.
    public func redownload(ids: [DownloadID]) async throws {
        for id in ids {
            guard var record = records[id] else {
                throw DownloadCoreError.notFound(id)
            }
            if let task = tasks[id] {
                if !finalizingIDs.contains(id) { task.cancel() }
                await task.value
            }
            guard !shuttingDown, !removingIDs.contains(id), let latest = records[id] else {
                throw DownloadCoreError.cancelled
            }
            record = latest
            queuedIDs.removeAll { $0 == id }
            if FileManager.default.fileExists(atPath: record.destinationURL.path) {
                try FileManager.default.removeItem(at: record.destinationURL)
            }
            if FileManager.default.fileExists(atPath: record.incompleteURL.path) {
                try FileManager.default.removeItem(at: record.incompleteURL)
            }
            record.status = .added
            record.startedAt = nil
            record.completedAt = nil
            record.downloadedBytes = 0
            record.totalBytes = nil
            record.etag = nil
            record.lastModified = nil
            record.supportsResume = nil
            record.sourceRefreshReason = nil
            record.hlsResumeSnapshot = nil
            record.hlsRenditions = nil
            record.parts = []
            record.error = nil
            record.updatedAt = Date()
            record.revision += 1
            records[id] = record
            try await store.save(record)
            emit(.updated(record))
            try await start(id: id)
        }
    }

    public func updateChecksum(id: DownloadID, checksum: FileChecksum?) async throws {
        guard var record = records[id] else { throw DownloadCoreError.notFound(id) }
        record.fileChecksum = checksum?.description
        record.updatedAt = Date()
        record.revision += 1
        records[id] = record
        try await store.save(record)
        emit(.updated(record))
    }

    public func assignQueue(ids: [DownloadID], queueID: DownloadID?) async throws {
        for id in ids {
            guard var record = records[id] else { throw DownloadCoreError.notFound(id) }
            record.queueID = queueID
            record.updatedAt = Date()
            record.revision += 1
            records[id] = record
            try await store.save(record)
            emit(.updated(record))
        }
    }

    public func assignCategory(ids: [DownloadID], categoryID: DownloadID?) async throws {
        for id in ids {
            guard var record = records[id] else { throw DownloadCoreError.notFound(id) }
            record.categoryID = categoryID
            record.updatedAt = Date()
            record.revision += 1
            records[id] = record
            try await store.save(record)
            emit(.updated(record))
        }
    }

    /// Stops active work before removing records. An explicit partial-file
    /// choice takes precedence over the cancellation setting; nil keeps the
    /// configured behavior. removeFiles also removes completed destinations.
    public func remove(
        ids: [DownloadID],
        removeFiles: Bool,
        removePartialFiles: Bool? = nil
    ) async throws {
        for id in ids {
            guard records[id] != nil else {
                throw DownloadCoreError.notFound(id)
            }
            guard removingIDs.insert(id).inserted else { continue }
            defer { removingIDs.remove(id) }
            if let task = tasks[id] {
                if !finalizingIDs.contains(id) { task.cancel() }
                await task.value
            }
            guard let record = records[id] else {
                throw DownloadCoreError.notFound(id)
            }
            let queueID = record.queueID
            queuedIDs.removeAll { $0 == id }
            tasks[id] = nil
            activeIDs.remove(id)
            if removeFiles {
                if FileManager.default.fileExists(atPath: record.destinationURL.path) {
                    try FileManager.default.trashItem(at: record.destinationURL, resultingItemURL: nil)
                }
            }
            let shouldRemovePartialFiles = removePartialFiles
                ?? (schedulerConfiguration.deletePartialFileOnDownloadCancellation && record.status != .completed)
            if removeFiles || shouldRemovePartialFiles {
                if FileManager.default.fileExists(atPath: record.incompleteURL.path) {
                    try FileManager.default.trashItem(at: record.incompleteURL, resultingItemURL: nil)
                }
            }
            try await store.remove(id: id)
            records[id] = nil
            previewAutomaticNames[id] = nil
            emit(.removed(id: id))
            if let queueID {
                reconcileQueue(queueID)
            }
        }
    }

    private func launch(id: DownloadID) {
        guard tasks[id] == nil, records[id]?.status == .preparing,
              !removingIDs.contains(id), !shuttingDown else { return }
        activeIDs.insert(id)
        tasks[id] = Task { [weak self] in
            await self?.runAndRelease(id: id)
        }
    }

    private func runAndRelease(id: DownloadID) async {
        await run(id: id)
        taskDidFinish(id: id)
    }

    private func taskDidFinish(id: DownloadID) {
        let queueID = records[id]?.queueID
        tasks[id] = nil
        activeIDs.remove(id)
        if !shuttingDown {
            launchQueuedDownloads()
        }
        if let queueID {
            reconcileQueue(queueID)
        }
    }

    private func launchQueuedDownloads() {
        while activeIDs.count < effectiveConcurrentDownloadLimit,
              !queuedIDs.isEmpty {
            guard let queueIndex = queuedIDs.firstIndex(where: canLaunch) else { break }
            let id = queuedIDs.remove(at: queueIndex)
            guard let record = records[id], record.status == .preparing else {
                continue
            }
            launch(id: id)
        }
    }

    private func canLaunch(_ id: DownloadID) -> Bool {
        guard activeIDs.count < effectiveConcurrentDownloadLimit else { return false }
        guard let queueID = records[id]?.queueID,
              let queueLimit = queueConcurrencyLimits[queueID] else { return true }
        let activeInQueue = activeIDs.reduce(into: 0) { count, activeID in
            if records[activeID]?.queueID == queueID { count += 1 }
        }
        return activeInQueue < queueLimit
    }

    /// An active task keeps one reservation for its part-file handle and needs
    /// another one before it can issue its first HTTP request. Keep enough FD
    /// headroom for every admitted task so a small runtime budget cannot make
    /// all workers wait on the same exhausted pool.
    private var effectiveConcurrentDownloadLimit: Int {
        let configured = schedulerConfiguration.maxConcurrentDownloads
        let byFileDescriptors = max(1, schedulerConfiguration.maxOpenFileDescriptors / 2)
        return min(configured, byFileDescriptors)
    }

    /// A running task reserves one FD for its part file before it can issue a
    /// request that reserves another one. If the runtime budget is lowered
    /// below the current admission limit, pause the newest tasks first. The
    /// in-memory state is changed and the task is cancelled before yielding so
    /// a completion callback cannot race the resource-safety decision.
    private func enforceFileDescriptorTaskLimit() async {
        let excessCount = activeIDs.count - effectiveConcurrentDownloadLimit
        guard excessCount > 0 else { return }

        let candidates = activeIDs
            .sorted(by: >)
            .filter { id in
                guard let record = records[id] else { return false }
                switch record.status {
                case .preparing, .downloading, .retrying:
                    return tasks[id] != nil
                default:
                    return false
                }
            }

        for id in candidates.prefix(excessCount) {
            guard var record = records[id],
                  let task = tasks[id],
                  record.status == .preparing
                    || record.status == .downloading
                    || record.status == .retrying else {
                continue
            }
            queuedIDs.removeAll { $0 == id }
            record.status = .paused
            record.error = nil
            record.updatedAt = Date()
            record.revision += 1
            records[id] = record
            task.cancel()
            await task.value
            do {
                try await store.save(record)
            } catch {
                reportPersistenceFailure("FD budget pause", id: id, error: error)
            }
            emit(.updated(record))
        }
        launchQueuedDownloads()
    }

    private func reconcileQueue(_ queueID: DownloadID) {
        guard activeQueueIDs.contains(queueID) else { return }
        let policy = queuePolicies[queueID] ?? DownloadQueuePolicy()
        let items = records.values.filter { $0.queueID == queueID }
        guard !items.isEmpty else {
            guard policy.stopQueueOnEmpty else { return }
            activeQueueIDs.remove(queueID)
            queueStartGenerations[queueID] = nil
            emitQueueEvent(.becameEmpty(queueID: queueID, completionAction: policy.completionAction))
            return
        }

        let hasRemainingWork = items.contains { record in
            switch record.status {
            case .completed, .cancelled:
                return false
            case .added, .preparing, .downloading, .paused, .retrying,
                 .waitingForSourceRefresh, .failed:
                return true
            }
        }
        guard !hasRemainingWork else { return }
        activeQueueIDs.remove(queueID)
        queueStartGenerations[queueID] = nil
        emitQueueEvent(.becameEmpty(queueID: queueID, completionAction: policy.completionAction))
    }

    private func run(id: DownloadID) async {
        guard var record = records[id] else {
            return
        }

        let shouldRecordMetrics = metricsEnabled
        let taskStartedAt = shouldRecordMetrics ? downloadMetricsNow() : 0
        let taskStartResources = shouldRecordMetrics
            ? DownloadResourceSnapshot.capture()
            : nil
        if let taskStartResources {
            metrics.record(.taskStarted(
                id: id,
                timestampNanoseconds: taskStartedAt,
                resources: taskStartResources
            ))
        }

        defer {
            lastProgressPersistence[id] = nil
            lastProgressPersistenceBytes[id] = nil
            lastProgressEvent[id] = nil
            resetActiveConnectionCount(for: id)
            if shouldRecordMetrics {
                let finalRecord = records[id]
                metrics.record(.taskFinished(
                    id: id,
                    elapsedNanoseconds: downloadMetricsElapsed(since: taskStartedAt),
                    bytes: finalRecord?.downloadedBytes ?? record.downloadedBytes,
                    succeeded: finalRecord?.status == .completed,
                    resources: DownloadResourceSnapshot.capture()
                ))
            }
        }

        do {
            record.status = .downloading
            if record.startedAt == nil { record.startedAt = Date() }
            record.updatedAt = Date()
            record.revision += 1
            records[id] = record
            try await store.save(record)
            emit(.updated(record))

            let recordForDownload = record
            try await withHTTPFileDescriptorLease(
                budget: fileDescriptorBudget,
                downloadID: id
            ) { [self] in
                try await self.performDownload(
                    id: id,
                    initialRecord: recordForDownload
                )
            }
        } catch is CancellationError {
            // pause() persists the paused state before cancelling the task.
            if let current = records[id], current.status == .downloading || current.status == .preparing {
                var paused = current
                paused.status = .paused
                paused.updatedAt = Date()
                paused.revision += 1
                records[id] = paused
                do {
                    try await store.save(paused)
                } catch {
                    reportPersistenceFailure("paused state", id: id, error: error)
                }
                emit(.updated(paused))
            }
        } catch {
            if let reason = sourceRefreshReason(for: error),
               let current = records[id],
               current.status != .paused {
                var waiting = current
                waiting.status = .waitingForSourceRefresh
                waiting.sourceRefreshReason = reason
                waiting.error = DownloadFailureText.message(for: error)
                waiting.updatedAt = Date()
                waiting.revision += 1
                records[id] = waiting
                do {
                    try await store.save(waiting)
                } catch {
                    reportPersistenceFailure("source refresh state", id: id, error: error)
                }
                emit(.updated(waiting))
            } else if let current = records[id], current.status != .paused, current.status != .failed {
                var failed = current
                failed.status = .failed
                failed.completedAt = nil
                failed.error = DownloadFailureText.message(for: error)
                failed.updatedAt = Date()
                failed.revision += 1
                records[id] = failed
                do {
                    try await store.save(failed)
                } catch {
                    reportPersistenceFailure("failed state", id: id, error: error)
                }
                emit(.updated(failed))
            }
        }
    }

    private func performDownload(
        id: DownloadID,
        initialRecord: DownloadRecord
    ) async throws {
        var record = initialRecord
        let hadIncompleteFile = FileManager.default.fileExists(atPath: record.incompleteURL.path)
        if !hadIncompleteFile,
           FileManager.default.fileExists(atPath: record.destinationURL.path) {
            throw DownloadCoreError.duplicateDestination(record.destinationURL.path)
        }
        let writer = try PartFileWriter(record: record)

        // Persisted parts describe bytes in the temporary file, not bytes in
        // the final destination. If the part file was removed or truncated
        // outside the manager, trusting the old metadata can make a retry
        // skip every request and replace the destination with an empty file.
        if !record.parts.isEmpty {
            let physicalLength = try await writer.length()
            let requiredLength = record.parts.reduce(into: Int64(0)) { result, part in
                result = max(result, part.from + max(0, part.downloaded))
            }
            if !hadIncompleteFile || physicalLength < requiredLength {
                try await writer.truncate()
                record.parts = []
                record.downloadedBytes = 0
                record.hlsResumeSnapshot = nil
                record.updatedAt = Date()
                record.revision += 1
                records[id] = record
                try await store.save(record)
                emit(.updated(record))
            }
        }

        let diskLength: Int64
        if record.source.kind == .http, !record.parts.isEmpty {
            diskLength = try contiguousPartBytes(record.parts)
        } else {
            diskLength = try await writer.length()
        }
        if record.downloadedBytes != diskLength {
            record.downloadedBytes = diskLength
            record.updatedAt = Date()
            record.revision += 1
            records[id] = record
            try await store.save(record)
            emit(.updated(record))
        }

        let latestRecord = records[id] ?? record
        let rateLimiter = makeRateLimiter(for: latestRecord)
        activeRateLimiters[id] = rateLimiter
        defer { activeRateLimiters[id] = nil }
        let (totalBytes, reportedTotal, etag, lastModified, serverFileName) = try await downloadWithRetry(
            id: id,
                    source: try await effectiveSource(record.source),
            writer: writer,
            rateLimiter: rateLimiter
        )
        try Task.checkCancellation()

        let finalLength = try await writer.length()
        // A pause may arrive while the writer actor is answering the length
        // read. Check again before entering the uncancellable finalization.
        try Task.checkCancellation()
        if finalLength < totalBytes {
            throw DownloadCoreError.responseMismatch(
                "received \(finalLength) bytes, expected \(totalBytes)"
            )
        }
        guard var completing = records[id] else {
            return
        }
        finalizingIDs.insert(id)
        defer { finalizingIDs.remove(id) }
        let completedName = resolvedCompletionName(
            for: completing,
            serverFileName: serverFileName
        )
        if completing.name != completedName {
            // Reserve a response-derived filename before yielding to the
            // writer actor. A second add() can then choose its own suffix
            // instead of racing this completed file.
            completing.name = completedName
            completing.updatedAt = Date()
            completing.revision += 1
            records[id] = completing
            try await store.save(completing)
            emit(.updated(completing))
        }
        let completedDestination = URL(fileURLWithPath: record.folder, isDirectory: true)
            .appendingPathComponent(completedName)
        try await writer.finish(destinationURL: completedDestination)

        guard var completed = records[id] else {
            return
        }
        if completed.incompleteFileName != nil {
            completed.incompleteFileName = "\(completedName).cooldm.part"
        }
        completed.status = .completed
        completed.completedAt = Date()
        completed.downloadedBytes = finalLength
        completed.totalBytes = reportedTotal ?? finalLength
        completed.etag = etag ?? completed.etag
        completed.lastModified = lastModified ?? completed.lastModified
        completed.parts = completed.parts.map { part in
            var part = part
            part.completed = true
            return part
        }
        completed.error = nil
        completed.updatedAt = Date()
        completed.revision += 1
        records[id] = completed
        previewAutomaticNames[id] = nil
        try await store.save(completed)
        if schedulerConfiguration.useServerLastModifiedTime,
           let rawLastModified = completed.lastModified,
           let modifiedDate = HTTPDateParser.date(from: rawLastModified) {
            do {
                var values = URLResourceValues()
                values.contentModificationDate = modifiedDate
                var destinationURL = completed.destinationURL
                try destinationURL.setResourceValues(values)
            } catch {
                fputs(
                    "CoolDownloadCore: unable to set Last-Modified time for \(id): \(error)\n",
                    stderr
                )
            }
        }
        emit(.updated(completed))
    }

    private func downloadWithRetry(
        id: DownloadID,
        source: DownloadSource,
        writer: PartFileWriter,
        rateLimiter: DownloadRateLimiter
    ) async throws -> (
        totalBytes: Int64,
        reportedTotal: Int64?,
        etag: String?,
        lastModified: String?,
        fileName: String?
    ) {
        var attempt = 0
        while true {
            attempt += 1
            var retryLease: HTTPRetryBudget.Lease?
            do {
                if attempt > 1 {
                    guard var retrying = records[id] else {
                        throw DownloadCoreError.notFound(id)
                    }
                    retrying.status = .downloading
                    retrying.error = nil
                    retrying.updatedAt = Date()
                    retrying.revision += 1
                    records[id] = retrying
                    try await store.save(retrying)
                    emit(.updated(retrying))
                    // The retry slot covers only the actual network attempt;
                    // status persistence and backoff should not occupy it.
                    retryLease = try await retryBudget.acquire(taskID: id)
                }

                if source.kind == .hls {
                    let completedSegments = Set(
                        (records[id]?.parts ?? []).filter(\.completed).map(\.id)
                    )
                    let result = try await hlsDownloader.download(
                        source: source,
                        writer: writer,
                        resumeSnapshot: records[id]?.hlsResumeSnapshot,
                        completedSegments: completedSegments,
                        completedPartMetadata: records[id]?.parts ?? [],
                        checkpoint: { [weak self] bytes, segmentIndex, segmentCount, segmentBytes, snapshot in
                            await self?.persistHLSProgress(
                                id: id,
                                bytes: bytes,
                                segmentIndex: segmentIndex,
                                segmentCount: segmentCount,
                                segmentBytes: segmentBytes,
                                snapshot: snapshot
                            )
                        },
                        manifestResolved: { [weak self] snapshot, renditions in
                            await self?.persistHLSManifestSnapshot(
                                id: id,
                                snapshot: snapshot,
                                renditions: renditions
                            )
                        },
                        rateLimiter: rateLimiter,
                        fileDescriptorBudget: fileDescriptorBudget,
                        downloadID: id,
                        activity: requestActivityHandler(for: id)
                    )
                    await updateResumeSupport(id: id, supported: true)
                    if let retryLease {
                        await retryBudget.release(retryLease)
                    }
                    return (result.totalBytes, result.totalBytes, nil, nil, nil)
                }

                let current = records[id]
                let result: HTTPDownloadResult
                if let current,
                   current.source.kind == .http,
                   effectiveThreadCount(current) > 1 || !current.parts.isEmpty {
                    // The split toggle only controls creation of a new range
                    // layout. Once parts are persisted, keep this path for
                    // safe Range-based recovery even if the user disables
                    // splitting before resuming the task.
                    result = try await downloadHTTPWithRanges(
                        id: id,
                        source: source,
                        writer: writer,
                        rateLimiter: rateLimiter,
                        fileDescriptorBudget: fileDescriptorBudget
                    )
                } else {
                    let requestedOffset = try await writer.length()
                    result = try await downloader.download(
                        source: source,
                        offset: requestedOffset,
                        writer: writer,
                        progress: { [weak self] bytes in
                            await self?.persistProgress(id: id, bytes: bytes)
                        },
                        expectedETag: current?.etag,
                        expectedLastModified: current?.lastModified,
                        rateLimiter: rateLimiter,
                        metrics: metrics,
                        downloadID: id,
                        fileDescriptorBudget: fileDescriptorBudget,
                        activity: requestActivityHandler(for: id)
                    )
                    if let supportsResume = result.supportsResume {
                        await updateResumeSupport(id: id, supported: supportsResume)
                    } else if requestedOffset > 0, result.statusCode == 200 {
                        // A 200 response to a resumed request means the
                        // server ignored Range and the downloader restarted.
                        await updateResumeSupport(id: id, supported: false)
                    }
                }
                let totalBytes: Int64
                if let responseTotal = result.totalBytes {
                    totalBytes = responseTotal
                } else {
                    totalBytes = try await writer.length()
                }
                if let expectedTotal = current?.totalBytes,
                   expectedTotal != totalBytes {
                    throw DownloadCoreError.resourceChanged
                }
                if let retryLease {
                    await retryBudget.release(retryLease)
                }
                return (
                    totalBytes,
                    result.totalBytes,
                    result.etag,
                    result.lastModified,
                    result.fileName
                )
            } catch {
                if let retryLease {
                    await retryBudget.release(retryLease)
                }
                if let coreError = error as? DownloadCoreError,
                   coreError == .resumeNotSupported {
                    await updateResumeSupport(id: id, supported: false)
                }
                guard !Task.isCancelled,
                      attempt < retryPolicy.maxAttempts,
                      isRetryable(error) else {
                    throw error
                }
                if var record = records[id] {
                    record.status = .retrying
                    record.error = error.localizedDescription
                    record.updatedAt = Date()
                    record.revision += 1
                    records[id] = record
                    try await store.save(record)
                    emit(.updated(record))
                }
                if metricsEnabled {
                    metrics.record(.retryScheduled(
                        id: id,
                        attempt: attempt + 1,
                        delayNanoseconds: downloadMetricsNanoseconds(retryPolicy.delay)
                    ))
                }
                try await Task.sleep(for: retryPolicy.delay)
            }
        }
    }

    private func isRetryable(_ error: Error) -> Bool {
        if let error = error as? DownloadCoreError {
            guard case .httpStatus(let status) = error else { return false }
            return status == 408 || status == 425 || status == 429 || status >= 500
        }
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .timedOut, .cannotConnectToHost, .networkConnectionLost,
             .notConnectedToInternet, .dnsLookupFailed, .cannotFindHost:
            return true
        default:
            return false
        }
    }

    /// Stores the last capability observation without making a filesystem
    /// checkpoint failure turn a successful network attempt into a failed
    /// download. The in-memory record is updated first so active UI clients
    /// still receive the result when storage is temporarily unavailable.
    private func updateResumeSupport(id: DownloadID, supported: Bool?) async {
        guard var record = records[id], record.supportsResume != supported else { return }
        record.supportsResume = supported
        record.updatedAt = Date()
        record.revision += 1
        records[id] = record
        do {
            try await store.save(record)
        } catch {
            reportPersistenceFailure("resume support", id: id, error: error)
        }
        emit(.updated(record))
    }

    private func downloadHTTPWithRanges(
        id: DownloadID,
        source: DownloadSource,
        writer: PartFileWriter,
        rateLimiter: DownloadRateLimiter,
        fileDescriptorBudget: HTTPFileDescriptorBudget
    ) async throws -> HTTPDownloadResult {
        guard var record = records[id] else {
            throw DownloadCoreError.notFound(id)
        }
        let metadata = try await downloader.probe(
            source: source,
            metrics: metrics,
            downloadID: id,
            fileDescriptorBudget: fileDescriptorBudget,
            activity: requestActivityHandler(for: id)
        )
        await updateResumeSupport(id: id, supported: metadata.supportsRanges)
        record = records[id] ?? record
        guard let totalBytes = metadata.totalBytes, totalBytes >= 0 else {
            if record.parts.isEmpty {
                return try await downloader.download(
                    source: source,
                    offset: try await writer.length(),
                    writer: writer,
                    progress: { [weak self] bytes in
                        await self?.persistProgress(id: id, bytes: bytes)
                    },
                    expectedETag: record.etag,
                    expectedLastModified: record.lastModified,
                    rateLimiter: rateLimiter,
                    metrics: metrics,
                    downloadID: id,
                    fileDescriptorBudget: fileDescriptorBudget,
                    activity: requestActivityHandler(for: id)
                )
            }
            throw DownloadCoreError.responseMismatch("并行下载需要已知的资源大小")
        }
        if let expectedTotal = record.totalBytes, expectedTotal != totalBytes {
            throw DownloadCoreError.resourceChanged
        }
        if let expectedETag = record.etag, metadata.etag != expectedETag {
            throw DownloadCoreError.resourceChanged
        }
        if record.etag == nil,
           let expectedLastModified = record.lastModified,
           metadata.lastModified != expectedLastModified {
            throw DownloadCoreError.resourceChanged
        }
        guard metadata.supportsRanges else {
            guard record.parts.isEmpty else {
                throw DownloadCoreError.resumeNotSupported
            }
            return try await downloader.download(
                source: source,
                offset: try await writer.length(),
                writer: writer,
                progress: { [weak self] bytes in
                    await self?.persistProgress(id: id, bytes: bytes)
                },
                expectedETag: record.etag,
                expectedLastModified: record.lastModified,
                rateLimiter: rateLimiter,
                metrics: metrics,
                downloadID: id,
                fileDescriptorBudget: fileDescriptorBudget,
                activity: requestActivityHandler(for: id)
            )
        }

        // A range request only pays for itself when at least two minimum-sized
        // pieces are available. This also avoids probing and issuing a single
        // Range request for a resource that cannot benefit from splitting.
        let minimumPartSize = schedulerConfiguration.minimumPartSize
        if record.parts.isEmpty, totalBytes / minimumPartSize < 2 {
            return try await downloader.download(
                source: source,
                offset: try await writer.length(),
                writer: writer,
                progress: { [weak self] bytes in
                    await self?.persistProgress(id: id, bytes: bytes)
                },
                expectedETag: record.etag,
                expectedLastModified: record.lastModified,
                rateLimiter: rateLimiter,
                metrics: metrics,
                downloadID: id,
                fileDescriptorBudget: fileDescriptorBudget,
                activity: requestActivityHandler(for: id)
            )
        }

        let parts: [DownloadPart]
        if record.parts.isEmpty {
            let existingLength = try await writer.length()
            guard existingLength <= totalBytes else {
                throw DownloadCoreError.resourceChanged
            }
            parts = makeHTTPParts(
                totalBytes: totalBytes,
                existingLength: existingLength,
                count: effectiveThreadCount(record),
                minimumPartSize: schedulerConfiguration.minimumPartSize
            )
        } else {
            parts = try validateHTTPParts(record.parts, totalBytes: totalBytes)
        }

        record.totalBytes = totalBytes
        record.etag = metadata.etag ?? record.etag
        record.lastModified = metadata.lastModified ?? record.lastModified
        record.parts = parts
        record.downloadedBytes = try contiguousPartBytes(parts)
        record.updatedAt = Date()
        record.revision += 1
        records[id] = record
        try await store.save(record)
        emit(.updated(record))
        try await writer.prepare(length: totalBytes, sparse: schedulerConfiguration.useSparseFileAllocation)

        let expectedETag = record.etag
        let expectedLastModified = record.lastModified
        var results: [HTTPDownloadResult] = []
        let pendingCount = parts.reduce(into: 0) { count, part in
            guard !part.completed,
                  let end = part.to,
                  part.from + part.downloaded <= end else { return }
            count += 1
        }
        // Do not create more workers than the process-wide lease budget. The
        // lease remains the final cross-task guard, while this bound avoids a
        // large set of parked tasks when one task already consumes the budget.
        let workerCount = min(
            max(1, effectiveThreadCount(record)),
            rangeStrategy == .baseline ? pendingCount : max(1, effectiveThreadCount(record)),
            schedulerConfiguration.maxTotalConnections
        )
        let workQueue = HTTPRangeWorkQueue(parts: parts)
        let hostKey = HostPerformanceKey(link: source.link)
        let hasExplicitThreadOverride = record.taskSettings?.threadCount != nil
            || hostSettings(for: record.source.link)?.threadCount != nil
        let initialProfile = hasExplicitThreadOverride
            ? nil
            : hostKey.flatMap { hostPerformance[$0] }
        // An explicit task/host value is an opt-in starting point. Automatic
        // jobs begin at one connection (or their host hint) and probe upward;
        // either mode can still be reduced after a measured degradation.
        let initialLimit = hasExplicitThreadOverride
            ? workerCount
            : min(
                workerCount,
                max(1, initialProfile?.preferredConnectionLimit ?? 1)
            )
        let concurrencyController = HTTPRangeConcurrencyController(
            maximum: workerCount,
            initialLimit: initialLimit,
            initialGoodputBytesPerSecond: initialProfile?.smoothedGoodputBytesPerSecond
        )
        let rangeStartedAt = ContinuousClock.now
        do {
            var workerByteCounts: [Int64] = []
            if rangeStrategy != .baseline {
                let managedResults = try await runManagedRangeWorkers(id: id, source: source,
                    writer: writer, queue: workQueue, controller: concurrencyController,
                    workerCount: workerCount, expectedETag: expectedETag,
                    expectedLastModified: expectedLastModified, rateLimiter: rateLimiter)
                results = managedResults.compactMap(\.lastResult)
                workerByteCounts = managedResults.map(\.bytesWritten)
            } else {
                try await withThrowingTaskGroup(of: HTTPRangeWorkerResult.self) { group in
                    for workerIndex in 0..<workerCount {
                        group.addTask { [workQueue, concurrencyController] in
                            var lastResult: HTTPDownloadResult?
                            var bytesWritten: Int64 = 0
                            while true {
                                // Check before waiting as well as after claiming:
                                // a worker whose stage was reduced can otherwise
                                // park forever after the final in-flight request
                                // drains the queue.
                                if await workQueue.isDrained() {
                                    await concurrencyController.stop()
                                    break
                                }
                                guard await concurrencyController.waitForPermit(workerIndex: workerIndex) else {
                                    break
                                }
                                guard !Task.isCancelled else { break }
                                guard let item = await workQueue.claim() else {
                                    if await workQueue.isDrained() {
                                        // A lower concurrency stage can leave
                                        // parked workers behind the active limit.
                                        await concurrencyController.stop()
                                    }
                                    break
                                }
                                do {
                                    let request = try await self.downloadRangeWithBudget(
                                        source: source,
                                        item: item,
                                        writer: writer,
                                        expectedETag: expectedETag,
                                        expectedLastModified: expectedLastModified,
                                        id: id,
                                        rateLimiter: rateLimiter
                                    )
                                    await workQueue.complete(partID: item.partID)
                                    let remainingWork = await workQueue.remainingCount()
                                    _ = await concurrencyController.reportCompletion(
                                        workerIndex: workerIndex,
                                        bytes: request.result.bytesWritten,
                                        elapsed: request.elapsed,
                                        remainingWork: remainingWork
                                    )
                                    bytesWritten += request.result.bytesWritten
                                    lastResult = request.result
                                } catch {
                                    await workQueue.release(item)
                                    // Cancellation is an expected lifecycle path
                                    // (pause, remove, shutdown, or a sibling
                                    // worker failing). It must not lower the
                                    // controller or count as a host failure.
                                    if !Task.isCancelled, !(error is CancellationError) {
                                        let statusCode: Int? = {
                                            guard let error = error as? DownloadCoreError,
                                                  case .httpStatus(let status) = error else {
                                                return nil
                                            }
                                            return status
                                        }()
                                        _ = await concurrencyController.reportFailure(
                                            statusCode: statusCode
                                        )
                                    }
                                    throw error
                                }
                            }
                            return HTTPRangeWorkerResult(
                                lastResult: lastResult,
                                bytesWritten: bytesWritten
                            )
                        }
                    }
                    for try await workerResult in group {
                        if let result = workerResult.lastResult {
                            results.append(result)
                        }
                        workerByteCounts.append(workerResult.bytesWritten)
                    }
                }
            }
            if let hostKey, let hostPerformanceStore {
                // Keep the aggregate outside the child-task closures so Swift's
                // strict concurrency checker can prove there is one writer.
                let rangeBytesWritten = workerByteCounts.reduce(0, +)
                await recordHostPerformance(
                    id: id,
                    store: hostPerformanceStore,
                    key: hostKey,
                    controller: concurrencyController,
                    startedAt: rangeStartedAt,
                    bytesWritten: rangeBytesWritten,
                    succeeded: true
                )
            }
        } catch {
            await concurrencyController.stop()
            // A user cancellation is not evidence that the host or its
            // current connection stage is unhealthy. Do not poison the
            // persistent host hint with pause/remove/shutdown operations.
            if !Task.isCancelled,
               !(error is CancellationError),
               let hostKey,
               let hostPerformanceStore {
                await recordHostPerformance(
                    id: id,
                    store: hostPerformanceStore,
                    key: hostKey,
                    controller: concurrencyController,
                    startedAt: rangeStartedAt,
                    bytesWritten: 0,
                    succeeded: false
                )
            }
            throw error
        }
        await concurrencyController.stop()

        guard let completed = records[id],
              completed.parts.allSatisfy(\.completed),
              completed.downloadedBytes == totalBytes else {
            throw DownloadCoreError.responseMismatch("并行分段未覆盖完整文件")
        }
        return HTTPDownloadResult(
            statusCode: 206,
            startOffset: 0,
            totalBytes: totalBytes,
            bytesWritten: totalBytes,
            etag: results.compactMap(\.etag).first ?? metadata.etag,
            lastModified: results.compactMap(\.lastModified).first ?? metadata.lastModified,
            fileName: metadata.fileName ?? results.compactMap(\.fileName).first,
            supportsResume: true
        )
    }

    private func observeManagedRanges(
        id: DownloadID, runID: UUID, writer: PartFileWriter, queue: HTTPRangeWorkQueue,
        controller: HTTPRangeConcurrencyController, workerCount: Int
    ) async throws {
        var sampler = HTTPRangeTelemetrySampler()
        var observedSetup = 0.0
        var lastSplit: [Int: UInt64] = [:]
        var reassignments: [Int: Int] = [:]
        var noImprovement = 0
        var pendingImprovement: (partID: Int, previousRate: Double)?
        let policy = HTTPRangeSplitPolicy()
        while !Task.isCancelled {
            try await Task.sleep(for: .seconds(1))
            if await queue.isDrained() {
                await queue.stopWork()
                await controller.stop()
                return
            }
            guard isRangeRunActive(id: id, runID: runID) else {
                await queue.stopWork()
                await controller.stop()
                return
            }
            let snapshots = await writer.rangeSnapshots()
            let now = downloadMetricsNow()
            sampler.retain(Set(snapshots.map { $0.lease.id }))
            var measured: [(HTTPRangeSnapshot, Double)] = []
            var stalled: [HTTPRangeSnapshot] = []
            var goodput = 0.0
            for snapshot in snapshots {
                let observation = sampler.measure(snapshot, at: now,
                    stallSeconds: max(5, observedSetup * 4))
                goodput += observation.goodput
                observedSetup = max(observedSetup, observation.setupSeconds)
                if observation.stalled { stalled.append(snapshot) }
                if observation.valid {
                    measured.append((snapshot, observation.rate))
                    rangeRecentRates[id]?.record(rate: observation.rate, at: now,
                                                 helper: snapshot.lease.isHelper)
                    if let pending = pendingImprovement, pending.partID == snapshot.lease.item.partID {
                        if observation.rate <= pending.previousRate * 1.2 { noImprovement += 1 }
                        else { noImprovement = 0 }
                        pendingImprovement = nil
                    }
                }
            }
            let helperRate = rangeRecentRates[id]?.estimate(at: now) ?? 0
            let setupSeconds = observedSetup
            let canCreate = schedulerConfiguration.dynamicPartCreation && hasHTTPPartCapacity(id: id)
            let canSplit = canCreate && measured.contains {
                policy.split(remaining: $0.0.remaining, holderBytesPerSecond: max(1, $0.1),
                    helperBytesPerSecond: helperRate, setupSeconds: setupSeconds + rangeSaveCostSeconds) != nil
            }
            let pending = await queue.pendingCount()
            var offeredParent: UUID?
            _ = await controller.reportWindow(goodput: goodput, setupNanoseconds: observedSetup * 1e9,
                activeRequests: snapshots.count, canAddWork: pending > 0 || canSplit,
                valid: measured.count == snapshots.count && !snapshots.isEmpty, learn: pending > 0)
            if canCreate, pending == 0, workerCount > 1, !(await queue.hasAvailableHelp()),
               let candidate = measured.sorted(by: {
                   Double($0.0.remaining) / max(1, $0.1) > Double($1.0.remaining) / max(1, $1.1)
               }).first(where: {
                   let last = lastSplit[$0.0.lease.item.partID] ?? 0
                   return now - last >= 2_000_000_000 && policy.split(remaining: $0.0.remaining,
                       holderBytesPerSecond: max(1, $0.1), helperBytesPerSecond: helperRate,
                       setupSeconds: setupSeconds + rangeSaveCostSeconds) != nil
               }) {
                lastSplit[candidate.0.lease.item.partID] = now
                await queue.offerHelp(.init(id: UUID(), parentID: candidate.0.lease.id,
                    holderRate: max(1, candidate.1), helperRate: helperRate,
                    setupSeconds: setupSeconds, offeredAt: now))
                offeredParent = candidate.0.lease.id
            }
            if schedulerConfiguration.dynamicPartCreation, rangeStrategy == .splitAndReassign,
               noImprovement < 2, helperRate > 0,
               let slow = measured.first(where: {
                   // Give an admitted helper a chance before retiring the
                   // same parent in this observation window.
                   $0.0.lease.id != offeredParent
                       && (reassignments[$0.0.lease.item.partID] ?? 0) < 2
                       && policy.shouldReassign(remaining: $0.0.remaining, ownBytesPerSecond: $0.1,
                           bestBytesPerSecond: helperRate, setupSeconds: max(0.1, setupSeconds))
                       && now - ($0.0.telemetry.firstByte ?? now) >= 3_000_000_000
               }), await writer.revokeRange(slow.0.lease.id) {
                reassignments[slow.0.lease.item.partID, default: 0] += 1
                pendingImprovement = (slow.0.lease.item.partID, slow.1)
            }
            // A socket stuck before headers has no usable rate sample. A
            // bounded restart also covers that case, outside limiter/disk waits.
            if schedulerConfiguration.dynamicPartCreation, rangeStrategy == .splitAndReassign,
               noImprovement < 2, let stuck = stalled.first(where: {
                   $0.remaining > 0 && (reassignments[$0.lease.item.partID] ?? 0) < 2
               }), await writer.revokeRange(stuck.lease.id) {
                reassignments[stuck.lease.item.partID, default: 0] += 1
                pendingImprovement = (stuck.lease.item.partID, helperRate)
            }
        }
        throw CancellationError()
    }

    private func runManagedRangeWorkers(
        id: DownloadID, source: DownloadSource, writer: PartFileWriter,
        queue: HTTPRangeWorkQueue, controller: HTTPRangeConcurrencyController,
        workerCount: Int, expectedETag: String?, expectedLastModified: String?,
        rateLimiter: DownloadRateLimiter
    ) async throws -> [HTTPRangeWorkerResult] {
        try await writer.beginRangeRun()
        let runID = UUID()
        rangeRuns[id] = runID
        rangeRequests[id] = [:]
        rangePartHighWater[id] = records[id]?.parts.map(\.id).max() ?? 0
        rangeRecentRates[id] = HTTPRangeHelperEstimate()
        defer {
            if rangeRuns[id] == runID {
                rangeRuns[id] = nil
                rangeRequests[id] = nil
                rangePartHighWater[id] = nil
                rangeRecentRates[id] = nil
            }
        }
        do {
            let results = try await withThrowingTaskGroup(of: HTTPRangeWorkerResult?.self) { group in
                group.addTask { [self] in
                    do {
                        try await observeManagedRanges(id: id, runID: runID, writer: writer,
                            queue: queue, controller: controller, workerCount: workerCount)
                    } catch is CancellationError { }
                    return nil
                }
                for workerIndex in 0..<workerCount {
                    group.addTask { [self] in
                        var result: HTTPDownloadResult?
                        var bytes: Int64 = 0
                        while !Task.isCancelled {
                            if await queue.isDrained() {
                                await controller.stop()
                                break
                            }
                            guard await controller.waitForPermit(workerIndex: workerIndex),
                                  let work = await queue.nextWork() else { break }
                            // A queued worker may have waited through a stage
                            // reduction. Return the claim before parking again.
                            if workerIndex >= (await controller.currentLimit()) {
                                await queue.returnWork(work)
                                continue
                            }
                            do {
                                let started = ContinuousClock.now
                                let finished = try await managedRangeRequest(id: id, runID: runID,
                                    source: source, work: work, writer: writer, queue: queue,
                                    controller: controller, workerIndex: workerIndex,
                                    expectedETag: expectedETag, expectedLastModified: expectedLastModified,
                                    rateLimiter: rateLimiter)
                                bytes += finished.result.bytesWritten
                                result = finished.result
                                let pending = await queue.pendingCount()
                                if finished.reason == .complete, pending > 0,
                                   !(await rateLimiter.isLimited()) {
                                    _ = await controller.reportCompletion(workerIndex: workerIndex,
                                        bytes: finished.result.bytesWritten,
                                        elapsed: ContinuousClock.now - started,
                                        remainingWork: await queue.remainingCount())
                                }
                            } catch HTTPRangeRuntimeError.noWork {
                                continue
                            } catch {
                                await queue.stopWork()
                                await controller.stop()
                                throw error
                            }
                        }
                        return .init(lastResult: result, bytesWritten: bytes)
                    }
                }
                var results: [HTTPRangeWorkerResult] = []
                do {
                    for try await result in group {
                        if let result { results.append(result) }
                        if results.count == workerCount { group.cancelAll() }
                    }
                } catch {
                    await queue.stopWork()
                    await controller.stop()
                    group.cancelAll()
                    throw error
                }
                return results
            }
            await checkpointManagedRanges(id: id, runID: runID, writer: writer)
            return results
        } catch {
            // Structural updates can finish while cancellation is propagating.
            // Use the writer's final positions with whichever layout was saved.
            await checkpointManagedRanges(id: id, runID: runID, writer: writer)
            throw error
        }
    }

    private func managedRangeRequest(
        id: DownloadID, runID: UUID, source: DownloadSource, work: HTTPRangeWork,
        writer: PartFileWriter, queue: HTTPRangeWorkQueue,
        controller: HTTPRangeConcurrencyController, workerIndex: Int, expectedETag: String?,
        expectedLastModified: String?, rateLimiter: DownloadRateLimiter
    ) async throws -> HTTPManagedRangeResult {
        // The transport buffer is reserved after FD and Range admission, and
        // before a helper changes its parent's boundary.
        do {
            return try await withHTTPFileDescriptorLease(budget: fileDescriptorBudget, downloadID: id) { [self] in
                let reservation = try await rangeConnectionBudget.acquire(taskID: id)
                do {
                    let prepared = try await downloader.prepareRangeResponse()
                    do {
                        guard workerIndex < (await controller.currentLimit()) else {
                            throw HTTPRangeRuntimeError.noWork
                        }
                        let item: HTTPRangeWorkItem
                        switch work {
                        case .pending(let pending): item = pending
                        case .help(let help):
                            guard let child = try await commitManagedSplit(id: id, runID: runID,
                                help: help, writer: writer) else { throw HTTPRangeRuntimeError.noWork }
                            item = child
                            await queue.activateChild(child)
                            await queue.finishHelp(help.id)
                        }
                        try Task.checkCancellation()
                        guard await isRangeRunActive(id: id, runID: runID) else { throw CancellationError() }
                        let isHelper: Bool = if case .help = work { true } else { false }
                        let lease = HTTPRangeLease(id: UUID(), runID: runID, item: item,
                            control: HTTPRangeRequestControl(), isHelper: isHelper)
                        await registerRangeRequest(id: id, lease: lease)
                        await writer.registerRange(lease)
                        await queue.started(lease)
                        do {
                            let outcome = try await downloader.downloadManagedRange(source: source, lease: lease,
                                writer: writer, prepared: prepared, expectedETag: expectedETag,
                                expectedLastModified: expectedLastModified,
                                progress: { [weak self] bytes in
                                    await self?.persistManagedRangeProgress(id: id, lease: lease,
                                        writer: writer, bytes: bytes)
                                }, rateLimiter: rateLimiter, metrics: metrics, downloadID: id,
                                activity: await requestActivityHandler(for: id))
                            if outcome.reason == .complete, !(await rateLimiter.isLimited()) {
                                let telemetry = lease.control.snapshot()
                                let elapsed = downloadMetricsNow() - telemetry.started
                                // Achieved end-to-end goodput is a conservative
                                // helper estimate, even when local writes were
                                // a large share of a very fast request.
                                if elapsed > 0 {
                                    await recordManagedRangeRate(id: id, runID: runID,
                                        rate: Double(outcome.result.bytesWritten) * 1e9 / Double(elapsed),
                                        helper: lease.isHelper)
                                }
                            }
                            let position = await writer.rangePosition(lease.id)
                            var remaining: HTTPRangeWorkItem?
                            if outcome.reason == .reassigned, let position, position.next <= position.end {
                                remaining = .init(partID: item.partID, start: position.next, end: position.end,
                                    downloaded: item.downloaded + position.next - item.start)
                                await checkpointManagedRanges(id: id, runID: runID, writer: writer)
                            }
                            await retireRangeRequest(id: id, lease: lease)
                            await writer.unregisterRange(lease.id)
                            await queue.finished(lease, remaining: remaining)
                            await prepared.cancel()
                            await rangeConnectionBudget.release(reservation)
                            return outcome
                        } catch {
                            // Preserve final writes even if the task was paused
                            // before its last progress callback was delivered.
                            await checkpointManagedRanges(id: id, runID: runID, writer: writer)
                            await retireRangeRequest(id: id, lease: lease)
                            await writer.unregisterRange(lease.id)
                            await queue.finished(lease)
                            throw error
                        }
                    } catch {
                        await prepared.cancel()
                        throw error
                    }
                } catch {
                    await rangeConnectionBudget.release(reservation)
                    throw error
                }
            }
        } catch {
            if case HTTPRangeRuntimeError.noWork = error { await queue.returnWork(work) }
            else if case .help(let help) = work { await queue.finishHelp(help.id) }
            throw error
        }
    }

    private func recordManagedRangeRate(id: DownloadID, runID: UUID, rate: Double, helper: Bool) {
        guard rangeRuns[id] == runID, rate.isFinite, rate > 0 else { return }
        rangeRecentRates[id]?.record(rate: rate, at: downloadMetricsNow(), helper: helper)
    }

    private func isRangeRunActive(id: DownloadID, runID: UUID) -> Bool {
        rangeRuns[id] == runID && records[id]?.status == .downloading && !shuttingDown
    }

    private func registerRangeRequest(id: DownloadID, lease: HTTPRangeLease) {
        rangeRequests[id, default: [:]][lease.item.partID] = lease.id
    }

    private func retireRangeRequest(id: DownloadID, lease: HTTPRangeLease) {
        if rangeRequests[id]?[lease.item.partID] == lease.id {
            rangeRequests[id]?[lease.item.partID] = nil
        }
    }

    private func persistManagedRangeProgress(id: DownloadID, lease: HTTPRangeLease,
                                              writer: PartFileWriter, bytes: Int64) async {
        guard rangeRuns[id] == lease.runID,
              rangeRequests[id]?[lease.item.partID] == lease.id,
              var record = records[id], record.status == .downloading,
              let index = record.parts.firstIndex(where: { $0.id == lease.item.partID }),
              let end = record.parts[index].to else { return }
        let length = end - record.parts[index].from + 1
        record.parts[index].downloaded = min(length, max(record.parts[index].downloaded,
            lease.item.downloaded + bytes))
        record.parts[index].completed = record.parts[index].downloaded == length
        record.downloadedBytes = record.parts.reduce(0) { $0 + $1.downloaded }
        record.updatedAt = Date()
        records[id] = record
        // The live counters are UI progress. Only a synchronized writer
        // snapshot is allowed to become a resumable checkpoint.
        if !rangeStructuralUpdates.contains(id), shouldPersistProgress(id: id,
            downloadedBytes: record.downloadedBytes, force: record.parts[index].completed) {
            await checkpointManagedRanges(id: id, runID: lease.runID, writer: writer)
        }
        if shouldEmitProgress(id: id, force: record.parts[index].completed) {
            emit(.updated(records[id] ?? record))
        }
    }

    private func hasHTTPPartCapacity(id: DownloadID) -> Bool {
        guard let record = records[id] else { return false }
        return compactCompletedHTTPParts(record.parts, id: id).count < 128
    }

    private func commitManagedSplit(id: DownloadID, runID: UUID, help: HTTPRangeHelp,
                                    writer: PartFileWriter) async throws -> HTTPRangeWorkItem? {
        let candidate = await writer.rangeSnapshots().first(where: { $0.lease.id == help.parentID })
        let now = downloadMetricsNow()
        guard isRangeRunActive(id: id, runID: runID), schedulerConfiguration.dynamicPartCreation,
              !rangeStructuralUpdates.contains(id), hasHTTPPartCapacity(id: id),
              now - min(now, help.offeredAt) <= 2_000_000_000,
              let highestID = rangePartHighWater[id], highestID < Int.max,
              let candidate, !candidate.splitPending,
              candidate.telemetry.phase == .receiving || candidate.telemetry.phase == .writing,
              now - min(now, candidate.telemetry.lastByte) <= 2_000_000_000 else { return nil }
        rangeStructuralUpdates.insert(id)
        defer { rangeStructuralUpdates.remove(id) }
        let start = ContinuousClock.now
        guard let split = await writer.prepareRangeSplit(parentID: help.parentID, childPartID: highestID + 1,
            policy: HTTPRangeSplitPolicy(), holderRate: help.holderRate,
            helperRate: help.helperRate, setupSeconds: help.setupSeconds + rangeSaveCostSeconds) else { return nil }
        rangePartHighWater[id] = highestID + 1
        do {
            let positions = try await writer.synchronizedRangePositions()
            guard rangeRuns[id] == runID, var updated = records[id],
                  let parent = updated.parts.firstIndex(where: { $0.id == split.parentPartID }) else {
                throw CancellationError()
            }
            updated.parts[parent].to = split.child.start - 1
            updated.parts.append(.init(id: split.child.partID, from: split.child.start,
                                      to: split.child.end))
            applyRangePositions(positions, to: &updated)
            updated.parts = compactCompletedHTTPParts(updated.parts, id: id)
            guard updated.parts.count <= 128 else {
                throw DownloadCoreError.responseMismatch("HTTP Range 工作块数量超出上限")
            }
            updated.updatedAt = Date()
            updated.revision += 1
            records[id] = updated
            let accepted = try await store.save(updated)
            guard accepted else { throw CancellationError() }
            let canRun = isRangeRunActive(id: id, runID: runID) && !Task.isCancelled
            await writer.resolveRangeSplit(split, accepted: canRun)
            rangeSaveCostSeconds = min(2, max(0.001, (rangeSaveCostSeconds +
                Double(downloadMetricsNanoseconds(ContinuousClock.now - start)) / 1e9) / 2))
            emit(.updated(records[id] ?? updated))
            return canRun ? split.child : nil
        } catch {
            await writer.resolveRangeSplit(split, accepted: false)
            throw error
        }
    }

    private func applyRangePositions(_ positions: [Int: Int64], to record: inout DownloadRecord) {
        for index in record.parts.indices {
            guard let end = record.parts[index].to else { continue }
            // Completed adjacent parts may have been compacted under one
            // retired ID. Its old per-request cursor must not shorten that
            // already synchronized combined prefix in later checkpoints.
            if let next = positions[record.parts[index].id],
               !record.parts[index].completed || rangeRequests[record.id]?[record.parts[index].id] != nil {
                record.parts[index].downloaded = max(0,
                    min(end - record.parts[index].from + 1, next - record.parts[index].from))
            }
            record.parts[index].completed = record.parts[index].downloaded == end - record.parts[index].from + 1
        }
        record.downloadedBytes = record.parts.reduce(0) { $0 + $1.downloaded }
    }

    private func compactCompletedHTTPParts(_ parts: [DownloadPart], id: DownloadID) -> [DownloadPart] {
        var result: [DownloadPart] = []
        let live = Set(rangeRequests[id]?.keys.map { $0 } ?? [])
        for part in parts.sorted(by: { $0.from < $1.from }) {
            if part.completed, !live.contains(part.id), let last = result.last,
               last.completed, !live.contains(last.id), last.to.map({ $0 + 1 == part.from }) == true {
                result[result.count - 1].to = part.to
                result[result.count - 1].downloaded += part.downloaded
            } else { result.append(part) }
        }
        return result
    }

    private func checkpointManagedRanges(id: DownloadID, runID: UUID, writer: PartFileWriter) async {
        guard rangeRuns[id] == runID, !rangeStructuralUpdates.contains(id) else { return }
        rangeStructuralUpdates.insert(id)
        defer { rangeStructuralUpdates.remove(id) }
        do {
            let positions = try await writer.synchronizedRangePositions()
            guard rangeRuns[id] == runID, var record = records[id],
                  record.status == .downloading || record.status == .paused else { return }
            applyRangePositions(positions, to: &record)
            record.revision += 1
            records[id] = record
            try await store.save(record)
        } catch { reportPersistenceFailure("range final positions", id: id, error: error) }
    }

    private func downloadRangeWithBudget(
        source: DownloadSource,
        item: HTTPRangeWorkItem,
        writer: PartFileWriter,
        expectedETag: String?,
        expectedLastModified: String?,
        id: DownloadID,
        rateLimiter: DownloadRateLimiter
    ) async throws -> HTTPRangeRequestResult {
        // Acquire reservations in the same order as ordinary requests. This
        // prevents a low FD limit and a saturated Range budget from forming a
        // cross-resource wait cycle between workers.
        return try await withHTTPFileDescriptorLease(
            budget: fileDescriptorBudget,
            downloadID: id
        ) { [self] in
            let lease = try await self.rangeConnectionBudget.acquire(taskID: id)
            let requestStartedAt = ContinuousClock.now
            do {
                let result = try await self.downloader.downloadRange(
                    source: source,
                    start: item.start,
                    end: item.end,
                    writer: writer,
                    expectedETag: expectedETag,
                    expectedLastModified: expectedLastModified,
                    progress: { [weak self] bytes in
                        await self?.persistPartProgress(
                            id: id,
                            partID: item.partID,
                            downloaded: item.downloaded + bytes
                        )
                    },
                    rateLimiter: rateLimiter,
                    metrics: self.metrics,
                    downloadID: id,
                    fileDescriptorBudget: nil,
                    activity: self.requestActivityHandler(for: id)
                )
                await self.rangeConnectionBudget.release(lease)
                return HTTPRangeRequestResult(
                    result: result,
                    elapsed: ContinuousClock.now - requestStartedAt
                )
            } catch {
                await self.rangeConnectionBudget.release(lease)
                throw error
            }
        }
    }

    private func setActiveConnection(for id: DownloadID, active: Bool) {
        let previous = activeConnectionCounts[id] ?? 0
        let current = max(0, previous + (active ? 1 : -1))
        guard current != previous else { return }
        if current == 0 {
            activeConnectionCounts[id] = nil
        } else {
            activeConnectionCounts[id] = current
        }
        emit(.activeConnectionCountChanged(id: id, count: current))
    }

    private func requestActivityHandler(for id: DownloadID) -> HTTPRequestActivityHandler {
        { [weak self] active in
            await self?.setActiveConnection(for: id, active: active)
        }
    }

    private func resetActiveConnectionCount(for id: DownloadID) {
        guard activeConnectionCounts.removeValue(forKey: id) != nil else { return }
        emit(.activeConnectionCountChanged(id: id, count: 0))
    }

    private func makeHTTPParts(
        totalBytes: Int64,
        existingLength: Int64,
        count: Int,
        minimumPartSize: Int64
    ) -> [DownloadPart] {
        guard totalBytes > 0 else { return [] }
        let minimumPartCount = max(1, totalBytes / max(1, minimumPartSize))
        // Keep several unstarted pieces per active worker so a fast worker can
        // take over the tail of a slow worker. The minimum-size bound still
        // prevents this multiplier from creating tiny pieces on large files.
        let targetPartCount = min(Int64(max(1, count)) * 4, 128)
        let boundedPartCount = min(targetPartCount, minimumPartCount)
        let partCount = Int(min(128, boundedPartCount))
        let baseChunkSize = totalBytes / Int64(partCount)
        let remainder = totalBytes % Int64(partCount)
        var parts: [DownloadPart] = []
        var from: Int64 = 0
        for index in 0..<partCount {
            let length = baseChunkSize + (Int64(index) < remainder ? 1 : 0)
            guard length > 0 else { break }
            let to = from + length - 1
            let downloaded = max(0, min(length, existingLength - from))
            parts.append(DownloadPart(
                id: index,
                from: from,
                to: to,
                downloaded: downloaded,
                completed: downloaded == length
            ))
            from = to + 1
        }
        return parts
    }

    private func recordHostPerformance(
        id: DownloadID,
        store: HostPerformanceStore,
        key: HostPerformanceKey,
        controller: HTTPRangeConcurrencyController,
        startedAt: ContinuousClock.Instant,
        bytesWritten: Int64,
        succeeded: Bool
    ) async {
        let observation = await controller.observation()
        if succeeded, rangeStrategy != .baseline {
            // Explicit speed caps and runs consisting solely of a resumed
            // tail provide no steady-state host bandwidth observation.
            guard !(await activeRateLimiters[id]?.isLimited() ?? false),
                  observation.stableGoodputBytesPerSecond != nil else { return }
        }
        let elapsedNanoseconds = max(
            1,
            downloadMetricsNanoseconds(ContinuousClock.now - startedAt)
        )
        let goodput = succeeded && bytesWritten > 0
            ? (rangeStrategy == .baseline ? nil : observation.stableGoodputBytesPerSecond)
                ?? (Double(bytesWritten) * 1_000_000_000 / Double(elapsedNanoseconds))
            : nil
        do {
            let updated = try await store.observe(
                key: key,
                succeeded: succeeded,
                preferredConnectionLimit: succeeded ? observation.stableLimit : nil,
                goodputBytesPerSecond: goodput
            )
            hostPerformance[key] = updated
        } catch {
            fputs(
                "CoolDownloadCore: unable to save host performance cache: \(error)\n",
                stderr
            )
        }
    }

    private func validateHTTPParts(
        _ parts: [DownloadPart],
        totalBytes: Int64
    ) throws -> [DownloadPart] {
        let sorted = parts.sorted { $0.from < $1.from }
        guard !sorted.isEmpty, totalBytes > 0 else {
            throw DownloadCoreError.responseMismatch("HTTP 范围元数据为空")
        }
        var expectedFrom: Int64 = 0
        for part in sorted {
            guard part.from == expectedFrom,
                  let to = part.to,
                  to >= part.from,
                  part.downloaded >= 0,
                  part.downloaded <= to - part.from + 1 else {
                throw DownloadCoreError.responseMismatch("HTTP 范围元数据不连续")
            }
            expectedFrom = to + 1
        }
        guard expectedFrom == totalBytes else {
            throw DownloadCoreError.responseMismatch("HTTP 范围元数据未覆盖完整资源")
        }
        return sorted.map { part in
            var normalized = part
            normalized.completed = normalized.downloaded == normalized.to! - normalized.from + 1
            return normalized
        }
    }

    private func contiguousPartBytes(_ parts: [DownloadPart]) throws -> Int64 {
        var total: Int64 = 0
        for part in parts {
            guard part.downloaded >= 0 else {
                throw DownloadCoreError.responseMismatch("已下载范围长度不能为负数")
            }
            total += part.downloaded
        }
        return total
    }

    private func persistPartProgress(
        id: DownloadID,
        partID: Int,
        downloaded: Int64
    ) async {
        guard var record = records[id], record.status == .downloading,
              let index = record.parts.firstIndex(where: { $0.id == partID }),
              let to = record.parts[index].to else { return }
        let maximum = to - record.parts[index].from + 1
        record.parts[index].downloaded = min(max(0, downloaded), maximum)
        record.parts[index].completed = record.parts[index].downloaded == maximum
        record.downloadedBytes = record.parts.reduce(0) { $0 + $1.downloaded }
        record.updatedAt = Date()
        records[id] = record
        let force = record.parts[index].completed
        if !rangeStructuralUpdates.contains(id), shouldPersistProgress(
            id: id,
            downloadedBytes: record.downloadedBytes,
            force: force
        ) {
            record.revision += 1
            records[id] = record
            do {
                try await store.save(record)
            } catch {
                reportPersistenceFailure("range progress", id: id, error: error)
            }
        }
        if shouldEmitProgress(id: id, force: force) {
            emit(.updated(records[id] ?? record))
        }
    }

    private func persistProgress(id: DownloadID, bytes: Int64) async {
        guard var record = records[id], record.status == .downloading else {
            return
        }
        record.downloadedBytes = bytes
        record.updatedAt = Date()
        records[id] = record
        if shouldPersistProgress(id: id, downloadedBytes: bytes) {
            record.revision += 1
            records[id] = record
            do {
                try await store.save(record)
            } catch {
                reportPersistenceFailure("progress", id: id, error: error)
            }
        }
        if shouldEmitProgress(id: id) {
            emit(.updated(records[id] ?? record))
        }
    }

    private func shouldPersistProgress(
        id: DownloadID,
        downloadedBytes: Int64,
        force: Bool = false
    ) -> Bool {
        let now = ContinuousClock.now
        if !force,
           let lastPersistence = lastProgressPersistence[id],
           now - lastPersistence < Self.progressPersistenceInterval,
           downloadedBytes - (lastProgressPersistenceBytes[id] ?? 0)
                < Self.progressPersistenceByteInterval {
            return false
        }
        lastProgressPersistence[id] = now
        lastProgressPersistenceBytes[id] = downloadedBytes
        return true
    }

    private func shouldEmitProgress(id: DownloadID, force: Bool = false) -> Bool {
        let now = ContinuousClock.now
        if !force,
           let lastEvent = lastProgressEvent[id],
           now - lastEvent < Self.progressEventInterval {
            return false
        }
        lastProgressEvent[id] = now
        return true
    }

    private func persistHLSProgress(
        id: DownloadID,
        bytes: Int64,
        segmentIndex: Int,
        segmentCount: Int,
        segmentBytes: Int64,
        snapshot: HLSResumeSnapshot
    ) async {
        guard var record = records[id], record.status == .downloading else {
            return
        }
        // A successfully written media segment is concrete evidence that this
        // HLS task can resume at a persisted segment boundary.
        record.supportsResume = true
        record.downloadedBytes = bytes
        record.hlsResumeSnapshot = snapshot
        let segmentStart = max(0, bytes - segmentBytes)
        if !record.parts.contains(where: { $0.id == segmentIndex }) {
            record.parts.append(DownloadPart(
                id: segmentIndex,
                from: segmentStart,
                to: max(segmentStart, bytes - 1),
                downloaded: segmentBytes,
                completed: true
            ))
        } else if let index = record.parts.firstIndex(where: { $0.id == segmentIndex }) {
            record.parts[index].from = segmentStart
            record.parts[index].to = max(segmentStart, bytes - 1)
            record.parts[index].downloaded = segmentBytes
            record.parts[index].completed = true
        }
        record.parts.sort { $0.id < $1.id }
        record.updatedAt = Date()
        record.revision += 1
        records[id] = record
        do {
            try await store.save(record)
        } catch {
            reportPersistenceFailure("HLS progress", id: id, error: error)
        }
        emit(.updated(record))
    }

    private func persistHLSManifestSnapshot(
        id: DownloadID,
        snapshot: HLSResumeSnapshot,
        renditions: [HLSRendition]
    ) async {
        guard var record = records[id],
              record.status == .downloading,
              record.hlsResumeSnapshot != snapshot || record.hlsRenditions != renditions else {
            return
        }
        record.hlsResumeSnapshot = snapshot
        record.hlsRenditions = renditions
        record.updatedAt = Date()
        record.revision += 1
        records[id] = record
        do {
            try await store.save(record)
        } catch {
            reportPersistenceFailure("HLS manifest", id: id, error: error)
        }
        emit(.updated(record))
    }

    private func hostSettings(for link: String) -> PerHostSettingsItem? {
        guard let host = URL(string: link)?.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        return perHostSettings
            .sorted { lhs, rhs in
                let lhsWildcards = lhs.host.filter { $0 == "*" }.count
                let rhsWildcards = rhs.host.filter { $0 == "*" }.count
                if lhsWildcards != rhsWildcards { return lhsWildcards < rhsWildcards }
                return lhs.host.count > rhs.host.count
            }
            .first { $0.matches(host: host) }
    }

    private func effectiveThreadCount(_ record: DownloadRecord) -> Int {
        guard schedulerConfiguration.dynamicPartCreation || !record.parts.isEmpty else { return 1 }
        if let taskCount = record.taskSettings?.threadCount {
            return min(max(1, taskCount), 64)
        }
        if let hostCount = hostSettings(for: record.source.link)?.threadCount {
            return min(max(1, hostCount), 64)
        }

        // A learned host profile is an initial-stage hint, not a hard ceiling.
        // Keeping the configured ceiling here lets the controller probe a
        // faster stage again when network conditions improve or the profile is
        // conservative. The profile is applied as `initialLimit` when the
        // range scheduler is created below.
        return min(
            max(1, schedulerConfiguration.maxConnectionsPerDownload),
            64
        )
    }

    private func effectiveLocalSpeedLimit(_ record: DownloadRecord) -> Int64 {
        let hostLimit = hostSettings(for: record.source.link)?.speedLimit
        return max(0, record.taskSettings?.speedLimit ?? hostLimit ?? 0)
    }

    private func makeRateLimiter(for record: DownloadRecord) -> DownloadRateLimiter {
        DownloadRateLimiter(
            bytesPerSecond: effectiveLocalSpeedLimit(record),
            parent: globalRateLimiter
        )
    }

    private func effectiveSource(_ source: DownloadSource) async throws -> DownloadSource {
        guard source.credentialReference == nil else {
            throw DownloadCoreError.sourceRefreshRequired(.credentialsUnavailable)
        }
        var source = source
        var headers = source.headers ?? [:]

        func hasHeader(_ name: String) -> Bool {
            headers.keys.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
        }

        let hostSettings = hostSettings(for: source.link)
        let hostUserAgent = hostSettings?.userAgent?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let userAgent = hostUserAgent.isEmpty ? schedulerConfiguration.userAgent : hostUserAgent
        if let userAgent, !hasHeader("User-Agent") {
            headers["User-Agent"] = userAgent
        }
        if let downloadPage = source.downloadPage,
           !downloadPage.isEmpty,
           source.browserEntryLink == nil || HTTPRequestHeaderPolicy.sameOrigin(URL(string: source.link), URL(string: downloadPage)),
           !hasHeader("Referer") {
            headers["Referer"] = downloadPage
        }
        if let username = hostSettings?.username,
           !username.isEmpty,
           !hasHeader("Authorization"),
           let password = hostSettings?.password {
            let credentials = "\(username):\(password)"
            headers["Authorization"] = "Basic \(Data(credentials.utf8).base64EncodedString())"
        }
        if !headers.isEmpty {
            source.headers = headers
        }
        return source
    }

    private func sourceRefreshReason(for error: Error) -> DownloadSourceRefreshReason? {
        guard let error = error as? DownloadCoreError else { return nil }
        switch error {
        case .httpStatus(let status) where status == 401 || status == 403:
            return .authenticationRequired
        case .sourceRefreshRequired(let reason):
            return reason
        default:
            return nil
        }
    }

    private func validateSourceIdentity(
        record: DownloadRecord,
        metadata: SourcePatchMetadata
    ) throws {
        let hasPersistedBytes = record.downloadedBytes > 0
            || record.parts.contains { $0.downloaded > 0 }
        guard hasPersistedBytes else { return }
        switch metadata {
        case .hls(let resolved):
            guard record.source.kind == .hls,
                  record.hlsResumeSnapshot?.fingerprint == resolved.fingerprint else {
                throw DownloadCoreError.resourceChanged
            }
            return
        case .http(let metadata):
            guard record.source.kind == .http else {
                throw DownloadCoreError.resourceChanged
            }
            guard metadata.supportsRanges else {
                throw DownloadCoreError.resumeNotSupported
            }
            guard let oldTotal = record.totalBytes,
                  let newTotal = metadata.totalBytes,
                  oldTotal == newTotal else {
                throw DownloadCoreError.resourceChanged
            }
            if let oldETag = record.etag,
               isStrongETag(oldETag) {
                guard let newETag = metadata.etag,
                      isStrongETag(newETag),
                      newETag == oldETag else {
                    throw DownloadCoreError.resourceChanged
                }
                return
            }
            if let oldLastModified = record.lastModified {
                guard metadata.lastModified == oldLastModified else {
                    throw DownloadCoreError.resourceChanged
                }
                return
            }
            throw DownloadCoreError.resourceChanged
        }
    }

    private func isStrongETag(_ value: String) -> Bool {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !normalized.lowercased().hasPrefix("w/") && !normalized.isEmpty
    }


    private func emit(_ event: DownloadEvent) {
        guard metricsEnabled else {
            subscribers.values.forEach { $0.yield(event) }
            return
        }
        let startedAt = downloadMetricsNow()
        subscribers.values.forEach { $0.yield(event) }
        let descriptor: (id: DownloadID?, name: String)
        switch event {
        case .created(let record):
            descriptor = (record.id, "created")
        case .updated(let record):
            descriptor = (record.id, "updated")
        case .removed(let id):
            descriptor = (id, "removed")
        case .activeConnectionCountChanged(let id, _):
            descriptor = (id, "activeConnectionCountChanged")
        }
        metrics.record(.eventPublished(
            id: descriptor.id,
            eventName: descriptor.name,
            subscriberCount: subscribers.count,
            elapsedNanoseconds: downloadMetricsElapsed(since: startedAt)
        ))
    }

    private func emitQueueEvent(_ event: DownloadQueueEvent) {
        queueEventSubscribers.values.forEach { $0.yield(event) }
    }

    private func reportPersistenceFailure(_ context: String, id: DownloadID, error: Error) {
        // A caller may remove a temporary data root while an already-cancelled
        // task is unwinding. There is no durable target to report in that
        // case; retain diagnostics for real storage failures only.
        guard FileManager.default.fileExists(atPath: store.rootURL.path) else { return }
        fputs("CoolDownloadCore: failed to persist \(context) for \(id)\n", stderr)
        guard var record = records[id] else { return }
        record.status = .failed
        record.error = "无法保存下载状态，已停止任务并保留文件。请检查磁盘空间与目录权限后重试。"
        record.updatedAt = Date()
        record.revision += 1
        records[id] = record
        tasks[id]?.cancel()
        emit(.updated(record))
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
    }

    private func removeQueueEventSubscriber(_ id: UUID) {
        queueEventSubscribers[id] = nil
    }

    private func canReplaceAutomaticFileName(_ record: DownloadRecord) -> Bool {
        guard record.source.suggestedName?.nilIfBlank == nil else { return false }
        let fallbackName = DownloadFileNameResolver.pathOrHost(fromURL: record.source.link)
        let queryName = DownloadFileNameResolver.fromURLQuery(record.source.link)
        return record.name == fallbackName
            || record.name == queryName
            || record.name == "download-\(record.id)"
            || record.name == previewAutomaticNames[record.id]
    }

    private func resolvedCompletionName(
        for record: DownloadRecord,
        serverFileName: String?
    ) -> String {
        guard canReplaceAutomaticFileName(record),
              let serverFileName,
              let candidate = try? validatedName(serverFileName),
              candidate != record.name else {
            return record.name
        }

        return availableFileName(
            for: candidate,
            in: URL(fileURLWithPath: record.folder, isDirectory: true),
            excluding: record.id
        )
    }

    /// Produces a destination that cannot collide with an existing filesystem
    /// entry or an unfinished task reservation. Completed records only remain
    /// relevant while their destination file is present on disk.
    private func availableFileName(
        for requestedName: String,
        in folder: URL,
        excluding excludedID: DownloadID? = nil
    ) -> String {
        var suffix = 0
        var candidate = requestedName
        while isFileNameReserved(candidate, in: folder, excluding: excludedID) {
            suffix += 1
            candidate = numberedFileName(requestedName, suffix: suffix)
        }
        return candidate
    }

    private func isFileNameReserved(
        _ name: String,
        in folder: URL,
        excluding excludedID: DownloadID?
    ) -> Bool {
        let destination = folder.appendingPathComponent(name).standardizedFileURL
        let incomplete: URL? = schedulerConfiguration.appendExtensionToIncompleteDownloads
            ? folder.appendingPathComponent("\(name).cooldm.part").standardizedFileURL
            : nil

        if FileManager.default.fileExists(atPath: destination.path)
            || (incomplete.map { FileManager.default.fileExists(atPath: $0.path) } ?? false) {
            return true
        }

        if pendingDestinations.contains(where: { id, paths in
            id != excludedID && (paths.contains(destination)
                || incomplete.map(paths.contains) == true)
        }) { return true }

        return records.values.contains { record in
            guard record.id != excludedID, record.status != .completed else { return false }
            let recordDestination = record.destinationURL.standardizedFileURL
            let recordIncomplete = record.incompleteURL.standardizedFileURL
            return recordDestination == destination
                || recordIncomplete == destination
                || incomplete.map { $0 == recordDestination || $0 == recordIncomplete } == true
        }
    }

    private func numberedFileName(_ name: String, suffix: Int) -> String {
        let compoundExtensions = [".tar.lzma", ".tar.bz2", ".tar.gz", ".tar.lz", ".tar.xz", ".tar.zst"]
        let lowercased = name.lowercased()
        if let compoundExtension = compoundExtensions.first(where: { lowercased.hasSuffix($0) }) {
            let extensionStart = name.index(name.endIndex, offsetBy: -compoundExtension.count)
            return "\(name[..<extensionStart]) (\(suffix))\(name[extensionStart...])"
        }

        let pathExtension = (name as NSString).pathExtension
        guard !pathExtension.isEmpty else {
            return "\(name) (\(suffix))"
        }
        let extensionSuffix = ".\(pathExtension)"
        let extensionStart = name.index(name.endIndex, offsetBy: -extensionSuffix.count)
        return "\(name[..<extensionStart]) (\(suffix))\(name[extensionStart...])"
    }

    private func validatedName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else {
            throw DownloadCoreError.invalidName(name)
        }
        return trimmed
    }
}

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
