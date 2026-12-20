@testable import Harness
import Testing

private func feedback(delivered: Int64?, pending: Int64 = 55) -> ReboundSample {
    ReboundSample(rttMs: 50, pendingMs: pending, retransmitted: 0, dropped: 0, sendMbps: 2,
                  transportBps: 2_000_000, deliveredBps: delivered)
}

struct RestorePeakSuite {
    @Test(arguments: [true, false])
    func previousLimitRequired(limited: Bool) {
        let controller = ReboundController(target: 8_000_000, latencyMs: 2000, start: 8_000_000, surge: true)
        if limited {
            controller.recordEmergencyLimit()
        }
        let samples = [feedback(delivered: 0, pending: 1800)] + Array(repeating: feedback(delivered: 4_000_000), count: 10)
        let rates = samples.map { controller.update($0) }
        #expect(rates.allSatisfy { $0 <= 8_000_000 })
        #expect((controller.restoreSteps > 0) == limited)
    }

    @Test
    func stalePeakExpiresWhileWaitingForRtt() {
        let controller = ReboundController(target: 8_000_000, latencyMs: 2000, start: 8_000_000, surge: true)
        controller.recordEmergencyLimit()
        var waiting = feedback(delivered: nil)
        waiting.rttMs = 0
        let samples = Array(repeating: waiting, count: 51) + [feedback(delivered: 0, pending: 1800)]
            + Array(repeating: feedback(delivered: 4_000_000), count: 10)
        let rates = samples.map { controller.update($0) }
        #expect(rates.last == 4_000_000)
        #expect(controller.restoreSteps == 0)
    }

    @Test(arguments: [nil, 0, 100_000] as [Int64?])
    func noProbeWithPoorDelivery(delivered: Int64?) {
        let controller = ReboundController(target: 8_000_000, latencyMs: 2000, start: 8_000_000, surge: true)
        controller.recordEmergencyLimit()
        let samples = [feedback(delivered: 0, pending: 1800)] + Array(repeating: feedback(delivered: delivered), count: 12)
        let rates = samples.map { controller.update($0) }
        #expect(rates.last == 4_000_000)
        #expect(controller.restoreSteps == 0)
    }
}
