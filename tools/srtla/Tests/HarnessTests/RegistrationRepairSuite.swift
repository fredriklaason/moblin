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
