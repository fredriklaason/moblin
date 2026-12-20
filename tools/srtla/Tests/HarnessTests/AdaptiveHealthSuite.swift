@testable import Harness
import Testing

struct AdaptiveHealthSuite {
    private func steady(_ health: inout SrtlaAdaptiveLinkHealth, start: ContinuousClock.Instant,
                        rtt: Int, count: Int = 20)
    {
        for index in 0 ..< count {
            health.recordRtt(ms: rtt, now: start + .milliseconds(10 * index))
        }
    }

    @Test
    func steadyLinkIsHealthy() {
        let start = ContinuousClock.now
        var health = SrtlaAdaptiveLinkHealth(now: start)
        steady(&health, start: start, rtt: 40)
        #expect(health.condition(now: start + .milliseconds(200), inFlight: 5, window: 20) == .healthy)
        #expect(health.adjustedScore(90, condition: .healthy) == 90)
    }

    @Test
    func silenceWithPacketsInFlightIsDead() {
        let start = ContinuousClock.now
        var health = SrtlaAdaptiveLinkHealth(now: start)
        steady(&health, start: start, rtt: 40)
        let last = start + .milliseconds(190)
        #expect(health.condition(now: last + .milliseconds(250), inFlight: 3, window: 20) != .dead)
        #expect(health.condition(now: last + .milliseconds(400), inFlight: 3, window: 20) == .dead)
        #expect(health.condition(now: last + .seconds(2), inFlight: 0, window: 20) != .dead)
        health.recordDelivery(now: last + .seconds(2))
        #expect(health.condition(now: last + .seconds(2), inFlight: 3, window: 20) == .healthy)
    }

    @Test
    func deadThresholdGrowsWithJitter() {
        let start = ContinuousClock.now
        var health = SrtlaAdaptiveLinkHealth(now: start)
        for index in 0 ..< 20 {
            health.recordRtt(ms: index.isMultiple(of: 2) ? 100 : 400, now: start)
        }
        #expect(health.silenceLimit() > .milliseconds(500))
        #expect(health.condition(now: start + .milliseconds(400), inFlight: 3, window: 20) == .jittery)
    }

    @Test
    func lossesWithQueueingAreCongestedNotDead() {
        let start = ContinuousClock.now
        var health = SrtlaAdaptiveLinkHealth(now: start)
        steady(&health, start: start, rtt: 40)
        for index in 0 ..< 30 {
            health.recordRtt(ms: 160, now: start + .milliseconds(200 + 10 * index))
            health.recordLoss()
            health.recordDelivery(now: start + .milliseconds(200 + 10 * index))
        }
        let now = start + .milliseconds(500)
        #expect(health.condition(now: now, inFlight: 20, window: 20) == .congested)
        #expect(health.adjustedScore(90, condition: .congested) == 30)
    }

    @Test
    func fullWindowWithInflatedRttIsCongested() {
        let start = ContinuousClock.now
        var health = SrtlaAdaptiveLinkHealth(now: start)
        steady(&health, start: start, rtt: 30)
        for index in 0 ..< 40 {
            health.recordRtt(ms: 120, now: start + .milliseconds(200 + index))
        }
        let now = start + .milliseconds(240)
        #expect(health.condition(now: now, inFlight: 20, window: 20) == .congested)
        #expect(health.condition(now: now, inFlight: 5, window: 20) == .healthy)
    }

    @Test
    func highStableRttIsJittery() {
        let start = ContinuousClock.now
        var health = SrtlaAdaptiveLinkHealth(now: start)
        steady(&health, start: start, rtt: 600)
        #expect(health.condition(now: start + .milliseconds(200), inFlight: 1, window: 20) == .jittery)
        #expect(health.adjustedScore(90, condition: .jittery) == 60)
    }

    @Test
    func scoreAdjustmentKeepsUnusableAndSmallScores() {
        let health = SrtlaAdaptiveLinkHealth(now: .now)
        #expect(health.adjustedScore(-1, condition: .congested) == -1)
        #expect(health.adjustedScore(1, condition: .congested) == 1)
        #expect(health.adjustedScore(50, condition: .dead) == 0)
    }

    @Test
    func probesAreRateLimited() {
        let start = ContinuousClock.now
        var health = SrtlaAdaptiveLinkHealth(now: start)
        let initial = health.shouldProbe(now: start)
        #expect(initial)
        let early = health.shouldProbe(now: start + .milliseconds(50))
        #expect(!early)
        let ready = health.shouldProbe(now: start + .milliseconds(100))
        #expect(ready)
    }
}
