@testable import Harness
import Testing

struct RegistrationSuite {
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
}
