@testable import Harness
import Testing

private struct Tick: Sendable {
    var delivered: Int64? = 4_000_000
    var send = 4.0
    var pending: Int64 = 80
    var rtt = 50.0
    var retransmitted: Int32 = 0
    var dropped: Int32 = 0
}

private let calm = Tick()
private let starvedQueue = Tick(delivered: 2_000_000, pending: 300)

private func calmTicks(_ count: Int, dropped: Int32 = 1) -> [Tick] {
    Array(repeating: Tick(dropped: dropped), count: count)
}

private func paced(_ history: [Tick], warm: Bool = true) -> HybridPacing {
    var pacing = HybridPacing()
    for tick in (warm ? Array(repeating: calm, count: 10) : []) + history {
        _ = pacing.update(deliveredBps: tick.delivered, sendMbps: tick.send, pendingMs: tick.pending,
                          rttMs: tick.rtt, retransmitted: tick.retransmitted, dropped: tick.dropped)
    }
    return pacing
}

struct HybridPacingCase: CustomTestStringConvertible, Sendable {
    let testDescription: String
    fileprivate let history: [Tick]
    fileprivate let last: Tick
    var warm = true
}

private let healthyCases = [
    HybridPacingCase(testDescription: "keyframe burst drains",
                     history: [Tick(send: 8, pending: 400), Tick(send: 8, pending: 300)], last: calm),
    HybridPacingCase(testDescription: "large keyframe burst for one tick",
                     history: [Tick(send: 8, pending: 700)], last: Tick(pending: 300)),
    HybridPacingCase(testDescription: "retransmit spike without queue",
                     history: [], last: Tick(retransmitted: 40)),
    HybridPacingCase(testDescription: "two starved ticks are not confirmed",
                     history: [starvedQueue], last: starvedQueue),
    HybridPacingCase(testDescription: "rtt inflation without queue",
                     history: [Tick(rtt: 300), Tick(rtt: 300)], last: Tick(rtt: 300)),
    HybridPacingCase(testDescription: "delivery lagging one rtt behind a rate rise",
                     history: Array(repeating: Tick(pending: 450, rtt: 400), count: 10)
                         + [Tick(send: 8, pending: 650, rtt: 400), Tick(send: 8, pending: 650, rtt: 400)],
                     last: Tick(send: 8, pending: 650, rtt: 400), warm: false),
]

private let congestedCases = [
    HybridPacingCase(testDescription: "new drop", history: [], last: Tick(dropped: 1)),
    HybridPacingCase(testDescription: "sustained starved queue",
                     history: [starvedQueue, starvedQueue], last: starvedQueue),
    HybridPacingCase(testDescription: "queue with inflated rtt",
                     history: [Tick(pending: 450, rtt: 250), Tick(pending: 450, rtt: 250)],
                     last: Tick(pending: 450, rtt: 250)),
    HybridPacingCase(testDescription: "queue with heavy retransmission",
                     history: [Tick(pending: 300, retransmitted: 20), Tick(pending: 300, retransmitted: 40)],
                     last: Tick(pending: 300, retransmitted: 60)),
    HybridPacingCase(testDescription: "backlog growing past budget",
                     history: [Tick(pending: 500), Tick(pending: 600)], last: Tick(pending: 700)),
]

struct HybridHoldCase: CustomTestStringConvertible, Sendable {
    let testDescription: String
    fileprivate let history: [Tick]
    let expected: Bool
}

private let holdCases = [
    HybridHoldCase(testDescription: "holds through 14 calm ticks",
                   history: [Tick(dropped: 1)] + calmTicks(13), expected: true),
    HybridHoldCase(testDescription: "releases on the 15th calm tick",
                   history: [Tick(dropped: 1)] + calmTicks(14), expected: false),
    HybridHoldCase(testDescription: "congestion during hold restarts calm count",
                   history: [Tick(dropped: 1)] + calmTicks(10) + [Tick(delivered: 2_000_000, pending: 300, dropped: 1)]
                       + calmTicks(13),
                   expected: true),
]

struct HybridPacingSuite {
    @Test(arguments: healthyCases)
    func staysFixedWithoutConfirmedCongestion(_ testCase: HybridPacingCase) {
        var pacing = paced(testCase.history, warm: testCase.warm)
        let last = testCase.last
        let active = pacing.update(deliveredBps: last.delivered, sendMbps: last.send, pendingMs: last.pending,
                               rttMs: last.rtt, retransmitted: last.retransmitted, dropped: last.dropped)
        #expect(!active)
    }

    @Test(arguments: congestedCases)
    func activatesOnConfirmedCongestion(_ testCase: HybridPacingCase) {
        var pacing = paced(testCase.history, warm: testCase.warm)
        let last = testCase.last
        let active = pacing.update(deliveredBps: last.delivered, sendMbps: last.send, pendingMs: last.pending,
                              rttMs: last.rtt, retransmitted: last.retransmitted, dropped: last.dropped)
        #expect(active)
    }

    @Test(arguments: holdCases)
    func holdsAdaptiveUntilSustainedCalm(_ testCase: HybridHoldCase) {
        var pacing = paced(testCase.history)
        #expect(pacing.update(deliveredBps: 4_000_000, sendMbps: 4, pendingMs: 80, rttMs: 50, retransmitted: 0,
                              dropped: 1) == testCase.expected)
    }

    @Test
    func firstCumulativeCountersAreABaseline() {
        var pacing = HybridPacing()
        let active = pacing.update(deliveredBps: nil, sendMbps: 4, pendingMs: 80, rttMs: 50, retransmitted: 900,
                               dropped: 7)
        #expect(!active)
    }

    @Test
    func counterResetIsNotADrop() {
        var reset = paced([Tick(retransmitted: 500, dropped: 9)], warm: false)
        let active = reset.update(deliveredBps: 4_000_000, sendMbps: 4, pendingMs: 80, rttMs: 50, retransmitted: 0,
                              dropped: 0)
        #expect(!active)
    }

    @Test
    func statsCountAdaptiveTicksAndEntries() {
        var pacing = paced([Tick(dropped: 1)] + calmTicks(15))
        let active = pacing.update(deliveredBps: 4_000_000, sendMbps: 4, pendingMs: 80, rttMs: 50, retransmitted: 0,
                              dropped: 2)
        #expect(active)
        #expect(pacing.stats == ["hybridTicks": 16, "hybridEntries": 2])
    }
}
