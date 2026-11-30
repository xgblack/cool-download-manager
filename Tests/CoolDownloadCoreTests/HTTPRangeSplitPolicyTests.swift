import Testing
@testable import CoolDownloadCore

@Suite("HTTP Range split decisions")
struct HTTPRangeSplitPolicyTests {
    private let mib = Double(1024 * 1024)

    @Test("split balances completion times after the helper starts")
    func balancesDifferentRatesAndSetup() throws {
        let plan = try #require(HTTPRangeSplitPolicy().split(
            remaining: 64 * 1024 * 1024,
            holderBytesPerSecond: 2 * mib,
            helperBytesPerSecond: 6 * mib,
            setupSeconds: 0.5
        ))
        #expect(plan.keepBytes == 16 * 1024 * 1024 + 768 * 1024)
        #expect(abs(plan.originalSeconds - 32) < 0.000_001)
        #expect(abs(plan.splitSeconds - 8.375) < 0.000_001)
        #expect(abs(plan.secondsSaved - 23.625) < 0.000_001)
    }

    @Test("minimum-piece clipping is checked again for actual time savings")
    func clippingMayEliminateBenefit() {
        let policy = HTTPRangeSplitPolicy(
            minimumPiece: 64 * 1024,
            minimumSavingsSeconds: 0,
            minimumSavingsRatio: 0
        )
        // The unconstrained formula is useful, but a 64 KiB helper floor
        // forces a midpoint: 12.5 ms alone versus 16.25 ms after splitting.
        #expect(policy.split(
            remaining: 128 * 1024,
            holderBytesPerSecond: 10 * mib,
            helperBytesPerSecond: 10 * mib,
            setupSeconds: 0.01
        ) == nil)
    }

    @Test("small remainders and helper startup costs do not create extra requests")
    func refusesUnhelpfulWork() {
        let policy = HTTPRangeSplitPolicy()
        #expect(policy.split(
            remaining: 256 * 1024,
            holderBytesPerSecond: mib,
            helperBytesPerSecond: mib,
            setupSeconds: 0
        ) == nil)
        #expect(policy.split(
            remaining: 2 * 1024 * 1024,
            holderBytesPerSecond: mib,
            helperBytesPerSecond: 10 * mib,
            setupSeconds: 2
        ) == nil)
        #expect(policy.split(
            remaining: 2 * 1024 * 1024,
            holderBytesPerSecond: mib,
            helperBytesPerSecond: mib,
            setupSeconds: 1.5
        ) == nil)
    }

    @Test("invalid numeric observations are refused without integer conversion traps")
    func invalidObservations() {
        let policy = HTTPRangeSplitPolicy()
        for rate in [Double.nan, .infinity, -.infinity, -1, 0] {
            #expect(policy.split(remaining: 8_000_000,
                                 holderBytesPerSecond: rate,
                                 helperBytesPerSecond: mib, setupSeconds: 0) == nil)
            #expect(policy.split(remaining: 8_000_000,
                                 holderBytesPerSecond: mib,
                                 helperBytesPerSecond: rate, setupSeconds: 0) == nil)
            #expect(!policy.shouldReassign(remaining: 8_000_000,
                                          ownBytesPerSecond: 0,
                                          bestBytesPerSecond: rate, setupSeconds: 0))
        }
        for setup in [Double.nan, .infinity, -.infinity, -1] {
            #expect(policy.split(remaining: 8_000_000,
                                 holderBytesPerSecond: mib,
                                 helperBytesPerSecond: mib, setupSeconds: setup) == nil)
            #expect(!policy.shouldReassign(remaining: 8_000_000,
                                          ownBytesPerSecond: 0,
                                          bestBytesPerSecond: mib, setupSeconds: setup))
        }
        for remaining: Int64 in [-1, 0, 1] {
            #expect(policy.split(remaining: remaining,
                                 holderBytesPerSecond: mib,
                                 helperBytesPerSecond: mib, setupSeconds: 0) == nil)
        }
    }

    @Test("large ranges and extreme finite rates remain bounded")
    func extremeFiniteValues() throws {
        let policy = HTTPRangeSplitPolicy(minimumSavingsSeconds: 0, minimumSavingsRatio: 0)
        let large = try #require(policy.split(
            remaining: .max,
            holderBytesPerSecond: mib,
            helperBytesPerSecond: mib,
            setupSeconds: 0
        ))
        #expect(large.keepBytes >= policy.minimumPiece)
        #expect(Int64.max - large.keepBytes >= policy.minimumPiece)
        let fast = try #require(policy.split(
            remaining: 8 * 1024 * 1024,
            holderBytesPerSecond: Double.greatestFiniteMagnitude,
            helperBytesPerSecond: Double.greatestFiniteMagnitude,
            setupSeconds: 0
        ))
        #expect(fast.keepBytes == 4 * 1024 * 1024)
        #expect(policy.split(remaining: .max,
                             holderBytesPerSecond: Double.leastNonzeroMagnitude,
                             helperBytesPerSecond: mib, setupSeconds: 0) == nil)
    }

    @Test("reassignment requires a slow request and enough time to recover startup")
    func reassignmentCostsAndStalls() {
        let policy = HTTPRangeSplitPolicy()
        #expect(policy.shouldReassign(remaining: 8 * 1024 * 1024,
                                     ownBytesPerSecond: 0.1 * mib,
                                     bestBytesPerSecond: mib, setupSeconds: 1))
        #expect(policy.shouldReassign(remaining: 32 * 1024,
                                     ownBytesPerSecond: 0,
                                     bestBytesPerSecond: mib, setupSeconds: 1))
        #expect(!policy.shouldReassign(remaining: 8 * 1024 * 1024,
                                      ownBytesPerSecond: 0.6 * mib,
                                      bestBytesPerSecond: mib, setupSeconds: 1))
        #expect(!policy.shouldReassign(remaining: 32 * 1024,
                                      ownBytesPerSecond: 0.1 * mib,
                                      bestBytesPerSecond: mib, setupSeconds: 1))
        #expect(!policy.shouldReassign(remaining: 0,
                                      ownBytesPerSecond: 0,
                                      bestBytesPerSecond: mib, setupSeconds: 0))
        #expect(!policy.shouldReassign(remaining: 1024,
                                      ownBytesPerSecond: .nan,
                                      bestBytesPerSecond: mib, setupSeconds: 0))
    }
}
