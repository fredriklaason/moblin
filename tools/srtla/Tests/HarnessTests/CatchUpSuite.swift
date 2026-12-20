@testable import Harness
import Testing

struct CatchUpSuite {
    private let congestion = ReboundSample(rttMs: 50, pendingMs: 350, retransmitted: 0,
                                            dropped: 0, sendMbps: 3, transportBps: 1_000_000)

    private func recovering() -> ReboundController {
        let control = ReboundController(target: 4_500_000, latencyMs: 1000, start: 3_000_000, catchUp: true)
        control.update(congestion)
        var clear = congestion
        clear.pendingMs = 50
        for _ in 0 ..< 6 {
            control.update(clear)
        }
        return control
    }

    @Test
    func bypassesLaggingRateOnlyUpToPreviousCeiling() {
        let control = recovering()
        #expect(control.catchUpSteps == 0)
        var clear = congestion
        clear.pendingMs = 50
        #expect(control.update(clear) == 3_000_000)
        #expect(control.catchUpSteps == 1)
    }

    @Test
    func avoidsJumpWhenSendRateIsLow() {
        let control = recovering()
        var weak = congestion
        weak.pendingMs = 50
        weak.sendMbps = 1
        #expect(control.update(weak) == 2_550_000)
        #expect(control.catchUpSteps == 0)
    }
}
