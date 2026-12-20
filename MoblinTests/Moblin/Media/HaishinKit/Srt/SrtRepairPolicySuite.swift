@testable import Moblin
import Testing

private struct RepairCase: CustomTestStringConvertible {
    let testDescription: String
    let age: Int64
    let sinceRetry: Int64?
    let rtt: UInt32
    let expected: Bool
}

private struct CongestionAwareRepairCase: CustomTestStringConvertible {
    let testDescription: String
    var age: Int64 = 160000
    var sinceRetry: Int64? = 160000
    var rtt: UInt32 = 20000
    var signals = SrtRepairSignals(rttFloorUs: 20000)
    let expected: SrtRepairDecision
}

struct SrtRepairPolicySuite {
    @Test(arguments: [
        RepairCase(testDescription: "routine reorder", age: 159999, sinceRetry: nil, rtt: 20000, expected: false),
        RepairCase(testDescription: "lost NAK", age: 160000, sinceRetry: nil, rtt: 20000, expected: true),
        RepairCase(testDescription: "slow ACK", age: 200000, sinceRetry: nil, rtt: 90000, expected: false),
        RepairCase(testDescription: "retry in flight", age: 300000, sinceRetry: 99999, rtt: 50000, expected: false),
        RepairCase(testDescription: "lost retry", age: 300000, sinceRetry: 100000, rtt: 50000, expected: true),
        RepairCase(testDescription: "deadline", age: 975000, sinceRetry: 150000, rtt: 50000, expected: false),
    ])
    private func repair(test: RepairCase) {
        let policy = SrtRepairPolicy(latencyMs: 1000)
        #expect(policy.shouldRepair(ageUs: test.age, sinceRetryUs: test.sinceRetry, rttUs: test.rtt) == test.expected)
    }

