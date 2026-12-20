@testable import Harness
import Testing

private func sample(rtt: Double = 250, buffer: Int32 = 0, retransmitted: Int32 = 0, dropped: Int32 = 0,
                    sendMbps: Double = 1, transport: Int64? = nil) -> ReboundSample
{
    ReboundSample(rttMs: rtt, pendingMs: Int64(rtt) + Int64(buffer), retransmitted: retransmitted, dropped: dropped,
                  sendMbps: sendMbps, transportBps: transport)
}

private func controller(start: Int64 = 1_000_000, warmup: [ReboundSample] = []) -> ReboundController {
    let controller = ReboundController(target: 4_500_000, latencyMs: 1000, start: start)
    for item in warmup {
        controller.update(item)
    }
    return controller
}

private let highRtt = (0 ..< 20).map { sample(rtt: [210, 285, 240, 300, 225][$0 % 5]) }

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
}
