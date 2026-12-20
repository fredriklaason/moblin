@testable import Harness
import Testing

struct LinkReplayCase: CustomTestStringConvertible {
    let name: String
    var link = SrtlaLinkEstimate(deliveredPps: 300,
                                 rttUs: 100_000,
                                 rttFloorUs: 90000,
                                 inFlight: 10,
                                 window: 20)

    var testDescription: String {
        name
    }
}

struct LinkRateCase: CustomTestStringConvertible {
    let name: String
    let link: SrtlaLinkEstimate
    let expectedPps: Double

    var testDescription: String {
        name
    }
}

struct LinkReplaySuite {
    let start = ContinuousClock.now

    func capacity(deliveries: Int, spacingMs: Int, rttUs: UInt32) -> SrtlaLinkCapacity {
        var capacity = SrtlaLinkCapacity()
        for index in 0 ..< deliveries {
            capacity.recordDelivery(now: start + .milliseconds(index * spacingMs))
        }
        capacity.update(rttUs: rttUs, now: start)
        return capacity
    }

    @Test(arguments: [
        LinkReplayCase(name: "steady link with window headroom"),
        LinkReplayCase(name: "long path within half floor inflation",
                       link: SrtlaLinkEstimate(deliveredPps: 200, rttUs: 300_000, rttFloorUs: 210_000,
                                               inFlight: 5, window: 20)),
    ])
    func allowsReplayOnLinkWithHeadroom(_ test: LinkReplayCase) {
        #expect(SrtLinkReplayCapacity.hasSpare(link: test.link))
    }

    @Test(arguments: [
        LinkReplayCase(name: "no delivery feedback",
                       link: SrtlaLinkEstimate(rttUs: 100_000, rttFloorUs: 90000, inFlight: 0, window: 20)),
        LinkReplayCase(name: "no rtt sample",
                       link: SrtlaLinkEstimate(deliveredPps: 300, inFlight: 0, window: 20)),
        LinkReplayCase(name: "window full",
                       link: SrtlaLinkEstimate(deliveredPps: 300, rttUs: 100_000, rttFloorUs: 90000,
                                               inFlight: 20, window: 20)),
        LinkReplayCase(name: "rtt inflated by queueing",
                       link: SrtlaLinkEstimate(deliveredPps: 300, rttUs: 160_000, rttFloorUs: 90000,
                                               inFlight: 5, window: 20)),
    ])
    func withholdsReplayOnLinkWithoutHeadroom(_ test: LinkReplayCase) {
        #expect(!SrtLinkReplayCapacity.hasSpare(link: test.link))
    }

    @Test(arguments: [
        LinkRateCase(name: "window headroom limits rate",
                     link: SrtlaLinkEstimate(deliveredPps: 300, rttUs: 100_000, rttFloorUs: 90000,
                                             inFlight: 15, window: 20),
                     expectedPps: 50),
        LinkRateCase(name: "delivery rate limits rate",
                     link: SrtlaLinkEstimate(deliveredPps: 40, rttUs: 100_000, rttFloorUs: 90000,
                                             inFlight: 0, window: 20),
                     expectedPps: 40),
        LinkRateCase(name: "full window gives no rate",
                     link: SrtlaLinkEstimate(deliveredPps: 300, rttUs: 100_000, rttFloorUs: 90000,
                                             inFlight: 25, window: 20),
                     expectedPps: 0),
    ])
    func pacesReplayToLinkRate(_ test: LinkRateCase) {
        #expect(SrtLinkReplayCapacity.ratePps(link: test.link) == test.expectedPps)
    }

    @Test
    func estimatesDeliveryRateFromLinkAcks() {
        let capacity = capacity(deliveries: 5, spacingMs: 125, rttUs: 80000)
        #expect(capacity.estimate(now: start + .milliseconds(500), inFlight: 3, window: 20)
            == SrtlaLinkEstimate(deliveredPps: 8,
                                 rttUs: 80000,
                                 rttFloorUs: 80000,
                                 inFlight: 3,
                                 window: 20))
    }

    @Test
    func staleFeedbackCannotFundReplayAfterARebind() {
        var link = capacity(deliveries: 5, spacingMs: 125, rttUs: 80000)
        let now = start + .seconds(2)
        #expect(link.estimate(now: now, inFlight: 0, window: 20).deliveredPps == 0)
        link.recordDelivery(now: now)
        #expect(link.estimate(now: now, inFlight: 0, window: 20).deliveredPps == 0)
    }

    @Test
    func initialBurstFitsReturningWindow() {
        var replay = SrtPacedReplay()
        let link = SrtlaLinkEstimate(deliveredPps: 300, rttUs: 100_000, rttFloorUs: 90000, inFlight: 19, window: 20)
        replay.start(candidates: (0 ..< 5).map {
            SrtReplayCandidate(sequenceNumber: UInt32($0), createdAt: start - .milliseconds(300))
        }, now: start, link: link)
        let released = replay.release(now: start, ratePps: SrtLinkReplayCapacity.ratePps(link: link),
                                      rttUs: 100_000, latencyMs: 1000, retransmitsQueued: 0,
                                      queuedAgeUs: nil) { _ in true }
        #expect(released == [0])
    }

    @Test
    func withheldLinkPlanCountsWithheld() {
        var replay = SrtPacedReplay()
        replay.start(candidates: (0 ..< 5).map {
            SrtReplayCandidate(sequenceNumber: UInt32($0), createdAt: start - .milliseconds(300))
        }, now: start)
        _ = replay.release(now: start, ratePps: 1000, rttUs: 100_000, latencyMs: 1000, retransmitsQueued: 0,
                           queuedAgeUs: nil,
                           spareCapacity: SrtLinkReplayCapacity.hasSpare(link: SrtlaLinkEstimate())) { _ in true }
        #expect(replay.stats == SrtReplayStats(planned: 5, withheld: 5))
    }
}
