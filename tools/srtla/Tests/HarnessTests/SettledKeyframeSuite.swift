@testable import Harness
import Testing

struct SettledKeyframeSuite {
    private func makeFeedback() -> (UInt32, Int64, Int) -> Bool {
        let start = ContinuousClock.now
        var policy = KeyframeRecovery(latencyMs: 1000, settled: true)
        return { ack, pending, ms in
            policy.feedback(ack: ack, pendingMs: pending, rttMs: 200, now: start + .milliseconds(ms))
        }
    }

    @Test
    func waitsForSteadyFeedbackInsteadOfFirstAdvancingAck() {
        let feedback = makeFeedback()
        #expect(!feedback(10, 100, 0))
        #expect(!feedback(11, 800, 500))
        #expect(!feedback(12, 500, 600))
        #expect(feedback(13, 400, 750))
    }

    @Test
    func repeatedStallRestartsTheWindowAndCoalescesRequests() {
        let feedback = makeFeedback()
        #expect(!feedback(10, 100, 0))
        #expect(!feedback(11, 800, 500))
        #expect(!feedback(12, 900, 900))
        #expect(!feedback(13, 400, 1000))
        #expect(feedback(14, 400, 1150))
        #expect(!feedback(15, 300, 1300))
    }

    @Test
    func waitsForBacklogToDrainUntilDeadline() {
        let feedback = makeFeedback()
        #expect(!feedback(10, 100, 0))
        #expect(!feedback(11, 800, 500))
        #expect(!feedback(12, 750, 750))
        #expect(!feedback(13, 750, 1000))
        #expect(!feedback(14, 750, 1250))
        #expect(!feedback(15, 750, 1500))
        #expect(!feedback(16, 750, 1750))
        #expect(!feedback(17, 750, 2000))
        #expect(!feedback(18, 750, 2250))
        #expect(feedback(19, 750, 2500))
    }

    @Test
    func spacesRequestsAtLeastTwoSecondsApart() {
        let feedback = makeFeedback()
        #expect(!feedback(10, 100, 0))
        #expect(!feedback(11, 800, 500))
        #expect(feedback(12, 400, 750))
        #expect(!feedback(13, 800, 1100))
        #expect(!feedback(14, 400, 1350))
        #expect(!feedback(15, 400, 1600))
        #expect(!feedback(16, 400, 1850))
        #expect(!feedback(17, 400, 2100))
        #expect(!feedback(18, 400, 2350))
        #expect(!feedback(19, 400, 2600))
        #expect(feedback(20, 400, 2750))
    }

    @Test
    func ignoresStallsWithoutRecoveryWorthyBacklog() {
        let feedback = makeFeedback()
        #expect(!feedback(10, 100, 0))
        #expect(!feedback(11, 200, 500))
        #expect(!feedback(12, 200, 1000))
        #expect(!feedback(13, 200, 3000))
    }

    @Test
    func ignoresStaleAcks() {
        let feedback = makeFeedback()
        #expect(!feedback(10, 100, 0))
        #expect(!feedback(11, 800, 500))
        #expect(!feedback(9, 400, 750))
        #expect(feedback(12, 400, 760))
    }
}
