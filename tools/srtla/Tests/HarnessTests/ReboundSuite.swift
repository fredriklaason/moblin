@testable import Harness
import Testing

private func sample(rtt: Double = 250, buffer: Int32 = 0, retransmitted: Int32 = 0, dropped: Int32 = 0,
                    sendMbps: Double = 1, transport: Int64? = nil) -> ReboundSample
{
    ReboundSample(rttMs: rtt, pendingMs: Int64(rtt) + Int64(buffer), retransmitted: retransmitted, dropped: dropped,
                  sendMbps: sendMbps, transportBps: transport)
}

private func controller(start: Int64 = 1_000_000, warmup: [ReboundSample] = [],
                        surge: Bool = false) -> ReboundController
{
    let controller = ReboundController(target: 4_500_000, latencyMs: 1000, start: start, surge: surge)
    for item in warmup {
        controller.update(item)
    }
    return controller
}

private let highRtt = (0 ..< 20).map { sample(rtt: [210, 285, 240, 300, 225][$0 % 5]) }

private let collapse = [sample()] + (0 ..< 9).map { _ in sample(buffer: 900) }
    + (0 ..< 2).map { _ in sample() }

private func dropCollapse(buffer: Int32) -> [ReboundSample] {
    [sample(sendMbps: 3), sample(dropped: 1, sendMbps: 3)]
        + (0 ..< 2).map { _ in sample(buffer: buffer, dropped: 1, sendMbps: 3) }
}

struct SurgeCase: CustomTestStringConvertible {
    let testDescription: String
    let start: Int64
    let warmup: [ReboundSample]
    let next: ReboundSample
    let expected: Int64
    var surge = true
}

struct CongestionCase: CustomTestStringConvertible {
    let testDescription: String
    let next: ReboundSample
    let expected: Int64
}

struct ReboundSuite {
    @Test
    func startupRttDoesNotSetALowBaseline() {
        let controller = controller()
        for tick in 1 ... 25 {
            let rtt = ReboundController.sampleRtt(tick < 5 ? 100 : 240, tick: tick)
            controller.update(sample(rtt: rtt))
        }
        #expect(controller.baseRtt == 240)
        #expect(controller.bitrate > 2_000_000)
    }

    @Test
    func waitsForRttBeforeActing() {
        let controller = controller()
        #expect(controller.update(sample(rtt: 0)) == 1_000_000)
    }

    @Test
    func highButStableRttDoesNotCut() {
        let controller = controller(warmup: highRtt)
        #expect(controller.update(sample(rtt: 260)) > 1_000_000)
    }

    @Test
    func reboundsFromCollapseWithinSeconds() {
        let controller = controller(start: 50000, warmup: highRtt)
        #expect(controller.update(sample(rtt: 240)) > 1_500_000)
    }

    @Test
    func growthIsBoundedByTransportRate() {
        let controller = controller(warmup: Array(highRtt.prefix(1)))
        #expect(controller.update(sample(rtt: 240, transport: 300_000)) == 1_000_000)
    }

    @Test(arguments: [
        CongestionCase(testDescription: "queueing delay", next: sample(rtt: 520), expected: 850_000),
        CongestionCase(testDescription: "send buffer backlog", next: sample(rtt: 250, buffer: 300), expected: 850_000),
        CongestionCase(testDescription: "retransmissions", next: sample(rtt: 250, retransmitted: 40), expected: 850_000),
        CongestionCase(testDescription: "sender drops", next: sample(rtt: 250, dropped: 3), expected: 600_000),
        CongestionCase(testDescription: "extreme delay", next: sample(rtt: 1300), expected: 600_000),
    ])
    func realCongestionCuts(_ test: CongestionCase) {
        let controller = controller(warmup: [sample(rtt: 250)])
        #expect(controller.update(test.next) == test.expected)
    }

    @Test
    func holdsAfterCutUntilFeedbackArrives() {
        let controller = controller(warmup: [sample(rtt: 250), sample(rtt: 520)])
        #expect(controller.update(sample(rtt: 600)) == 850_000)
    }

