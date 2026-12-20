@testable import Harness
import Testing

struct ReintegrationSuite {
    let start = ContinuousClock.now

    func established() -> SrtlaRejoinGate {
        var gate = SrtlaRejoinGate()
        gate.recordSend(sn: 0, now: start)
        gate.recordAck(sns: [0], now: start)
        return gate
    }

    func stall(_ gate: inout SrtlaRejoinGate, at now: ContinuousClock.Instant, from sn: UInt32 = 100) {
        for offset in 0 ..< 12 {
            gate.recordSend(sn: sn + UInt32(offset), now: now)
        }
        _ = gate.isDeferred(now: now + .milliseconds(500), rtt: 50)
    }

    func probe(_ gate: inout SrtlaRejoinGate, from sn: UInt32, count: Int,
               at now: ContinuousClock.Instant) -> [UInt32]
    {
        let sns = (0 ..< count).map { sn + UInt32($0) }
        for value in sns {
            gate.recordSend(sn: value, now: now)
        }
        return sns
    }

    @Test
    func noStartupPenalty() {
        var gate = SrtlaRejoinGate()
        for sn in 0 ..< UInt32(100) {
            gate.recordSend(sn: sn, now: start)
        }
        gate.trigger(.reregistration, now: start)
        let deferred = gate.isDeferred(now: start + .seconds(2), rtt: 50)
        #expect(!deferred)
        #expect(!gate.isRecovering)
        #expect(gate.stats["activations"] == nil)
    }

    @Test
    func actualStallActivatesBoundedProbing() {
        var gate = established()
        stall(&gate, at: start)
        #expect(gate.isRecovering)
        #expect(gate.stats["stallActivations"] == 1)
        let now = start + .milliseconds(600)
        _ = probe(&gate, from: 1000, count: gate.budget, at: now)
        let deferred = gate.isDeferred(now: now, rtt: 50)
        #expect(deferred)
    }

    @Test
    func quietLinkIsNotAStall() {
        var gate = established()
        for sn in 1 ..< UInt32(5) {
            gate.recordSend(sn: sn, now: start)
        }
        let deferred = gate.isDeferred(now: start + .seconds(2), rtt: 50)
        #expect(!deferred)
        #expect(!gate.isRecovering)
    }

    @Test
    func staleAcksAreNotEvidence() {
        var gate = established()
        stall(&gate, at: start)
        gate.recordAck(sns: [100, 101], now: start + .milliseconds(600))
        #expect(gate.isRecovering)
        #expect(gate.evidence == 0)
    }

    @Test
    func freshDeliveryRampsGradually() {
        var gate = established()
        stall(&gate, at: start)
        var now = start + .milliseconds(600)
        var budgets: [Int] = []
        var sn: UInt32 = 1000
        while gate.isRecovering, budgets.count < 10 {
            budgets.append(gate.budget)
            let sns = probe(&gate, from: sn, count: gate.budget, at: now)
            sn += UInt32(sns.count)
            gate.recordAck(sns: Array(sns.prefix(10)), now: now + .milliseconds(60))
            now += .milliseconds(100)
        }
        #expect(budgets == [12, 24, 48])
        #expect(!gate.isRecovering)
        #expect(gate.stats["completions"] == 1)
    }

    @Test
    func expiredProbesRefillBudget() {
        var gate = established()
        stall(&gate, at: start)
        let now = start + .milliseconds(600)
        _ = probe(&gate, from: 1000, count: gate.budget, at: now)
        let deferred = gate.isDeferred(now: now + .milliseconds(100), rtt: 50)
        #expect(deferred)
        let afterExpiry = gate.isDeferred(now: now + .milliseconds(600), rtt: 50)
        #expect(!afterExpiry)
    }

    @Test
    func lossesFreeProbeSlots() {
        var gate = established()
        stall(&gate, at: start)
        let now = start + .milliseconds(600)
        let sns = probe(&gate, from: 1000, count: gate.budget, at: now)
        gate.recordLoss(sn: sns[0])
        let deferred = gate.isDeferred(now: now, rtt: 50)
        #expect(!deferred)
    }

    @Test
    func noPermanentSuppressionAfterEvidence() {
        var gate = established()
        stall(&gate, at: start)
        let now = start + .milliseconds(600)
        let sns = probe(&gate, from: 1000, count: 12, at: now)
        gate.recordAck(sns: Array(sns.prefix(10)), now: now)
        #expect(gate.isRecovering)
        let deferred = gate.isDeferred(now: now + .seconds(4), rtt: 50)
        #expect(!deferred)
        #expect(!gate.isRecovering)
    }

    @Test
    func reconnectReregistrationActivates() {
        var gate = established()
        gate.resetFlight()
        gate.trigger(.reregistration, now: start + .seconds(1))
        #expect(gate.isRecovering)
        #expect(gate.stats["reregistrationActivations"] == 1)
        #expect(gate.outstandingProbes == 0)
    }

    @Test
    func refreshNeedsUnacknowledgedTraffic() {
        var gate = established()
        gate.noteRefresh(now: start)
        #expect(!gate.isRecovering)
        for sn in 1 ... UInt32(12) {
            gate.recordSend(sn: sn, now: start)
        }
        gate.noteRefresh(now: start + .milliseconds(300))
        #expect(gate.isRecovering)
        gate.noteRefresh(now: start + .milliseconds(400))
        #expect(gate.stats["activations"] == 1)
    }

    @Test
    func repeatedFlapsDemandMoreEvidence() {
        var gate = established()
        var now = start
        var sn: UInt32 = 100
        for _ in 0 ..< 3 {
            stall(&gate, at: now, from: sn)
            sn += 12
            now += .milliseconds(600)
            let sns = probe(&gate, from: sn, count: 10, at: now)
            sn += 10
            gate.recordAck(sns: sns, now: now)
            now += .seconds(4)
            _ = gate.isDeferred(now: now, rtt: 50)
            #expect(!gate.isRecovering)
        }
        stall(&gate, at: now, from: sn)
        #expect(gate.flaps == 3)
        #expect(gate.budget == 12)
        #expect(gate.stats["flaps"] == 3)
    }

    @Test
    func flapsDecayAfterQuietPeriod() {
        var gate = established()
        stall(&gate, at: start)
        let sns = probe(&gate, from: 1000, count: 10, at: start + .milliseconds(600))
        gate.recordAck(sns: sns, now: start + .milliseconds(700))
        _ = gate.isDeferred(now: start + .seconds(4), rtt: 50)
        stall(&gate, at: start + .seconds(5), from: 2000)
        #expect(gate.flaps == 1)
        let more = probe(&gate, from: 3000, count: 10, at: start + .milliseconds(5600))
        gate.recordAck(sns: more, now: start + .milliseconds(5700))
        _ = gate.isDeferred(now: start + .seconds(9), rtt: 50)
        stall(&gate, at: start + .seconds(25), from: 4000)
        #expect(gate.flaps == 0)
    }
}
