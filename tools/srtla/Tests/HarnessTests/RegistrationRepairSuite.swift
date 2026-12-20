@testable import Harness
import Testing

struct RegistrationRepairSuite {
    @Test
    func onlyRetriesOldEnoughPacketsWithTimeToArrive() {
        var policy = SrtRegistrationRepair()
        let start = ContinuousClock.now
        let ages = policy.window(now: start + .milliseconds(200), lastFeedback: start,
                                 rttUs: 300_000, latencyMs: 1000)
        #expect(ages == 300_000 ..< 820_000)
    }

    @Test
    func needsFeedbackSilenceAndLimitsBurstsAcrossLinks() {
        var policy = SrtRegistrationRepair()
        let start = ContinuousClock.now
        func window(_ ms: Int) -> Range<Int64>? {
            policy.window(now: start + .milliseconds(ms), lastFeedback: start,
                          rttUs: 200_000, latencyMs: 1000)
        }
        #expect(window(179) == nil)
        #expect(window(180) != nil)
        #expect(window(1179) == nil)
        #expect(window(1180) != nil)
    }

    @Test
    func requiresValidRttWithinPlayoutBudget() {
        var policy = SrtRegistrationRepair()
        let start = ContinuousClock.now
        for rtt: UInt32 in [0, 400_000, 900_000] {
            let ages = policy.window(now: start + .seconds(1), lastFeedback: start, rttUs: rtt, latencyMs: 600)
            #expect(ages == nil)
        }
    }
}

struct PacedReplaySuite {
    let start = ContinuousClock.now

    func replay(count: Int, ageMs: Int = 300) -> SrtPacedReplay {
        var replay = SrtPacedReplay()
        let candidates = (0 ..< count).map {
            SrtReplayCandidate(sequenceNumber: UInt32($0), createdAt: start - .milliseconds(ageMs - $0))
        }
        replay.start(candidates: candidates, now: start)
        return replay
    }

    @Test
    func firstReleaseIsBoundedBurst() {
        var policy = replay(count: 20)
        let released = policy.release(now: start, ratePps: 1000, rttUs: 100_000, latencyMs: 1000,
                                      retransmitsQueued: 0, queuedAgeUs: nil) { _ in true }
        #expect(released == Array(0 ..< 8))
    }

    @Test
    func laterReleasesFollowShareOfObservedRate() {
        var policy = replay(count: 20)
        _ = policy.release(now: start, ratePps: 1000, rttUs: 100_000, latencyMs: 1000,
                           retransmitsQueued: 0, queuedAgeUs: nil) { _ in true }
        let released = policy.release(now: start + .milliseconds(10), ratePps: 1000, rttUs: 100_000,
                                      latencyMs: 1000, retransmitsQueued: 0, queuedAgeUs: nil) { _ in true }
        #expect(released == [8, 9])
    }

    @Test
    func lowObservedRateLimitsReplay() {
        var policy = replay(count: 20)
        _ = policy.release(now: start, ratePps: 40, rttUs: 100_000, latencyMs: 1000,
                           retransmitsQueued: 0, queuedAgeUs: nil) { _ in true }
        let released = policy.release(now: start + .milliseconds(150), ratePps: 40, rttUs: 100_000,
                                      latencyMs: 1000, retransmitsQueued: 0, queuedAgeUs: nil) { _ in true }
        #expect(released == [8])
    }

    @Test
    func yieldsToQueuedRetransmissions() {
        var policy = replay(count: 20)
        let released = policy.release(now: start, ratePps: 1000, rttUs: 100_000, latencyMs: 1000,
                                      retransmitsQueued: 1, queuedAgeUs: nil) { _ in true }
        #expect(released.isEmpty)
    }

    @Test
    func holdsWhileSendQueueIsBacklogged() {
        var policy = replay(count: 20)
        let released = policy.release(now: start, ratePps: 1000, rttUs: 100_000, latencyMs: 1000,
                                      retransmitsQueued: 0, queuedAgeUs: 60000) { _ in true }
        #expect(released.isEmpty)
    }

    @Test
    func expiresCandidatesPastPlayoutDeadline() {
        var policy = replay(count: 4, ageMs: 922)
        let released = policy.release(now: start, ratePps: 1000, rttUs: 100_000, latencyMs: 1000,
                                      retransmitsQueued: 0, queuedAgeUs: nil) { _ in true }
        #expect(released == [3])
        #expect(policy.stats.expired == 3)
    }

    @Test
    func skipsAckedPacketsWithoutSpendingCredit() {
        var policy = replay(count: 20)
        let released = policy.release(now: start, ratePps: 1000, rttUs: 100_000, latencyMs: 1000,
                                      retransmitsQueued: 0, queuedAgeUs: nil) { $0 >= 5 }
        #expect(released == Array(5 ..< 13))
        #expect(policy.stats.skipped == 5)
    }

    @Test
    func cancelDropsRemainingPlan() {
        var policy = replay(count: 20)
        policy.cancel()
        #expect(!policy.isActive)
        #expect(policy.stats == SrtReplayStats(planned: 20, cancelled: 20))
    }
}

struct ReplayFeedbackSuite {
    let start = ContinuousClock.now

    @Test
    func usesAcknowledgedVolumeOverTimeAndSmoothsChanges() {
        var rate = SrtAckRate()
        rate.record(acknowledged: 10, now: start)
        rate.record(acknowledged: 30, now: start + .milliseconds(200))
        #expect(rate.packetsPerSecond == 0)
        rate.record(acknowledged: 20, now: start + .milliseconds(500))
        #expect(rate.packetsPerSecond == 100)
        rate.record(acknowledged: 0, now: start + .seconds(1))
        #expect(rate.packetsPerSecond == 60)
    }

    @Test
    func staleFeedbackCannotTriggerOrHideARecovery() {
        var policy = KeyframeRecovery(latencyMs: 1000)
        func request(_ ack: UInt32, _ ms: Int) -> Bool {
            policy.feedback(ack: ack, pendingMs: 700, rttMs: 200, now: start + .milliseconds(ms))
        }
        #expect(!request(10, 0))
        #expect(!request(11, 250))
        #expect(!request(11, 600))
        #expect(!request(9, 650))
        #expect(request(12, 700))
        #expect(!request(13, 1100))
        #expect(request(14, 1700))
    }

    @Test
    func slowAcknowledgementsNeedAnOldPacketBeyondNormalRtt() {
        var policy = KeyframeRecovery(latencyMs: 1000)
        let initial = policy.feedback(ack: 1, pendingMs: 900, rttMs: 200, now: start)
        #expect(!initial)
        let young = policy.feedback(ack: 2, pendingMs: 599, rttMs: 200, now: start + .seconds(1))
        #expect(!young)
        let normal = policy.feedback(ack: 3, pendingMs: 600, rttMs: 500, now: start + .seconds(2))
        #expect(!normal)
        let stalled = policy.feedback(ack: 4, pendingMs: 650, rttMs: 500, now: start + .seconds(3))
        #expect(stalled)
    }

    @Test
    func progressCanWrapTheSequenceNumber() {
        var policy = KeyframeRecovery(latencyMs: 1000)
        let initial = policy.feedback(ack: 0x7FFF_FFFE, pendingMs: 900, rttMs: 200, now: start)
        #expect(!initial)
        let wrapped = policy.feedback(ack: 0, pendingMs: 900, rttMs: 200, now: start + .milliseconds(300))
        #expect(wrapped)
    }
}
