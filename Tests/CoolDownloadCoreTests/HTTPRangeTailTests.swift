import Foundation
import Testing
@testable import CoolDownloadCore

@Suite("HTTP Range tail ownership", .serialized, .timeLimit(.minutes(1)))
struct HTTPRangeTailTests {
    @Test("a prepared split clips late parent chunks and retains retired positions")
    func splitWriteOwnership() async throws {
        let root = try directory()
        defer { trash(root) }
        let record = record(root)
        let writer = try PartFileWriter(record: record)
        let parent = lease(start: 0, end: 31)
        await writer.registerRange(parent)
        let payload = Data(0..<32)
        _ = try await writer.writeRange(Data(payload.prefix(8)), at: 0, leaseID: parent.id)
        let split = try #require(await writer.prepareRangeSplit(parentID: parent.id, childPartID: 1,
            policy: .init(minimumPiece: 2, minimumSavingsSeconds: 0, minimumSavingsRatio: 0),
            holderRate: 1, helperRate: 3, setupSeconds: 0))
        #expect(split.child.start == 14)
        let clipped = try await writer.writeRange(Data(payload.dropFirst(8)), at: 8, leaseID: parent.id)
        #expect(clipped.written == 6)
        #expect(clipped.nextOffset == 14)
        #expect(clipped.atBoundary)
        let waiting = Task { await writer.waitForRangeSplit(parent.id) }
        await writer.resolveRangeSplit(split, accepted: true)
        await waiting.value
        let child = HTTPRangeLease(id: UUID(), runID: parent.runID, item: split.child,
                                   control: HTTPRangeRequestControl())
        await writer.registerRange(child)
        _ = try await writer.writeRange(Data(payload.dropFirst(14)), at: 14, leaseID: child.id)
        let late = try await writer.writeRange(Data(repeating: 255, count: 18), at: 14, leaseID: parent.id)
        #expect(late.written == 0)
        await writer.unregisterRange(parent.id)
        await writer.unregisterRange(child.id)
        let positions = try await writer.synchronizedRangePositions()
        #expect(positions == [0: 14, 1: 32])
        #expect(try Data(contentsOf: record.incompleteURL) == payload)
        await #expect(throws: HTTPRangeRuntimeError.self) {
            _ = try await writer.writeRange(Data([255]), at: 14, leaseID: parent.id)
        }
    }

    @Test("failed structural persistence never authorizes the child")
    func failedSplitSave() async throws {
        let root = try directory()
        defer { trash(root) }
        let store = try DownloadStore(rootURL: root)
        var record = record(root)
        record.totalBytes = 32
        record.parts = [.init(id: 0, from: 0, to: 31)]
        #expect(try await store.save(record))
        let writer = try PartFileWriter(record: record)
        let parent = lease(start: 0, end: 31)
        await writer.registerRange(parent)
        let split = try #require(await writer.prepareRangeSplit(parentID: parent.id, childPartID: 1,
            policy: .init(minimumPiece: 2, minimumSavingsSeconds: 0, minimumSavingsRatio: 0),
            holderRate: 1, helperRate: 1, setupSeconds: 0))
        // A duplicate part identity is a real metadata validation failure. The
        // transaction must retain the original complete range on disk.
        var invalid = record
        invalid.revision += 1
        invalid.parts.append(.init(id: 0, from: 8, to: 31))
        await #expect(throws: (any Error).self) { try await store.save(invalid) }
        await writer.resolveRangeSplit(split, accepted: false)
        #expect(try await store.load().first?.parts == record.parts)
        let receipt = try await writer.writeRange(Data([255]), at: 0, leaseID: parent.id)
        #expect(receipt.written == 0)
        #expect(await writer.rangePosition(parent.id)?.reason == .reassigned)
        await writer.unregisterRange(parent.id)
    }

    @Test("an older layout cannot replace an accepted split")
    func staleSplitSave() async throws {
        let root = try directory()
        defer { trash(root) }
        let store = try DownloadStore(rootURL: root)
        var original = record(root)
        original.parts = [.init(id: 0, from: 0, to: 31)]
        original.revision = 1
        var split = original
        split.parts = [.init(id: 0, from: 0, to: 15), .init(id: 1, from: 16, to: 31)]
        split.revision = 2
        #expect(try await store.save(split))
        #expect(try await !store.save(original))
        #expect(try await store.load().first?.parts == split.parts)
    }

    @Test("reassignment waits for the old response to end and rejects late writes")
    func reassignWaitsForTransport() async throws {
        let root = try directory()
        defer { trash(root) }
        let record = record(root)
        let writer = try PartFileWriter(record: record)
        let lease = lease(start: 0, end: 31)
        await writer.registerRange(lease)
        let started = TailSignal(), cancelled = TailSignal(), completed = TailSignal()
        let completion = TailSignal()
        let pair = AsyncThrowingStream<Data, Error>.makeStream()
        let transport = TailTransport { _ in
            await started.open()
            return HTTPTransportResponse(statusCode: 206,
                headers: ["Content-Range": "bytes 0-31/32", "ETag": "\"v1\""],
                body: pair.stream, cancelBody: {
                    pair.continuation.finish(throwing: CancellationError())
                    Task { await cancelled.open() }
                }, waitForCompletion: { _ = await completion.wait() })
        }
        let downloader = HTTPDownloader(transport: transport)
        let prepared = try await downloader.prepareRangeResponse()
        let request = Task {
            let result = try await downloader.downloadManagedRange(source: record.source,
                lease: lease, writer: writer, prepared: prepared, expectedETag: "\"v1\"",
                expectedLastModified: nil, progress: { _ in }, rateLimiter: nil,
                metrics: NoopDownloadMetricsSink(), downloadID: 1, activity: nil)
            await completed.open()
            return result
        }
        _ = await started.wait()
        #expect(await writer.revokeRange(lease.id))
        _ = await cancelled.wait()
        #expect(!(await completed.isOpen))
        let late = try await writer.writeRange(Data([255]), at: 0, leaseID: lease.id)
        #expect(late.written == 0)
        await completion.open()
        let result = try await request.value
        #expect(result.reason == .reassigned)
        #expect(result.result.bytesWritten == 0)
        await writer.unregisterRange(lease.id)
    }

    @Test("a stalled request can be retired before headers arrive")
    func cancelBeforeHeaders() async throws {
        let root = try directory()
        defer { trash(root) }
        let record = record(root)
        let writer = try PartFileWriter(record: record)
        let lease = lease(start: 0, end: 31)
        await writer.registerRange(lease)
        let started = TailSignal(), cancelled = TailSignal()
        let transport = TailTransport { _ in
            await started.open()
            do { try await Task.sleep(for: .seconds(3600)) }
            catch { await cancelled.open(); throw error }
            throw URLError(.timedOut)
        }
        let downloader = HTTPDownloader(transport: transport)
        let prepared = try await downloader.prepareRangeResponse()
        let task = Task {
            try await downloader.downloadManagedRange(source: record.source, lease: lease,
                writer: writer, prepared: prepared, expectedETag: nil, expectedLastModified: nil,
                progress: { _ in }, rateLimiter: nil, metrics: NoopDownloadMetricsSink(),
                downloadID: 1, activity: nil)
        }
        _ = await started.wait()
        #expect(await writer.revokeRange(lease.id))
        #expect(try await task.value.reason == .reassigned)
        #expect(await cancelled.isOpen)
        await writer.unregisterRange(lease.id)
    }

    @Test("retirement never masks validator errors or invalid body lengths", arguments: ["validator", "short", "long"])
    func protocolErrorsSurvive(problem: String) async throws {
        let changedValidator = problem == "validator"
        let root = try directory()
        defer { trash(root) }
        let record = record(root)
        let writer = try PartFileWriter(record: record)
        let lease = lease(start: 0, end: 31)
        await writer.registerRange(lease)
        let transport = TailTransport { _ in
            if changedValidator { _ = await writer.revokeRange(lease.id) }
            return .init(statusCode: 206,
                headers: ["Content-Range": "bytes 0-31/32", "ETag": changedValidator ? "\"v2\"" : "\"v1\""],
                body: AsyncThrowingStream { continuation in
                    if problem == "long" {
                        continuation.yield(Data(repeating: 1, count: 32))
                        continuation.yield(Data([2]))
                    } else { continuation.yield(Data([1, 2])) }
                    continuation.finish()
                })
        }
        let downloader = HTTPDownloader(transport: transport)
        let prepared = try await downloader.prepareRangeResponse()
        do {
            _ = try await downloader.downloadManagedRange(source: record.source, lease: lease,
                writer: writer, prepared: prepared, expectedETag: "\"v1\"", expectedLastModified: nil,
                progress: { _ in }, rateLimiter: nil, metrics: NoopDownloadMetricsSink(), downloadID: 1,
                activity: nil)
            Issue.record("protocol error was hidden")
        } catch let error as DownloadCoreError {
            if changedValidator { #expect(error == .resourceChanged) }
            else { guard case .responseMismatch = error else { throw error } }
        }
        await writer.unregisterRange(lease.id)
    }

    @Test("unused helper reservations return their response memory exactly once")
    func unusedResponseReservation() async throws {
        let budget = HTTPResponseBufferBudget(capacity: URLSessionHTTPTransport.responseBufferReservation)
        let transport = URLSessionHTTPTransport(responseBufferBudget: budget)
        let prepared = try await transport.prepareResponse()
        #expect(await budget.usage().activeBytes == URLSessionHTTPTransport.responseBufferReservation)
        await prepared.cancel()
        await prepared.cancel()
        #expect(await budget.usage().activeBytes == 0)
        #expect(await budget.usage().waiting == 0)
        await #expect(throws: CancellationError.self) {
            _ = try await prepared.start(URLRequest(url: URL(string: "https://unused.invalid")!))
        }
        #expect(await budget.usage().activeBytes == 0)
    }

    @Test("sampling excludes warmup and local waits and detects header stalls")
    func samplingBoundaries() {
        let lease = lease(start: 0, end: 16_000_000)
        func sample(_ second: UInt64, bytes: Int64, blocked: UInt64 = 0,
                    phase: HTTPRangeRequestControl.Phase = .receiving,
                    first: UInt64? = 1) -> HTTPRangeSnapshot {
            .init(lease: lease, nextOffset: bytes, allowedEnd: lease.item.end, splitPending: false,
                telemetry: .init(received: bytes, started: 0, firstByte: first,
                    lastByte: first == nil ? 0 : second * 1_000_000_000,
                    blockedNanoseconds: blocked * 1_000_000_000, phase: phase))
        }
        var sampler = HTTPRangeTelemetrySampler()
        #expect(!sampler.measure(sample(1, bytes: 100), at: 1_000_000_000).valid)
        #expect(!sampler.measure(sample(2, bytes: 200), at: 2_000_000_000).valid)
        #expect(sampler.measure(sample(3, bytes: 300), at: 3_000_000_000).valid)
        #expect(!sampler.measure(sample(4, bytes: 400, blocked: 1, phase: .limited), at: 4_000_000_000).valid)
        #expect(!sampler.measure(sample(5, bytes: 500, blocked: 1), at: 5_000_000_000).valid)
        #expect(sampler.measure(sample(6, bytes: 600, blocked: 1), at: 6_000_000_000).valid)
        #expect(sampler.measure(sample(7, bytes: 700, blocked: 1, phase: .writing), at: 7_000_000_000).valid)
        #expect(!sampler.measure(sample(8, bytes: 800, blocked: 2, phase: .writing), at: 8_000_000_000).valid)
        var connecting = HTTPRangeTelemetrySampler()
        #expect(!connecting.measure(sample(1, bytes: 0, phase: .connecting, first: nil), at: 1_000_000_000).stalled)
        #expect(connecting.measure(sample(6, bytes: 0, phase: .connecting, first: nil), at: 6_000_000_000).stalled)
    }

    @Test("a single active resumed range can wake an idle helper without learning the tail as host bandwidth")
    func singleResumeQueue() async throws {
        let queue = HTTPRangeWorkQueue(parts: [.init(id: 0, from: 0, to: 1_000_000, downloaded: 10)])
        let controller = HTTPRangeConcurrencyController(maximum: 2)
        let first = try #require(await queue.nextWork())
        guard case .pending(let item) = first else { Issue.record("expected resumed work"); return }
        #expect(item.start == 10)
        let active = lease(start: item.start, end: item.end)
        await queue.started(active)
        // A previous concurrency-stage backoff must not strand a verified
        // tail behind the normal ten-second throughput-probe cooldown.
        _ = await controller.reportFailure()
        _ = await controller.reportWindow(goodput: 100, setupNanoseconds: 1,
            activeRequests: 1, canAddWork: true, valid: true, learn: false)
        #expect(await controller.waitForPermit(workerIndex: 1))
        #expect(await controller.observation().stableGoodputBytesPerSecond == nil)
        let waiting = Task { await queue.nextWork() }
        let help = HTTPRangeHelp(id: UUID(), parentID: active.id, holderRate: 1,
            helperRate: 1, setupSeconds: 0, offeredAt: 0)
        await queue.offerHelp(help)
        let work = try #require(await waiting.value)
        guard case .help(let claimed) = work else { Issue.record("expected helper"); return }
        #expect(claimed.id == help.id)
        await queue.finishHelp(claimed.id)
        await queue.finished(active)
        #expect(await queue.isDrained())
        await controller.stop()
    }

    @Test("an observed slow helper overrides fast rates from a different byte region")
    func helperRateFeedback() {
        var estimate = HTTPRangeHelperEstimate()
        for _ in 0..<8 { estimate.record(rate: 100, at: 1_000_000_000, helper: false) }
        #expect(estimate.estimate(at: 2_000_000_000) == 100)
        estimate.record(rate: 1, at: 3_000_000_000, helper: true)
        #expect(estimate.estimate(at: 3_000_000_000) == 1)
        estimate.record(rate: 80, at: 12_000_000_000, helper: false)
        #expect(estimate.estimate(at: 14_000_000_000) == 80)
        estimate.record(rate: 0, at: 14_000_000_000, helper: true)
        #expect(estimate.estimate(at: 14_000_000_000) == 0)
        #expect(estimate.estimate(at: 25_000_000_000) == 0)
    }

    @Test("single-range resume splits durably, then pauses and resumes", arguments: [false, true])
    func singleRangeLifecycle(dynamic: Bool) async throws {
        let root = try directory()
        defer { trash(root) }
        let content = Data(repeating: 0x59, count: 8 * 1024 * 1024)
        let transport = ResumedTailTransport(content: content)
        let store = try DownloadStore(rootURL: root)
        var seed = record(root)
        seed.status = .paused
        seed.totalBytes = Int64(content.count)
        seed.downloadedBytes = 1024 * 1024
        seed.etag = "\"v1\""
        seed.parts = [.init(id: 0, from: 0, to: Int64(content.count - 1), downloaded: seed.downloadedBytes)]
        try content.prefix(Int(seed.downloadedBytes)).write(to: seed.incompleteURL)
        try await store.save(seed)
        let service = DownloadService(store: store, downloader: HTTPDownloader(transport: transport),
            defaultFolder: root, schedulerConfiguration: .init(maxConcurrentDownloads: 1,
                maxConnectionsPerDownload: 2, dynamicPartCreation: dynamic,
                minimumPartSize: 1024 * 1024), rangeStrategy: .split)
        do {
            try await service.boot()
            let events = await service.events()
            try await service.resume(ids: [seed.id])
            if dynamic {
                _ = await transport.helper.wait()
                try await service.pause(ids: [seed.id])
                let paused = try #require(try await store.load().first)
                #expect(paused.status == .paused)
                #expect(paused.parts.count >= 2)
                var next: Int64 = 0
                for part in paused.parts.sorted(by: { $0.from < $1.from }) {
                    #expect(part.from == next)
                    let end = try #require(part.to)
                    #expect(part.downloaded <= end - part.from + 1)
                    next = end + 1
                }
                #expect(next == Int64(content.count))
                try await service.resume(ids: [seed.id])
            }
            // Event completion has a generous timeout supplied by the suite; no
            // assertion depends on a particular scheduling or disk latency.
            for await event in events {
                if case .updated(let record) = event, record.id == seed.id,
                   record.status == .completed || record.status == .failed {
                    #expect(record.status == .completed)
                    break
                }
                if await service.snapshot().downloads.first?.status == .completed { break }
            }
            let final = try #require(await service.snapshot().downloads.first)
            #expect(final.status == .completed)
            #expect(try Data(contentsOf: final.destinationURL) == content)
            if !dynamic { #expect(final.parts.count == 1); #expect(!(await transport.helper.isOpen)) }
        } catch {
            await service.shutdown()
            await transport.stop()
            throw error
        }
        await service.shutdown()
        await transport.stop()
    }

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cooldm-tail-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func trash(_ root: URL) { _ = try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
    private func record(_ root: URL) -> DownloadRecord {
        .init(id: 1, source: .init(kind: .http, link: "https://range.invalid/file"), folder: root.path, name: "tail.bin")
    }
    private func lease(start: Int64, end: Int64) -> HTTPRangeLease {
        .init(id: UUID(), runID: UUID(), item: .init(partID: 0, start: start, end: end, downloaded: 0),
              control: HTTPRangeRequestControl())
    }
}

private struct TailTransport: HTTPTransport {
    let respond: @Sendable (URLRequest) async throws -> HTTPTransportResponse
    init(_ respond: @escaping @Sendable (URLRequest) async throws -> HTTPTransportResponse) { self.respond = respond }
    func response(for request: URLRequest) async throws -> HTTPTransportResponse { try await respond(request) }
}

private actor TailSignal {
    private(set) var isOpen = false
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    func open() { isOpen = true; let pending = waiters; waiters.removeAll(); pending.values.forEach { $0.resume(returning: true) } }
    func wait() async -> Bool {
        if isOpen { return true }
        let id = UUID()
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                if isOpen { continuation.resume(returning: true) }
                else if Task.isCancelled { continuation.resume(returning: false) }
                else { waiters[id] = continuation }
            }
        }, onCancel: { Task { await self.cancel(id) } })
    }
    private func cancel(_ id: UUID) { waiters.removeValue(forKey: id)?.resume(returning: false) }
}

