import Foundation

/// Selects the Range scheduling behavior used by the download core and its
/// benchmark. Existing persisted ranges are resumable in every mode.
public enum HTTPRangeStrategy: String, Sendable, Codable {
    case baseline
    case split
    case splitAndReassign = "split-and-reassign"
}

/// Pure completion-time decisions. Callers supply recent, valid network
/// rates and the helper's complete startup cost, including structural saves.
/// Resource admission, sampling and write ownership belong to the runtime.
struct HTTPRangeSplitPolicy: Sendable {
    struct Plan: Sendable, Equatable {
        let keepBytes: Int64
        let originalSeconds: Double
        let splitSeconds: Double
        let secondsSaved: Double
    }

    let minimumPiece: Int64
    let minimumSavingsSeconds: Double
    let minimumSavingsRatio: Double

    init(
        minimumPiece: Int64 = 256 * 1024,
        minimumSavingsSeconds: Double = 0.5,
        minimumSavingsRatio: Double = 0.2
    ) {
        self.minimumPiece = max(1, minimumPiece)
        self.minimumSavingsSeconds = minimumSavingsSeconds.isFinite && minimumSavingsSeconds >= 0
            ? minimumSavingsSeconds : 0.5
        self.minimumSavingsRatio = minimumSavingsRatio.isFinite
            && (0..<1).contains(minimumSavingsRatio) ? minimumSavingsRatio : 0.2
    }

    func split(
        remaining: Int64,
        holderBytesPerSecond: Double,
        helperBytesPerSecond: Double,
        setupSeconds: Double
    ) -> Plan? {
        guard remaining > 0,
              remaining / minimumPiece >= 2,
              Self.validRate(holderBytesPerSecond),
              Self.validRate(helperBytesPerSecond),
              setupSeconds.isFinite, setupSeconds >= 0 else {
            return nil
        }
        let original = Double(remaining) / holderBytesPerSecond
        guard original.isFinite, original > setupSeconds else { return nil }

        // K/h = setup + (R-K)/g. Normalize the rates before summing so two
        // finite but very large rates cannot overflow h+g. Since setup < R/h,
        // h*setup is bounded by R and cannot overflow either.
        let scale = max(holderBytesPerSecond, helperBytesPerSecond)
        let holder = holderBytesPerSecond / scale
        let helper = helperBytesPerSecond / scale
        let sum = holder + helper
        let idealKeep = Double(remaining) * (holder / sum)
            + holderBytesPerSecond * setupSeconds * (helper / sum)
        guard idealKeep.isFinite else { return nil }

        let maximumKeep = remaining - minimumPiece
        let keep: Int64
        if idealKeep <= Double(minimumPiece) {
            keep = minimumPiece
        } else if idealKeep >= Double(maximumKeep) {
            keep = maximumKeep
        } else {
            // Exact conversion also avoids a trap near Int64.max, whose
            // Double representation rounds outside the integer domain.
            guard let integral = Int64(exactly: idealKeep.rounded(.down)) else { return nil }
            keep = min(maximumKeep, max(minimumPiece, integral))
        }

        let completed = max(
            Double(keep) / holderBytesPerSecond,
            setupSeconds + Double(remaining - keep) / helperBytesPerSecond
        )
        guard hasUsefulSavings(original: original, replacement: completed) else { return nil }
        return Plan(
            keepBytes: keep,
            originalSeconds: original,
            splitSeconds: completed,
            secondsSaved: original - completed
        )
    }

    func shouldReassign(
        remaining: Int64,
        ownBytesPerSecond: Double,
        bestBytesPerSecond: Double,
        setupSeconds: Double
    ) -> Bool {
        guard remaining > 0,
              ownBytesPerSecond.isFinite, ownBytesPerSecond >= 0,
              Self.validRate(bestBytesPerSecond),
              setupSeconds.isFinite, setupSeconds >= 0,
              ownBytesPerSecond / bestBytesPerSecond < 0.5 else {
            return false
        }
        let transfer = Double(remaining) / bestBytesPerSecond
        let replacement = setupSeconds + transfer
        guard transfer.isFinite, replacement.isFinite else { return false }
        if ownBytesPerSecond == 0 {
            // A measured stall has no finite completion estimate. Sampling
            // grace and a bounded reassignment count are enforced by callers.
            return true
        }
        let original = Double(remaining) / ownBytesPerSecond
        guard original.isFinite else { return false }
        // Equivalent to original > 2*transfer+setup without overflowing the
        // multiplication for extremely slow but otherwise valid inputs.
        guard original > setupSeconds,
              (original - setupSeconds) / 2 > transfer else { return false }
        return hasUsefulSavings(original: original, replacement: replacement)
    }

    private func hasUsefulSavings(original: Double, replacement: Double) -> Bool {
        guard original.isFinite, replacement.isFinite,
              original > 0, replacement >= 0, replacement < original else {
            return false
        }
        let saved = original - replacement
        return saved >= minimumSavingsSeconds && saved / original >= minimumSavingsRatio
    }

    private static func validRate(_ value: Double) -> Bool {
        value.isFinite && value > 0
    }
}
