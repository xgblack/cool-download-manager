import Foundation

public actor PartFileWriter {
    public let partURL: URL
    private let destinationURL: URL
    private var handle: FileHandle
    private struct RangeState {
        let lease: HTTPRangeLease
        var next: Int64
        var end: Int64
        var reason: HTTPRangeEndReason = .complete
        var splitID: UUID?
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private var ranges: [UUID: RangeState] = [:]
    // Retain completed request positions until the next run. A structural
    // checkpoint must also cover bytes whose request has already retired.
    private var finishedPositions: [Int: Int64] = [:]

    public init(record: DownloadRecord) throws {
        self.partURL = record.incompleteURL
        self.destinationURL = record.destinationURL
        try FileManager.default.createDirectory(
            at: partURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        if !FileManager.default.fileExists(atPath: partURL.path) {
            guard FileManager.default.createFile(atPath: partURL.path, contents: nil) else {
                throw DownloadCoreError.permissionDenied(partURL.path)
            }
        }
        do {
            self.handle = try FileHandle(forUpdating: partURL)
        } catch {
            throw DownloadCoreError.permissionDenied(partURL.path)
        }
    }

    deinit {
        try? handle.close()
    }

    public func length() throws -> Int64 {
        Int64(try handle.seekToEnd())
    }

    public func truncate() throws {
        try truncate(to: 0)
    }

    public func truncate(to length: Int64) throws {
        guard length >= 0 else {
            throw DownloadCoreError.responseMismatch("不能截断为负数长度")
        }
        try handle.truncate(atOffset: UInt64(length))
        try handle.seek(toOffset: UInt64(length))
    }

    public func append(_ data: Data) throws {
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    public func write(_ data: Data, at offset: Int64) throws {
        guard offset >= 0 else {
            throw DownloadCoreError.responseMismatch("不能写入负数偏移位置")
        }
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: data)
    }

    public func synchronize() throws {
        try handle.synchronize()
    }

    func beginRangeRun() throws {
        guard ranges.isEmpty else {
            throw DownloadCoreError.responseMismatch("上一轮 Range 请求尚未退出")
        }
        finishedPositions.removeAll(keepingCapacity: true)
    }

    func registerRange(_ lease: HTTPRangeLease) {
        ranges[lease.id] = RangeState(lease: lease, next: lease.item.start, end: lease.item.end)
    }

    /// No await is permitted between ownership validation and the write.
    func writeRange(_ data: Data, at offset: Int64, leaseID: UUID) throws -> HTTPRangeWriteReceipt {
        guard var state = ranges[leaseID] else { throw HTTPRangeRuntimeError.retired }
        guard state.reason != .reassigned else {
            return .init(nextOffset: state.next, written: 0, atBoundary: true)
        }
        guard offset == state.next else {
            throw DownloadCoreError.responseMismatch("Range 写入位置与活动请求不一致")
        }
        let count = min(data.count, Int(max(0, state.end - offset + 1)))
        if count > 0 {
            try write(Data(data.prefix(count)), at: offset)
            state.next += Int64(count)
            ranges[leaseID] = state
        }
        return .init(nextOffset: state.next, written: count, atBoundary: state.next > state.end)
    }

    func rangeSnapshots() -> [HTTPRangeSnapshot] {
        ranges.values.filter { $0.reason != .reassigned }.map {
            .init(lease: $0.lease, nextOffset: $0.next, allowedEnd: $0.end,
                  splitPending: $0.splitID != nil, telemetry: $0.lease.control.snapshot())
        }
    }

    func prepareRangeSplit(parentID: UUID, childPartID: Int, policy: HTTPRangeSplitPolicy,
                           holderRate: Double, helperRate: Double, setupSeconds: Double) -> HTTPRangePreparedSplit? {
        guard var state = ranges[parentID], state.splitID == nil, state.reason != .reassigned,
              let plan = policy.split(remaining: state.end - state.next + 1,
                                      holderBytesPerSecond: holderRate,
                                      helperBytesPerSecond: helperRate, setupSeconds: setupSeconds) else { return nil }
        let splitPoint = state.next + plan.keepBytes
        let split = HTTPRangePreparedSplit(id: UUID(), parentID: parentID,
            parentPartID: state.lease.item.partID,
            child: .init(partID: childPartID, start: splitPoint, end: state.end, downloaded: 0))
        state.end = splitPoint - 1
        state.reason = .splitBoundary
        state.splitID = split.id
        ranges[parentID] = state
        return split
    }

    func resolveRangeSplit(_ split: HTTPRangePreparedSplit, accepted: Bool) {
        guard var state = ranges[split.parentID], state.splitID == split.id else { return }
        state.splitID = nil
        let waiters = state.waiters
        state.waiters.removeAll()
        if !accepted { state.reason = .reassigned }
        ranges[split.parentID] = state
        waiters.forEach { $0.resume() }
        if !accepted || state.next > state.end { state.lease.control.cancel() }
    }

    func waitForRangeSplit(_ id: UUID) async {
        guard ranges[id]?.splitID != nil else { return }
        await withCheckedContinuation { continuation in
            ranges[id]?.waiters.append(continuation)
        }
    }

    func rangePosition(_ id: UUID) -> (next: Int64, end: Int64, reason: HTTPRangeEndReason)? {
        ranges[id].map { ($0.next, $0.end, $0.reason) }
    }

    func synchronizedRangePositions() throws -> [Int: Int64] {
        try handle.synchronize()
        return finishedPositions.merging(
            Dictionary(ranges.values.map { ($0.lease.item.partID, $0.next) }, uniquingKeysWith: max),
            uniquingKeysWith: max)
    }

    @discardableResult
    func revokeRange(_ id: UUID) -> Bool {
        guard var state = ranges[id], state.splitID == nil, state.reason != .reassigned else { return false }
        state.reason = .reassigned
        ranges[id] = state
        state.lease.control.cancel()
        return true
    }

    func unregisterRange(_ id: UUID) {
        if let state = ranges.removeValue(forKey: id) {
            finishedPositions[state.lease.item.partID] = state.next
            state.waiters.forEach { $0.resume() }
            state.lease.control.finish()
        }
    }

    /// Ensures a range download has a complete backing file before workers
    /// write at independent offsets. Sparse mode only changes the logical
    /// length; dense mode writes zero-filled chunks so the filesystem can
    /// account for the requested space up front.
    public func prepare(length: Int64, sparse: Bool) throws {
        guard length >= 0 else {
            throw DownloadCoreError.responseMismatch("不能准备负数文件长度")
        }
        let currentLength = try self.length()
        if currentLength > length {
            try handle.truncate(atOffset: UInt64(length))
        }
        if sparse {
            if currentLength < length {
                try handle.truncate(atOffset: UInt64(length))
            }
            try handle.seek(toOffset: 0)
            return
        }

        // Dense allocation must not erase bytes already downloaded during a
        // resume. Extend only the missing tail with zeroes.
        let zeroes = Data(repeating: 0, count: 1024 * 1024)
        var remaining = max(0, length - min(currentLength, length))
        try handle.seek(toOffset: UInt64(min(currentLength, length)))
        while remaining > 0 {
            let chunk = min(remaining, Int64(zeroes.count))
            try handle.write(contentsOf: zeroes.prefix(Int(chunk)))
            remaining -= chunk
        }
        try handle.seek(toOffset: 0)
    }

    public func finish(destinationURL overrideDestinationURL: URL? = nil) throws {
        try handle.synchronize()
        try handle.close()

        let destinationURL = overrideDestinationURL ?? self.destinationURL
        // moveItem refuses an existing destination. Never replace a file that
        // appeared after the service reserved this name (including crash recovery).
        try FileManager.default.moveItem(at: partURL, to: destinationURL)
    }
}
