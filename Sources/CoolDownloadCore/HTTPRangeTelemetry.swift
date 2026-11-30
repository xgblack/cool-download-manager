import Foundation

/// One full network window is required before a rate can influence scheduling.
/// A limiter or substantial writer waiting invalidates a window. A brief
/// write exactly at the sampling instant must not erase a valid full window.
struct HTTPRangeTelemetrySampler {
    struct Measurement {
        let rate: Double
        let goodput: Double
        let valid: Bool
        let stalled: Bool
        let setupSeconds: Double
    }
    private struct Sample {
        let time: UInt64
        let bytes: Int64
        let blocked: UInt64
        let rate: Double
        let windows: Int
    }
    private var samples: [UUID: Sample] = [:]

    mutating func retain(_ ids: Set<UUID>) { samples = samples.filter { ids.contains($0.key) } }

    mutating func measure(_ snapshot: HTTPRangeSnapshot, at now: UInt64,
                          stallSeconds: Double = 5) -> Measurement {
        let t = snapshot.telemetry
        let old = samples[snapshot.lease.id]
        let beginning = old?.time ?? t.started
        let elapsed = Double(now >= beginning ? now - beginning : 0) / 1e9
        let bytes = max(0, t.received - (old?.bytes ?? 0))
        let blocked = Double(t.blockedNanoseconds - min(t.blockedNanoseconds, old?.blocked ?? 0)) / 1e9
        let available = max(0, elapsed - blocked)
        let warmed = t.firstByte.map { $0 <= beginning } ?? false
        let eligible = old != nil && warmed && elapsed >= 0.5
            && available >= elapsed * 0.8
            && (t.phase == .receiving || t.phase == .writing) && !snapshot.splitPending
        let instant = eligible ? Double(bytes) / max(0.001, available) : 0
        let windows = eligible ? (old?.windows ?? 0) + 1 : 0
        let rate = eligible ? ((old?.windows ?? 0) > 0 ? ((old?.rate ?? 0) + instant) / 2 : instant) : 0
        samples[snapshot.lease.id] = .init(time: now, bytes: t.received,
            blocked: t.blockedNanoseconds, rate: rate, windows: windows)
        let silent = Double(now >= t.lastByte ? now - t.lastByte : 0) / 1e9
        let stalled = old != nil && blocked == 0 && !snapshot.splitPending
            && (t.phase == .connecting || t.phase == .receiving) && silent >= stallSeconds
        return .init(rate: rate, goodput: Double(bytes) / max(0.001, elapsed),
            valid: windows >= 2, stalled: stalled,
            setupSeconds: t.firstByte.map { Double($0 - min($0, t.started)) / 1e9 } ?? 0)
    }
}

/// An observed helper supersedes rates from earlier, ordinary ranges. The
/// same host can serve one byte region much more slowly than another.
struct HTTPRangeHelperEstimate {
    private struct Sample {
        let time: UInt64
        let rate: Double
        let helper: Bool
    }
    private var samples: [Sample] = []

    mutating func record(rate: Double, at time: UInt64, helper: Bool) {
        guard rate.isFinite, rate >= 0 else { return }
        samples.append(.init(time: time, rate: rate, helper: helper))
        if samples.count > 128 { samples.removeFirst(samples.count - 128) }
    }

    mutating func estimate(at time: UInt64) -> Double {
        samples.removeAll { time - min(time, $0.time) > 10_000_000_000 }
        let helpers = samples.filter(\.helper)
        let rates = (helpers.isEmpty ? samples : helpers).map(\.rate).sorted()
        return rates.isEmpty ? 0 : rates[rates.count / 2]
    }
}
