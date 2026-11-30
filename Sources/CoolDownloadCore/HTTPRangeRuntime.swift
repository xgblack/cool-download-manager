import Foundation

/// Runtime identity is independent of a persisted part ID. A retired request
/// must never regain write access when that part is retried.
struct HTTPRangeLease: Sendable {
    let id: UUID
    let runID: UUID
    let item: HTTPRangeWorkItem
    let control: HTTPRangeRequestControl
    var isHelper: Bool = false
}

enum HTTPRangeEndReason: Sendable, Equatable {
    case complete
    case splitBoundary
    case reassigned
}

struct HTTPRangeWriteReceipt: Sendable {
    let nextOffset: Int64
    let written: Int
    let atBoundary: Bool
}

struct HTTPRangePreparedSplit: Sendable {
    let id: UUID
    let parentID: UUID
    let parentPartID: Int
    let child: HTTPRangeWorkItem
}

struct HTTPRangeSnapshot: Sendable {
    let lease: HTTPRangeLease
    let nextOffset: Int64
    let allowedEnd: Int64
    let splitPending: Bool
    let telemetry: HTTPRangeRequestControl.Snapshot

    var remaining: Int64 { max(0, allowedEnd - nextOffset + 1) }
}

struct HTTPRangeHelp: Sendable {
    let id: UUID
    let parentID: UUID
    let holderRate: Double
    let helperRate: Double
    let setupSeconds: Double
    let offeredAt: UInt64
}

enum HTTPRangeWork: Sendable {
    case pending(HTTPRangeWorkItem)
    case help(HTTPRangeHelp)
}

struct HTTPManagedRangeResult: Sendable {
    let result: HTTPDownloadResult
    let lease: HTTPRangeLease
    let reason: HTTPRangeEndReason
}

/// Cancellation and observations cross the URLSession callback boundary. The
/// lock protects only small counters/handlers; file writes remain actor owned.
final class HTTPRangeRequestControl: @unchecked Sendable {
    enum Phase: Sendable { case connecting, receiving, limited, writing, stopped }
    struct Snapshot: Sendable {
        let received: Int64
        let started: UInt64
        let firstByte: UInt64?
        let lastByte: UInt64
        let blockedNanoseconds: UInt64
        let phase: Phase
    }
    private let lock = NSLock()
    private var received: Int64 = 0
    private var started = downloadMetricsNow()
    private var firstByte: UInt64?
    private var lastByte = downloadMetricsNow()
    private var blockedNanoseconds: UInt64 = 0
    private var blockedSince: UInt64?
    private var phase: Phase = .connecting
    private var handler: (@Sendable () -> Void)?
    private var cancelled = false

    func start() { lock.withLock { started = downloadMetricsNow(); lastByte = started } }
    func response() { setPhase(.receiving) }
    func receive(_ count: Int) {
        guard count > 0 else { return }
        lock.withLock {
            let now = downloadMetricsNow()
            if firstByte == nil { firstByte = now }
            lastByte = now
            received += Int64(count)
        }
    }
    func setPhase(_ value: Phase) {
        lock.withLock {
            let now = downloadMetricsNow()
            if let since = blockedSince { blockedNanoseconds += now - since }
            blockedSince = value == .limited || value == .writing ? now : nil
            phase = value
        }
    }
    func onCancel(_ action: @escaping @Sendable () -> Void) {
        let runNow = lock.withLock { () -> Bool in
            if cancelled { return true }
            handler = action
            return false
        }
        if runNow { action() }
    }
    func cancel() {
        let action = lock.withLock { () -> (@Sendable () -> Void)? in
            cancelled = true
            let result = handler
            handler = nil
            return result
        }
        action?()
    }
    func finish() { lock.withLock { handler = nil }; setPhase(.stopped) }
    func snapshot() -> Snapshot {
        lock.withLock {
            let extra = blockedSince.map { downloadMetricsNow() - $0 } ?? 0
            return Snapshot(received: received, started: started, firstByte: firstByte,
                            lastByte: lastByte, blockedNanoseconds: blockedNanoseconds + extra,
                            phase: phase)
        }
    }
}

enum HTTPRangeRuntimeError: Error { case noWork, retired }
