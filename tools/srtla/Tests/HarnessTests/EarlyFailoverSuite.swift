@testable import Harness
import Testing

struct EarlyFailoverSuite {
    @Test
    func lossesNeedLinkSilenceAndConfirmationResetsThem() {
        let start = ContinuousClock.now
        var health = SrtlaLinkHealth(now: start, earlyFailover: true)
        health.recordLoss()
        health.recordLoss()
        #expect(!health.isStalled(now: start + .milliseconds(300), rtt: 310))
        health.recordLoss()
        #expect(!health.isStalled(now: start + .milliseconds(359), rtt: 310))
        #expect(health.isStalled(now: start + .milliseconds(360), rtt: 310))
        health.confirm(now: start + .milliseconds(400))
        #expect(!health.isStalled(now: start + .milliseconds(900), rtt: 310))
    }

    @Test
    func lowerRttCanOutweighALargerSlowWindow() {
        #expect(srtlaRetryScore(score: 20, rtt: 45) > srtlaRetryScore(score: 80, rtt: 265))
        #expect(srtlaRetryScore(score: 20, rtt: 0) == 20)
        #expect(srtlaRetryScore(score: -1, rtt: 10) == -1)
    }

    @Test
    func defaultPreservesOriginalThreshold() {
        let start = ContinuousClock.now
        var health = SrtlaLinkHealth(now: start)
        health.recordLoss()
        health.recordLoss()
        health.recordLoss()
        #expect(!health.isStalled(now: start + .seconds(1), rtt: 45))
    }
}
