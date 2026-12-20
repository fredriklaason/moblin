@testable import Harness
import Testing

struct MediaRecoverySuite {
    @Test
    func senderDropArmsUntilFeedbackShowsRoom() {
        let start = ContinuousClock.now
        var policy = KeyframeRecovery(latencyMs: 1000)
        policy.mediaRecovery = true
        let queued = policy.feedback(ack: 2, pendingMs: 940, rttMs: 100, now: start, drops: 1)
        #expect(!queued)
        let duplicate = policy.feedback(ack: 2, pendingMs: 100, rttMs: 100, now: start + .milliseconds(50), drops: 1)
        #expect(!duplicate)
        let drained = policy.feedback(ack: 3, pendingMs: 100, rttMs: 100, now: start + .milliseconds(80), drops: 1)
        #expect(drained)
        let cooldown = policy.feedback(ack: 4, pendingMs: 100, rttMs: 100, now: start + .milliseconds(90), drops: 2)
        #expect(!cooldown)
        #expect(policy.damageRequests == 1)
    }

    @Test
    func overdueQueueArmsWithoutDropOrAckStall() {
        let start = ContinuousClock.now
        var policy = KeyframeRecovery(latencyMs: 1500)
        policy.mediaRecovery = true
        let overdue = policy.feedback(ack: 1, pendingMs: 1510, rttMs: 160, now: start)
        #expect(!overdue)
        let recovered = policy.feedback(ack: 2, pendingMs: 120, rttMs: 160, now: start + .milliseconds(100))
        #expect(recovered)
        let later = policy.feedback(ack: 3, pendingMs: 120, rttMs: 160, now: start + .seconds(2))
        #expect(!later)
        #expect(policy.damageRequests == 1)
    }

    @Test
    func ordinaryPolicyIgnoresDropCounter() {
        var policy = KeyframeRecovery(latencyMs: 1000)
        let ordinary = policy.feedback(ack: 1, pendingMs: 100, rttMs: 100, now: .now, drops: 4)
        #expect(!ordinary)
        #expect(policy.damageRequests == 0)
    }
}