    @Test(arguments: [
        CongestionAwareRepairCase(testDescription: "lost NAK on clean link", sinceRetry: nil, expected: .repair),
        CongestionAwareRepairCase(testDescription: "routine reorder", age: 159999, sinceRetry: nil, expected: .wait),
        CongestionAwareRepairCase(testDescription: "unknown RTT floor",
                                  age: 200000,
                                  rtt: 60001,
                                  signals: SrtRepairSignals(),
                                  expected: .repair),
        CongestionAwareRepairCase(testDescription: "lost retry on clean link",
                                  age: 300000,
                                  sinceRetry: 80000,
                                  signals: SrtRepairSignals(probes: 1,
                                                           sinceProbeUs: 80000,
                                                           rttFloorUs: 20000),
                                  expected: .repair),
        CongestionAwareRepairCase(testDescription: "probe budget spent",
                                  age: 300000,
                                  sinceRetry: 80000,
                                  signals: SrtRepairSignals(probes: 2,
                                                           sinceProbeUs: 80000,
                                                           rttFloorUs: 20000),
                                  expected: .suppress),
        CongestionAwareRepairCase(testDescription: "probe budget spent past deadline",
                                  age: 990000,
                                  sinceRetry: 80000,
                                  signals: SrtRepairSignals(probes: 2, rttFloorUs: 20000),
                                  expected: .wait),
        CongestionAwareRepairCase(testDescription: "probe paced",
                                  signals: SrtRepairSignals(sinceProbeUs: 39999, rttFloorUs: 20000),
                                  expected: .wait),
        CongestionAwareRepairCase(testDescription: "probe pacing done",
                                  signals: SrtRepairSignals(sinceProbeUs: 40000, rttFloorUs: 20000),
                                  expected: .repair),
        CongestionAwareRepairCase(testDescription: "probe pacing follows RTT",
                                  age: 200000,
                                  rtt: 50000,
                                  signals: SrtRepairSignals(sinceProbeUs: 49999, rttFloorUs: 50000),
                                  expected: .wait),
        CongestionAwareRepairCase(testDescription: "isolated NAK losses",
                                  signals: SrtRepairSignals(recentNakLosses: 7, rttFloorUs: 20000),
                                  expected: .repair),
        CongestionAwareRepairCase(testDescription: "NAK burst",
                                  signals: SrtRepairSignals(recentNakLosses: 8, rttFloorUs: 20000),
                                  expected: .suppress),
        CongestionAwareRepairCase(testDescription: "lost feedback amid reordering",
                                  sinceRetry: nil,
                                  signals: SrtRepairSignals(recentNakLosses: 10, rttFloorUs: 20000),
                                  expected: .repair),
        CongestionAwareRepairCase(testDescription: "NAK burst before due",
                                  age: 159999, sinceRetry: nil,
                                  signals: SrtRepairSignals(recentNakLosses: 100, rttFloorUs: 20000),
                                  expected: .wait),
        CongestionAwareRepairCase(testDescription: "short send queue",
                                  signals: SrtRepairSignals(queuedAgeUs: 49999, rttFloorUs: 20000),
                                  expected: .repair),
        CongestionAwareRepairCase(testDescription: "send queue backlog",
                                  signals: SrtRepairSignals(queuedAgeUs: 50000, rttFloorUs: 20000),
                                  expected: .suppress),
        CongestionAwareRepairCase(testDescription: "send queue backlog follows RTT",
                                  age: 400000, sinceRetry: nil,
                                  rtt: 120000,
                                  signals: SrtRepairSignals(queuedAgeUs: 59999, rttFloorUs: 120000),
                                  expected: .repair),
        CongestionAwareRepairCase(testDescription: "RTT near floor",
                                  age: 200000,
                                  rtt: 60000,
                                  expected: .repair),
        CongestionAwareRepairCase(testDescription: "RTT inflated by queueing",
                                  age: 200000,
                                  rtt: 60001,
                                  expected: .suppress),
        CongestionAwareRepairCase(testDescription: "deadline",
                                  age: 975000,
                                  sinceRetry: 150000,
                                  rtt: 50000,
                                  signals: SrtRepairSignals(rttFloorUs: 50000),
                                  expected: .wait),
    ])
    private func congestionAwareRepair(test: CongestionAwareRepairCase) {
        let policy = SrtCongestionAwareRepairPolicy(base: SrtRepairPolicy(latencyMs: 1000))
        #expect(policy.decide(ageUs: test.age,
                              sinceRetryUs: test.sinceRetry,
                              rttUs: test.rtt,
                              signals: test.signals) == test.expected)
    }

    @Test
    func countsSuppressedHeadOnce() {
        let monitor = SrtRepairMonitor(base: SrtRepairPolicy(latencyMs: 1000))
        let now = ContinuousClock.now
        monitor.updateNakLosses(count: 8, now: now)
        _ = monitor.request(sn: 7, now: now, ageUs: 300000, sinceRetryUs: 100000, rttUs: 20000, queuedAgeUs: nil)
        _ = monitor.request(sn: 7, now: now, ageUs: 300000, sinceRetryUs: 100000, rttUs: 20000, queuedAgeUs: nil)
        #expect(monitor.suppressed == 1)
    }

    @Test
    func resumesAfterNakBurst() {
        let monitor = SrtRepairMonitor(base: SrtRepairPolicy(latencyMs: 1000))
        let now = ContinuousClock.now
        monitor.updateNakLosses(count: 8, now: now)
        #expect(monitor.request(sn: 7, now: now + .milliseconds(210), ageUs: 400000, sinceRetryUs: 200000,
                                rttUs: 20000, queuedAgeUs: nil))
    }

    @Test
    func newHeadKeepsItsFirstProbe() {
        let monitor = SrtRepairMonitor(base: SrtRepairPolicy(latencyMs: 1000))
        let now = ContinuousClock.now
        _ = monitor.request(sn: 7, now: now, ageUs: 300000, sinceRetryUs: nil, rttUs: 20000, queuedAgeUs: nil)
        monitor.updateRttFloor(rttUs: 20000, now: now)
        #expect(monitor.request(sn: 8, now: now + .milliseconds(20), ageUs: 300000, sinceRetryUs: nil,
                                rttUs: 70000, queuedAgeUs: nil))
    }
}
