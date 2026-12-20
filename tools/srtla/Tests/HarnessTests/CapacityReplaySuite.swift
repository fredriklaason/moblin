@testable import Harness
import Testing

struct CapacityReplayCase: CustomTestStringConvertible {
    let name: String
    var offeredPps = 400.0
    var ackedPps = 400.0
    var queuedAgeUs: Int64?
    var rttUs: UInt32 = 100_000
    var rttFloorUs: UInt32 = 90000

    var testDescription: String {
        name
    }
}

struct CapacityReplaySuite {
    let start = ContinuousClock.now

    func replay(count: Int, ageMs: Int = 300) -> SrtPacedReplay {
        var replay = SrtPacedReplay()
        let candidates = (0 ..< count).map {
            SrtReplayCandidate(sequenceNumber: UInt32($0), createdAt: start - .milliseconds(ageMs - $0))
        }
        replay.start(candidates: candidates, now: start)
        return replay
    }

    @Test(arguments: [
        CapacityReplayCase(name: "steady link"),
        CapacityReplayCase(name: "short queue", queuedAgeUs: 10000),
        CapacityReplayCase(name: "acks draining backlog", ackedPps: 900),
    ])
    func allowsReplayWithHeadroom(_ test: CapacityReplayCase) {
        #expect(SrtReplayCapacity.hasSpare(offeredPps: test.offeredPps,
                                           ackedPps: test.ackedPps,
                                           queuedAgeUs: test.queuedAgeUs,
                                           rttUs: test.rttUs,
                                           rttFloorUs: test.rttFloorUs))
    }

    @Test(arguments: [
        CapacityReplayCase(name: "no feedback yet", ackedPps: 0, rttUs: 0, rttFloorUs: 0),
        CapacityReplayCase(name: "send queue backing up", queuedAgeUs: 25000),
        CapacityReplayCase(name: "acks fall behind offered rate", ackedPps: 340),
        CapacityReplayCase(name: "rtt inflated by queueing", rttUs: 160_000),
        CapacityReplayCase(name: "long path rtt inflated by half", rttUs: 330_000, rttFloorUs: 210_000),
    ])
    func withholdsReplayWithoutHeadroom(_ test: CapacityReplayCase) {
        #expect(!SrtReplayCapacity.hasSpare(offeredPps: test.offeredPps,
                                            ackedPps: test.ackedPps,
                                            queuedAgeUs: test.queuedAgeUs,
                                            rttUs: test.rttUs,
                                            rttFloorUs: test.rttFloorUs))
    }

    @Test
    func withheldPlanReleasesNothing() {
        var policy = replay(count: 20)
        let released = policy.release(now: start, ratePps: 1000, rttUs: 100_000, latencyMs: 1000,
                                      retransmitsQueued: 0, queuedAgeUs: nil, spareCapacity: false) { _ in true }
        #expect(released.isEmpty)
    }

    @Test
    func withheldPlanIsCountedAndCleared() {
        var policy = replay(count: 20)
        _ = policy.release(now: start, ratePps: 1000, rttUs: 100_000, latencyMs: 1000,
                           retransmitsQueued: 0, queuedAgeUs: nil, spareCapacity: false) { _ in true }
        #expect(policy.stats == SrtReplayStats(planned: 20, withheld: 20))
    }

    @Test
    func expiredCandidatesAreNotCountedAsWithheld() {
        var policy = replay(count: 4, ageMs: 922)
        _ = policy.release(now: start, ratePps: 1000, rttUs: 100_000, latencyMs: 1000,
                           retransmitsQueued: 0, queuedAgeUs: nil, spareCapacity: false) { _ in true }
        #expect(policy.stats == SrtReplayStats(planned: 4, expired: 3, withheld: 1))
    }

    @Test
    func rttFloorTracksMinimumWithinWindow() {
        var floor = SrtRttFloor()
        floor.update(rttUs: 120_000, now: start)
        floor.update(rttUs: 90000, now: start + .seconds(1))
        floor.update(rttUs: 200_000, now: start + .seconds(2))
        #expect(floor.valueUs == 90000)
    }

    @Test
    func rttFloorForgetsOldMinimumAfterWindow() {
        var floor = SrtRttFloor()
        floor.update(rttUs: 90000, now: start)
        floor.update(rttUs: 200_000, now: start + .seconds(11))
        floor.update(rttUs: 210_000, now: start + .seconds(22))
        #expect(floor.valueUs == 200_000)
    }
}
