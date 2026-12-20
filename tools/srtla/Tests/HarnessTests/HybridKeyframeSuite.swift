@testable import Harness
import Testing

struct HybridKeyframeSuite {
    private let start = ContinuousClock.now

    @Test
    func requestsImmediatelyWhenBacklogLeavesHeadroom() {
        var policy = KeyframeRecovery(latencyMs: 1000, hybrid: true)
        let ack10 = policy.feedback(ack: 10, pendingMs: 100, rttMs: 200, now: start + .milliseconds(0))
        #expect(!ack10)
        let ack11 = policy.feedback(ack: 11, pendingMs: 650, rttMs: 200, now: start + .milliseconds(500))
        #expect(ack11)
        #expect(policy.immediateRequests == 1)
        #expect(policy.deferredRequests == 0)
    }

    @Test
    func defersUnderCongestionUntilBacklogDrains() {
        var policy = KeyframeRecovery(latencyMs: 1000, hybrid: true)
        let ack10 = policy.feedback(ack: 10, pendingMs: 100, rttMs: 200, now: start + .milliseconds(0))
        #expect(!ack10)
        let ack11 = policy.feedback(ack: 11, pendingMs: 900, rttMs: 200, now: start + .milliseconds(500))
        #expect(!ack11)
        let ack12 = policy.feedback(ack: 12, pendingMs: 850, rttMs: 200, now: start + .milliseconds(600))
        #expect(!ack12)
        let ack13 = policy.feedback(ack: 13, pendingMs: 500, rttMs: 200, now: start + .milliseconds(650))
        #expect(ack13)
        #expect(policy.immediateRequests == 0)
        #expect(policy.deferredRequests == 1)
    }

    @Test
    func deferredRequestFiresAtDeadlineWithoutDrain() {
        var policy = KeyframeRecovery(latencyMs: 1000, hybrid: true)
        let ack10 = policy.feedback(ack: 10, pendingMs: 100, rttMs: 200, now: start + .milliseconds(0))
        #expect(!ack10)
        let ack11 = policy.feedback(ack: 11, pendingMs: 900, rttMs: 200, now: start + .milliseconds(500))
        #expect(!ack11)
        let ack12 = policy.feedback(ack: 12, pendingMs: 850, rttMs: 200, now: start + .milliseconds(690))
        #expect(!ack12)
        let ack13 = policy.feedback(ack: 13, pendingMs: 850, rttMs: 200, now: start + .milliseconds(700))
        #expect(ack13)
        #expect(policy.deferredRequests == 1)
    }

    @Test
    func deferredRequestWaitsWhileFeedbackIsStillStalling() {
        var policy = KeyframeRecovery(latencyMs: 1000, hybrid: true)
        let ack10 = policy.feedback(ack: 10, pendingMs: 100, rttMs: 200, now: start + .milliseconds(0))
        #expect(!ack10)
        let ack11 = policy.feedback(ack: 11, pendingMs: 900, rttMs: 200, now: start + .milliseconds(500))
        #expect(!ack11)
        let ack12 = policy.feedback(ack: 12, pendingMs: 500, rttMs: 200, now: start + .milliseconds(900))
        #expect(!ack12)
        let ack13 = policy.feedback(ack: 13, pendingMs: 500, rttMs: 200, now: start + .milliseconds(1000))
        #expect(ack13)
    }

    @Test
    func dropsStallsWithinTwoSecondsOfPreviousRequest() {
        var policy = KeyframeRecovery(latencyMs: 1000, hybrid: true)
        let ack10 = policy.feedback(ack: 10, pendingMs: 100, rttMs: 200, now: start + .milliseconds(0))
        #expect(!ack10)
        let ack11 = policy.feedback(ack: 11, pendingMs: 650, rttMs: 200, now: start + .milliseconds(500))
        #expect(ack11)
        let ack12 = policy.feedback(ack: 12, pendingMs: 100, rttMs: 200, now: start + .milliseconds(600))
        #expect(!ack12)
        let ack13 = policy.feedback(ack: 13, pendingMs: 900, rttMs: 200, now: start + .milliseconds(1000))
        #expect(!ack13)
        let ack14 = policy.feedback(ack: 14, pendingMs: 300, rttMs: 200, now: start + .milliseconds(1100))
        #expect(!ack14)
        let ack15 = policy.feedback(ack: 15, pendingMs: 300, rttMs: 200, now: start + .milliseconds(2600))
        #expect(!ack15)
        let ack16 = policy.feedback(ack: 16, pendingMs: 650, rttMs: 200, now: start + .milliseconds(3000))
        #expect(ack16)
        #expect(policy.immediateRequests == 2)
        #expect(policy.deferredRequests == 0)
    }

    @Test
    func ignoresStallsWithoutRecoveryWorthyBacklog() {
        var policy = KeyframeRecovery(latencyMs: 1000, hybrid: true)
        let ack10 = policy.feedback(ack: 10, pendingMs: 100, rttMs: 200, now: start + .milliseconds(0))
        #expect(!ack10)
        let ack11 = policy.feedback(ack: 11, pendingMs: 300, rttMs: 200, now: start + .milliseconds(500))
        #expect(!ack11)
        let ack12 = policy.feedback(ack: 12, pendingMs: 300, rttMs: 200, now: start + .milliseconds(3000))
        #expect(!ack12)
    }

    @Test
    func ignoresStaleAcks() {
        var policy = KeyframeRecovery(latencyMs: 1000, hybrid: true)
        let ack10 = policy.feedback(ack: 10, pendingMs: 100, rttMs: 200, now: start + .milliseconds(0))
        #expect(!ack10)
        let ack9 = policy.feedback(ack: 9, pendingMs: 650, rttMs: 200, now: start + .milliseconds(500))
        #expect(!ack9)
        let ack11 = policy.feedback(ack: 11, pendingMs: 650, rttMs: 200, now: start + .milliseconds(600))
        #expect(ack11)
    }
}