private actor ResumedTailTransport: HTTPTransport {
    let content: Data
    let helper = TailSignal()
    private var requests = 0
    private var producer: Task<Void, Never>?
    init(content: Data) { self.content = content }
    func response(for request: URLRequest) async throws -> HTTPTransportResponse {
        let range = try #require(request.value(forHTTPHeaderField: "Range"))
        let bounds = range.dropFirst(6).split(separator: "-").compactMap { Int($0) }
        let start = bounds[0], end = bounds[1]
        let headers = ["Content-Range": "bytes \(start)-\(end)/\(content.count)", "ETag": "\"v1\"",
                       "Content-Length": "\(end - start + 1)"]
        if end == 0 { return .init(statusCode: 206, headers: headers,
            body: AsyncThrowingStream { $0.yield(Data(content[0...0])); $0.finish() }) }
        requests += 1
        if requests > 1 {
            await helper.open()
            return .init(statusCode: 206, headers: headers,
                body: AsyncThrowingStream { $0.yield(Data(content[start...end])); $0.finish() })
        }
        let pair = AsyncThrowingStream<Data, Error>.makeStream()
        let content = content
        let task = Task {
            do {
                var offset = start
                // Avoid locking body delivery to the production observer's
                // one-second tick. Completion, not a short deadline, drives
                // assertions in the test above.
                for _ in 0..<44 {
                    let next = min(end + 1, offset + 32 * 1024)
                    pair.continuation.yield(Data(content[offset..<next])); offset = next
                    try await Task.sleep(for: .milliseconds(137))
                }
                if offset <= end { pair.continuation.yield(Data(content[offset...end])) }
                pair.continuation.finish()
            } catch { pair.continuation.finish(throwing: error) }
        }
        producer = task
        return .init(statusCode: 206, headers: headers, body: pair.stream,
            cancelBody: { task.cancel(); pair.continuation.finish(throwing: CancellationError()) },
            waitForCompletion: { await task.value })
    }
    func stop() async { producer?.cancel(); await producer?.value }
}
