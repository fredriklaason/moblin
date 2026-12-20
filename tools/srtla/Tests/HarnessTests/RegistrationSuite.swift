@testable import Harness
import Testing

struct RegistrationSuite {
    @Test
    func conclusionRetryOnlyUsesAnUnretriedInduction() {
        #expect(HandshakeRtt.sample(reported: 0, handshakeMs: 617, tick: 1, retries: 1, inductionMs: 202) == 202)
        #expect(HandshakeRtt.sample(reported: 37, handshakeMs: 510, tick: 1, retries: 1, inductionMs: 42) == 37)
        #expect(HandshakeRtt.sample(reported: 0, handshakeMs: 617, tick: 1, retries: 2) == 0)
    }

    @Test(arguments: [1, 2, 5])
    func retryDelayCannotInflateFightRtt(tick: Int) {
        #expect(HandshakeRtt.sample(reported: 28, handshakeMs: 370, tick: tick, retries: 1) == 28)
    }

    @Test
    func firstSampleOnlyUsesAnUnambiguousHandshake() {
        #expect(HandshakeRtt
            .sample(reported: 100, handshakeMs: 440, tick: 1, retries: 0, firstOnly: true) == 220)
        #expect(HandshakeRtt
            .sample(reported: 100, handshakeMs: 440, tick: 2, retries: 0, firstOnly: true) == 100)
        #expect(HandshakeRtt
            .sample(reported: 20, handshakeMs: 540, tick: 1, retries: 1, firstOnly: true) == 20)
        #expect(HandshakeRtt
            .sample(reported: 310, handshakeMs: 440, tick: 1, retries: 0, firstOnly: true) == 310)
        #expect(HandshakeRtt
            .sample(reported: 20, handshakeMs: 80, tick: 1, retries: 0, firstOnly: true) == 20)
    }

    @Test
    func rapidRefreshNeedsPendingTrafficOnLongPaths() {
        let policy = SrtlaAdaptiveRegistrationRefresh(rapid: true)
        #expect(policy.silence(rtt: 375, pending: true) == .milliseconds(100))
        #expect(policy.silence(rtt: 375, pending: false) == .milliseconds(1750))
        #expect(policy.silence(rtt: 40, pending: true) == .milliseconds(250))
        #expect(policy.silence(rtt: 0, pending: true) == .milliseconds(250))
    }

    @Test
    func rapidRefreshBacksOffAndLimitsProbesEvenAfterAReply() {
        let start = ContinuousClock.now
        var policy = SrtlaAdaptiveRegistrationRefresh(rapid: true)
        func probe(_ ms: Int, received: Int = 0) -> Bool {
            policy.shouldSend(now: start + .milliseconds(ms), received: start + .milliseconds(received),
                              rtt: 300, pending: true)
        }
        #expect(!probe(99))
        #expect(probe(100))
        #expect(!probe(499))
        #expect(probe(500))
        #expect(!probe(1299))
        #expect(probe(1300))
        #expect(!probe(1500, received: 1350))
        #expect(probe(2100, received: 1350))
    }

    @Test
    func handshakeCalibrationIsBoundedAndNeverHidesHigherRtt() {
        #expect(HandshakeRtt.sample(reported: 100, handshakeMs: 440, tick: 2) == 220)
        #expect(HandshakeRtt.sample(reported: 100, handshakeMs: 900, tick: 5) == 250)
        #expect(HandshakeRtt.sample(reported: 310, handshakeMs: 440, tick: 3) == 310)
        #expect(HandshakeRtt.sample(reported: 100, handshakeMs: 440, tick: 6) == 100)
        #expect(HandshakeRtt.sample(reported: 50, handshakeMs: 120, tick: 1) == 50)
    }

    @Test
    func onlyAnOutstandingRegistrationCanInvalidateThePath() {
        var status = SrtlaRegistrationStatus()
        let unsolicited = status.reject()
        #expect(!unsolicited)
        status.request()
        status.confirm()
        let late = status.reject()
        #expect(!late)
        #expect(!status.rejected)
        status.request()
        let denied = status.reject()
        #expect(denied)
        status.request()
        #expect(status.rejected)
        status.confirm()
        #expect(!status.rejected)
    }

    @Test
    func refreshWaitsForSilenceAndLimitsTraffic() {
        let start = ContinuousClock.now
        var policy = SrtlaRegistrationRefresh()
        let early = policy.shouldSend(now: start + .milliseconds(349), received: start, rtt: 20, pending: true)
        #expect(!early)
        let ready = policy.shouldSend(now: start + .milliseconds(350), received: start, rtt: 20, pending: true)
        #expect(ready)
        let limited = policy.shouldSend(now: start + .seconds(1), received: start, rtt: 20, pending: true)
        #expect(!limited)
        let retry = policy.shouldSend(now: start + .seconds(2), received: start, rtt: 20, pending: true)
        #expect(retry)
        let recent = policy.shouldSend(now: start + .seconds(3), received: start + .milliseconds(2900),
                                   rtt: 20, pending: true)
        #expect(!recent)
    }

    @Test
    func refreshAllowsForLongRoundTripsAndIdleLinks() {
        let start = ContinuousClock.now
        var policy = SrtlaRegistrationRefresh()
        let slow = policy.shouldSend(now: start + .seconds(1), received: start, rtt: 600, pending: true)
        #expect(!slow)
        let idle = policy.shouldSend(now: start + .seconds(1), received: start, rtt: 20, pending: false)
        #expect(!idle)
        let stale = policy.shouldSend(now: start + .milliseconds(1500), received: start, rtt: 20, pending: false)
        #expect(stale)
    }

    @Test
    func adaptiveRefreshRecoversQuicklyAndBacksOff() {
        let start = ContinuousClock.now
        var policy = SrtlaAdaptiveRegistrationRefresh()
        let early = policy.shouldSend(now: start + .milliseconds(249), received: start, rtt: 20, pending: true)
        #expect(!early)
        let first = policy.shouldSend(now: start + .milliseconds(250), received: start, rtt: 20, pending: true)
        #expect(first)
        let tooSoon = policy.shouldSend(now: start + .milliseconds(500), received: start, rtt: 20, pending: true)
        #expect(!tooSoon)
        let second = policy.shouldSend(now: start + .milliseconds(550), received: start, rtt: 20, pending: true)
        #expect(second)
        let backedOff = policy.shouldSend(now: start + .milliseconds(1100), received: start, rtt: 20,
                                          pending: true)
        #expect(!backedOff)
        let third = policy.shouldSend(now: start + .milliseconds(1150), received: start, rtt: 20, pending: true)
        #expect(third)
        let fourth = policy.shouldSend(now: start + .milliseconds(2350), received: start, rtt: 20, pending: true)
        #expect(fourth)
        let capped = policy.shouldSend(now: start + .milliseconds(4750), received: start, rtt: 20, pending: true)
        #expect(capped)
        let stillCapped = policy.shouldSend(now: start + .milliseconds(8749), received: start, rtt: 20,
                                            pending: true)
        #expect(!stillCapped)
    }

    @Test
    func adaptiveRefreshResetsAfterQuietPeriodAndDampsFlapping() {
        let start = ContinuousClock.now
        var policy = SrtlaAdaptiveRegistrationRefresh()
        _ = policy.shouldSend(now: start + .milliseconds(250), received: start, rtt: 20, pending: true)
        _ = policy.shouldSend(now: start + .milliseconds(550), received: start, rtt: 20, pending: true)
        _ = policy.shouldSend(now: start + .milliseconds(1150), received: start, rtt: 20, pending: true)
        let flap = start + .milliseconds(1200)
        let damped = policy.shouldSend(now: flap + .milliseconds(250), received: flap, rtt: 20, pending: true)
        #expect(!damped)
        let allowed = policy.shouldSend(now: flap + .milliseconds(550), received: flap, rtt: 20, pending: true)
        #expect(allowed)
        let later = start + .seconds(30)
        let fresh = policy.shouldSend(now: later + .milliseconds(250), received: later, rtt: 20, pending: true)
        #expect(fresh)
    }

    @Test
    func adaptiveRefreshAllowsForLongRoundTripsAndIdleLinks() {
        let start = ContinuousClock.now
        var policy = SrtlaAdaptiveRegistrationRefresh()
        let slow = policy.shouldSend(now: start + .milliseconds(1249), received: start, rtt: 600, pending: true)
        #expect(!slow)
        let slowReady = policy.shouldSend(now: start + .milliseconds(1250), received: start, rtt: 600,
                                          pending: true)
        #expect(slowReady)
        let slowRetry = policy.shouldSend(now: start + .milliseconds(2449), received: start, rtt: 600,
                                          pending: true)
        #expect(!slowRetry)
        var idlePolicy = SrtlaAdaptiveRegistrationRefresh()
        let idle = idlePolicy.shouldSend(now: start + .milliseconds(1499), received: start, rtt: 20,
                                         pending: false)
        #expect(!idle)
        let stale = idlePolicy.shouldSend(now: start + .milliseconds(1500), received: start, rtt: 20,
                                          pending: false)
        #expect(stale)
        var idleSlowPolicy = SrtlaAdaptiveRegistrationRefresh()
        let idleSlow = idleSlowPolicy.shouldSend(now: start + .milliseconds(2000), received: start, rtt: 600,
                                                 pending: false)
        #expect(!idleSlow)
    }

    @Test
    func adaptiveRefreshSchedulesSparseWakeups() {
        let start = ContinuousClock.now
        var policy = SrtlaAdaptiveRegistrationRefresh()
        let busy = policy.nextCheck(now: start, received: start, rtt: 20, pending: true)
        #expect(busy == .milliseconds(250))
        let idle = policy.nextCheck(now: start, received: start, rtt: 20, pending: false)
        #expect(idle == .milliseconds(500))
        let overdue = policy.nextCheck(now: start + .seconds(3), received: start, rtt: 20, pending: true)
        #expect(overdue == .milliseconds(250))
        _ = policy.shouldSend(now: start + .milliseconds(250), received: start, rtt: 20, pending: true)
        _ = policy.shouldSend(now: start + .milliseconds(550), received: start, rtt: 20, pending: true)
        let backoff = policy.nextCheck(now: start + .milliseconds(550), received: start, rtt: 20, pending: true)
        #expect(backoff == .milliseconds(600))
    }
}
