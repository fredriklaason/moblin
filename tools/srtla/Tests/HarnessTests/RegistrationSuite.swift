@testable import Harness
import Testing

struct RegistrationSuite {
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
