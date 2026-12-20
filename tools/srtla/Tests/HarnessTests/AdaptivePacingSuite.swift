import Foundation
@testable import Harness
import Testing

struct AdaptiveRateCase: CustomTestStringConvertible {
    let name: String
    let deliveredBps: Int64?
    let sendBps: Double
    let offeredBps: Double
    let retryBps: Double
    let rateBps: Double
    let linkLimited: Bool

    var testDescription: String {
        name
    }
}

struct AdaptiveHoldCase: CustomTestStringConvertible {
    let name: String
    let latencyMs: UInt16
    let pendingMs: Int64
    let rttMs: Double
    let budgetUs: Int64

    var testDescription: String {
        name
    }
}

struct AdaptivePacingSuite {
    @Test(arguments: [
        AdaptiveRateCase(name: "no delivery estimate keeps ceiling", deliveredBps: nil, sendBps: 4_000_000,
                         offeredBps: 4_000_000, retryBps: 0, rateBps: 10_000_000, linkLimited: false),
        AdaptiveRateCase(name: "application limited keeps ceiling", deliveredBps: 3_800_000,
                         sendBps: 4_000_000, offeredBps: 4_000_000, retryBps: 0, rateBps: 10_000_000,
                         linkLimited: false),
        AdaptiveRateCase(name: "idle sender keeps ceiling", deliveredBps: 1_000_000, sendBps: 0,
                         offeredBps: 0, retryBps: 0, rateBps: 10_000_000, linkLimited: false),
        AdaptiveRateCase(name: "link limited follows delivery", deliveredBps: 6_000_000, sendBps: 8_000_000,
                         offeredBps: 4_000_000, retryBps: 0, rateBps: 7_200_000, linkLimited: true),
        AdaptiveRateCase(name: "never starves offered load", deliveredBps: 2_000_000, sendBps: 5_000_000,
                         offeredBps: 4_000_000, retryBps: 0, rateBps: 4_600_000, linkLimited: true),
        AdaptiveRateCase(name: "retries raise the floor", deliveredBps: 2_000_000, sendBps: 6_000_000,
                         offeredBps: 4_000_000, retryBps: 2_000_000, rateBps: 6_900_000, linkLimited: true),
        AdaptiveRateCase(name: "absolute floor", deliveredBps: 100_000, sendBps: 500_000,
                         offeredBps: 100_000, retryBps: 0, rateBps: 1_000_000, linkLimited: true),
        AdaptiveRateCase(name: "floor capped by ceiling", deliveredBps: 2_000_000, sendBps: 12_000_000,
                         offeredBps: 9_500_000, retryBps: 0, rateBps: 10_000_000, linkLimited: true),
    ])
    func rateFollowsDeliveredBandwidth(testCase: AdaptiveRateCase) {
        let target = SrtAdaptivePacing.targetRateBps(deliveredBps: testCase.deliveredBps,
                                                     sendBps: testCase.sendBps,
                                                     offeredBps: testCase.offeredBps,
                                                     retryBps: testCase.retryBps,
                                                     ceilingBps: 10_000_000)
        #expect(abs(target.rateBps - testCase.rateBps) < 1)
        #expect(target.linkLimited == testCase.linkLimited)
    }

    @Test(arguments: [
        AdaptiveHoldCase(name: "ample headroom keeps maximum", latencyMs: 2000, pendingMs: 200, rttMs: 100,
                         budgetUs: 200_000),
        AdaptiveHoldCase(name: "half of remaining headroom", latencyMs: 1000, pendingMs: 600, rttMs: 100,
                         budgetUs: 160_000),
        AdaptiveHoldCase(name: "no headroom disables holding", latencyMs: 1000, pendingMs: 1000, rttMs: 100,
                         budgetUs: 0),
        AdaptiveHoldCase(name: "negative inputs are clamped", latencyMs: 400, pendingMs: -50, rttMs: -10,
                         budgetUs: 100_000),
    ])
    func holdBudgetFollowsLatencyHeadroom(testCase: AdaptiveHoldCase) {
        let maximumUs = SrtKeyframePacer(latencyMs: testCase.latencyMs).holdBudgetUs
        #expect(SrtAdaptivePacing.holdBudgetUs(latencyMs: testCase.latencyMs,
                                               pendingMs: testCase.pendingMs,
                                               rttMs: testCase.rttMs,
                                               maximumUs: maximumUs) == testCase.budgetUs)
    }

    @Test(arguments: [false, true])
    func updateOnlyAffectsAdaptivePacer(adaptive: Bool) {
        var pacer = SrtKeyframePacer(latencyMs: 1000, paceBursts: true, adaptive: adaptive)
        pacer.update(deliveredBps: 2_000_000, sendMbps: 6, pendingMs: 900, rttMs: 100, now: .now)
        #expect(pacer.stats.dictionary["adaptiveTicks"] == (adaptive ? 1 : nil))
        #expect(pacer.rateBps == (adaptive ? 2_400_000 : 10_000_000))
        #expect(pacer.currentHoldBudgetUs == (adaptive ? 10000 : 200_000))
    }

    @Test
    func retriesAreMeasuredBetweenUpdates() {
        var pacer = SrtKeyframePacer(latencyMs: 1000, adaptive: true)
        let start = ContinuousClock.now
        pacer.update(deliveredBps: nil, sendMbps: 0, pendingMs: 0, rttMs: 0, now: start)
        pacer.retransmitted(bytes: 25000)
        pacer.update(deliveredBps: nil, sendMbps: 0, pendingMs: 0, rttMs: 0, now: start + .milliseconds(250))
        #expect(pacer.stats.retryKbps == 800)
        #expect(pacer.stats.adaptiveTicks == 2)
    }

    @Test
    func adaptiveKeysAreAbsentWithoutAdaptivePacing() {
        let rig = PacingRig(pacing: true, adaptive: false)
        #expect(rig.sender.pacingStats["adaptiveTicks"] == nil)
    }

    @Test
    func senderReportsAdaptiveState() {
        let rig = PacingRig(pacing: true, adaptive: true)
        let sender = rig.sender
        srtlaClientQueue.sync {
            sender.updatePacing(deliveredBps: 3_000_000, sendMbps: 6, pendingMs: 400, rttMs: 100)
        }
        #expect(sender.pacingStats["adaptiveTicks"] == 1)
        #expect(sender.pacingStats["linkLimitedTicks"] == 1)
        #expect(sender.pacingStats["rateKbps"] == 3600)
        #expect(sender.pacingStats["holdBudgetMs"] == 200)
        #expect(sender.pacingStats["deliveredKbps"] == 3000)
    }

    @Test
    func exhaustedHeadroomReleasesBurstWithoutHolding() {
        let rig = PacingRig(pacing: true, adaptive: true)
        let sender = rig.sender
        srtlaClientQueue.sync {
            sender.updatePacing(deliveredBps: 1_000_000, sendMbps: 6, pendingMs: 1000, rttMs: 100,
                                now: rig.start)
        }
        rig.enqueue(count: 140, keyframe: true)
        rig.tick(throughMs: 60)
        #expect(rig.recorder.data.count == 140)
        #expect(sender.pacingStats["maxDelayMs", default: .max] < 60)
    }
}