    @Test
    func higherStableRttAfterHandoffAllowsRecovery() {
        let controller = controller(warmup: [sample(rtt: 45)] + (0 ..< 25).map { _ in sample(rtt: 260) })
        #expect(controller.bitrate > 2_000_000)
    }

    @Test
    func sustainedBacklogPreventsRebound() {
        let controller = controller(warmup: (0 ..< 20).map { _ in sample(buffer: 600) })
        #expect(controller.bitrate < 300_000)
        for _ in 0 ..< 15 {
            controller.update(sample())
        }
        #expect(controller.bitrate > 1_500_000)
    }

    @Test
    func probesGentlyNearPreviousCongestion() {
        let controller = controller(warmup: [sample(rtt: 250), sample(rtt: 520)]
            + (0 ..< 4).map { _ in sample(rtt: 250) })
        #expect(controller.update(sample(rtt: 250)) < 1_100_000)
    }

    @Test(arguments: [
        SurgeCase(testDescription: "flat backlog", start: 1_000_000,
                  warmup: [sample()] + (0 ..< 4).map { _ in sample(buffer: 900) },
                  next: sample(buffer: 900), expected: 360_000),
        SurgeCase(testDescription: "drops while draining", start: 1_000_000,
                  warmup: [sample(), sample(buffer: 900), sample(buffer: 800, dropped: 1),
                           sample(buffer: 700, dropped: 2), sample(buffer: 600, dropped: 3)],
                  next: sample(buffer: 500, dropped: 4), expected: 360_000),
        SurgeCase(testDescription: "draining above sender rate", start: 1_000_000,
                  warmup: [sample(sendMbps: 0.5)] + [900, 800, 700, 600].map { sample(buffer: $0, sendMbps: 0.5) },
                  next: sample(buffer: 500, sendMbps: 0.5), expected: 510_000),
    ])
    func surgeStillCutsUnderPressure(_ test: SurgeCase) {
        let controller = controller(start: test.start, warmup: test.warmup, surge: true)
        #expect(controller.update(test.next) == test.expected)
    }

    @Test
    func surgeHoldsWhileBacklogDrainsBelowSenderRate() {
        let controller = controller(warmup: [sample()] + [900, 800, 700, 600].map { sample(buffer: $0) }, surge: true)
        #expect(controller.update(sample(buffer: 500)) == 600_000)
    }

    @Test(arguments: [
        SurgeCase(testDescription: "rebound after collapse", start: 3_000_000, warmup: collapse,
                  next: sample(), expected: 798_000, surge: false),
        SurgeCase(testDescription: "drop without drained backlog", start: 3_000_000,
                  warmup: dropCollapse(buffer: 120), next: sample(buffer: 120, dropped: 1, sendMbps: 3),
                  expected: 2_160_000),
    ])
    func reboundGrowthWithoutSurge(_ test: SurgeCase) {
        let controller = controller(start: test.start, warmup: test.warmup, surge: test.surge)
        #expect(controller.update(test.next) == test.expected)
    }

    @Test(arguments: [
        SurgeCase(testDescription: "drained collapse", start: 3_000_000, warmup: collapse,
                  next: sample(), expected: 1_599_000),
        SurgeCase(testDescription: "confirms before next step", start: 3_000_000, warmup: collapse + [sample()],
                  next: sample(), expected: 1_599_000),
        SurgeCase(testDescription: "drop with drained backlog", start: 3_000_000,
                  warmup: dropCollapse(buffer: 0), next: sample(dropped: 1, sendMbps: 3), expected: 2_550_000),
        SurgeCase(testDescription: "bounded by sender rate", start: 3_000_000,
                  warmup: collapse + [sample(), sample()], next: sample(), expected: 2_000_000),
    ])
    func surgeRecoversAfterDrain(_ test: SurgeCase) {
        let controller = controller(start: test.start, warmup: test.warmup, surge: true)
        #expect(controller.update(test.next) == test.expected)
    }
}
