import Foundation
@testable import Moblin
import Testing

private struct HealthCase: CustomTestStringConvertible {
    let testDescription: String
    let losses: Int
    let silenceMs: Int
    let rttMs: Int
    let stalled: Bool
}

private func makeHealth(now: ContinuousClock.Instant, losses: Int) -> SrtlaLinkHealth {
    var health = SrtlaLinkHealth(now: now)
    for _ in 0 ..< losses {
        health.recordLoss()
    }
    return health
}

struct SrtlaLinkHealthSuite {
    @Test(arguments: [
        HealthCase(testDescription: "idle", losses: 0, silenceMs: 2000, rttMs: 30, stalled: false),
        HealthCase(testDescription: "scattered losses", losses: 9, silenceMs: 500, rttMs: 40, stalled: false),
        HealthCase(testDescription: "short burst", losses: 15, silenceMs: 99, rttMs: 20, stalled: false),
        HealthCase(testDescription: "no uplink", losses: 10, silenceMs: 100, rttMs: 20, stalled: true),
        HealthCase(testDescription: "slow ACK", losses: 20, silenceMs: 240, rttMs: 150, stalled: false),
        HealthCase(testDescription: "two RTTs", losses: 20, silenceMs: 300, rttMs: 150, stalled: true),
    ])
    private func detectsStall(test: HealthCase) {
        let start = ContinuousClock.now
        let health = makeHealth(now: start, losses: test.losses)
        #expect(health.isStalled(now: start + .milliseconds(test.silenceMs), rtt: test.rttMs) == test.stalled)
    }

    @Test
    func firstProbeIsImmediate() {
        let start = ContinuousClock.now
        var health = SrtlaLinkHealth(now: start)
        let probe = health.shouldProbe(now: start)
        #expect(probe)
    }

    @Test
    func probesAreRateLimited() {
        let start = ContinuousClock.now
        var health = SrtlaLinkHealth(now: start)
        _ = health.shouldProbe(now: start)
        let probe = health.shouldProbe(now: start + .milliseconds(99))
        #expect(!probe)
    }

    @Test
    func probesResumeAtDeadline() {
        let start = ContinuousClock.now
        var health = SrtlaLinkHealth(now: start)
        _ = health.shouldProbe(now: start)
        let probe = health.shouldProbe(now: start + .milliseconds(100))
        #expect(probe)
    }

    @Test
    func confirmationClearsLosses() {
        let start = ContinuousClock.now
        var health = makeHealth(now: start, losses: 12)
        health.confirm(now: start + .seconds(1))
        #expect(!health.isStalled(now: start + .seconds(2), rtt: 20))
    }
}
