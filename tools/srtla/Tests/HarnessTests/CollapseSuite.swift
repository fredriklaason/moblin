@testable import Harness
import Testing

private struct Sample {
    var now: Double
    var pendingMs: Double
    var rttMs: Double
    var flight: Int32
    var naks: Int32 = 0
    var drops: Int32 = 0

    var stats: SrtPerformanceData {
        SrtPerformanceData(
            pktRetransTotal: 0,
            pktRecvNakTotal: naks,
            pktSndDropTotal: drops,
            pktFlightSize: flight,
            msRtt: rttMs,
            pktSndBuf: 0,
            mbpsSendRate: 0
        )
    }
}

private func logged(_ rows: [(Int, Double, Double, Int32)]) -> [Sample] {
    rows.map { Sample(now: Double($0.0) / 1000, pendingMs: $0.1, rttMs: $0.2, flight: $0.3) }
}

private let stressOnset = logged([
    (6300, 76, 25.019, 25), (6400, 48, 23.02, 21), (6500, 49, 21.556, 23), (6600, 79, 22.361, 36),
    (6700, 83, 25.19, 36), (6800, 45, 25.177, 23), (6900, 78, 21.78, 41), (7000, 78, 23.595, 34),
    (7100, 78, 26.288, 92), (7200, 45, 21.856, 30), (7300, 78, 21.458, 37), (7400, 76, 20.064, 35),
    (7500, 74, 24.282, 33), (7600, 79, 25.913, 46), (7700, 82, 26.712, 41), (7800, 75, 24.999, 41),
    (7900, 74, 29.552, 41), (8000, 74, 30.066, 45), (8100, 111, 27.538, 105), (8200, 175, 26.106, 123),
    (8300, 275, 33.281, 158), (8400, 375, 33.281, 205),
])

private let soakBurst = logged([
    (1000, 54, 30.99, 8), (1100, 80, 29.827, 16), (1200, 48, 27.41, 7), (1300, 52, 25.83, 8),
    (1400, 50, 25.918, 12), (1500, 54, 23.322, 10), (1600, 82, 23.429, 12), (1700, 91, 25.384, 18),
    (1800, 80, 23.873, 14), (1900, 82, 22.974, 14), (2000, 182, 22.974, 31), (2100, 282, 22.974, 76),
    (2200, 47, 23.125, 4), (2300, 48, 21.717, 12), (2400, 85, 21.083, 11), (2500, 82, 22.496, 15),
    (2600, 51, 24.252, 10), (2700, 89, 24.598, 20), (2800, 47, 25.206, 20), (2900, 78, 26.32, 18),
    (3000, 80, 23.58, 25), (3100, 83, 26.785, 65), (3200, 50, 23.476, 11), (3300, 50, 22.072, 18),
])

private let crowdBursts = logged([
    (20000, 125, 42.05, 15), (20100, 123, 44.257, 46), (20200, 123, 44.165, 12), (20300, 91, 42.67, 8),
    (20400, 90, 38.809, 7), (20500, 160, 38.809, 18), (20600, 89, 38.326, 13), (20700, 92, 41.546, 8),
    (20800, 92, 42.583, 17), (20900, 92, 41.292, 18), (21000, 96, 38.57, 16), (21101, 90, 40.129, 56),
    (21200, 129, 45.963, 35), (21300, 93, 47.292, 9), (21400, 127, 46.889, 14), (21500, 97, 46.422, 22),
    (21601, 124, 44.431, 25), (21701, 89, 48.231, 14), (21800, 85, 48.272, 24), (21900, 89, 46.124, 24),
    (22000, 158, 45.808, 41), (22100, 257, 45.73, 121), (22200, 122, 45.954, 29), (22300, 92, 46.771, 17),
    (22400, 92, 45.006, 20), (22500, 93, 46.282, 19), (22600, 89, 42.989, 27), (22700, 126, 38.014, 37),
    (22800, 123, 38.849, 44), (22900, 90, 39.572, 23), (23000, 94, 40.845, 17), (23100, 123, 37.768, 78),
])

private func simulate(
    seconds: Double,
    sendBps: (Double) -> Double,
    capacityBps: (Double) -> Double,
    keyframeBytes: Double = 0,
    baseRttMs: Double = 20,
    naksPerTick: Int32 = 0
) -> [Sample] {
    let bits = 1316.0 * 8
    var created: [Double] = []
    var ackAt: [Double] = []
    var delays: [Double] = []
    var head = 0
    var linkFree = 0.0
    var credit = 0.0
    var nextKeyframe = 1.0
    var naks: Int32 = 0
    var samples: [Sample] = []
    for ms in 1 ... Int(seconds * 1000) {
        let now = Double(ms) / 1000
        credit += sendBps(now) / 1000
        if keyframeBytes > 0, now >= nextKeyframe {
            credit += keyframeBytes * 8
            nextKeyframe += 2
        }
        while credit >= bits {
            credit -= bits
            let capacity = capacityBps(now)
            let departure = capacity > 0 ? max(now, linkFree) + bits / capacity : .infinity
            linkFree = departure
            created.append(now)
            ackAt.append(departure + baseRttMs / 1000)
            delays.append(departure - now)
        }
        while head < ackAt.count, ackAt[head] <= now {
            head += 1
        }
        guard ms % 100 == 0 else { continue }
        naks += naksPerTick
        samples.append(Sample(
            now: now,
            pendingMs: head < created.count ? (now - created[head]) * 1000 : 0,
            rttMs: baseRttMs + (head > 0 ? delays[head - 1] * 1000 : 0),
            flight: Int32(created.count - head),
            naks: naks
        ))
    }
    return samples
}

private func steady(_ count: Int) -> [Sample] {
    (1 ... count).map { Sample(now: Double($0) / 10, pendingMs: 50, rttMs: 25, flight: 20) }
}

private func overload(from: Double, sendMbps: Double, capacityMbps: Double) -> [Sample] {
    simulate(
        seconds: 12,
        sendBps: { _ in sendMbps * 1_000_000 },
        capacityBps: { $0 < from ? 6_000_000 : capacityMbps * 1_000_000 },
        keyframeBytes: 60000
    )
}

struct OverloadCase: CustomTestStringConvertible, Sendable {
    let sendMbps: Double
    let capacityMbps: Double
    let latencyMs: Double
    let deadline: Double
    var testDescription: String { "\(sendMbps) Mbps into \(capacityMbps) Mbps, \(Int(latencyMs)) ms" }
}

struct KeyframeCase: CustomTestStringConvertible, Sendable {
    let sendMbps: Double
    let capacityMbps: Double
    let keyframeBytes: Double
    var testDescription: String { "\(sendMbps) Mbps into \(capacityMbps) Mbps, \(Int(keyframeBytes)) B keyframes" }
}

struct CollapseSuite {
    @Test
    func roamingLearnsNewPathOnlyAfterSustainedHigherRtt() {
        let control = AdaptiveController(target: 4_500_000, latencyMs: 1000, mode: "roam")
        let initial = Sample(now: 0.1, pendingMs: 50, rttMs: 25, flight: 10)
        control.update(stats: initial.stats, pendingMs: initial.pendingMs, now: initial.now)
        let handoff = Sample(now: 0.2, pendingMs: 120, rttMs: 90, flight: 10)
        for tick in 2 ... 20 {
            control.update(stats: handoff.stats, pendingMs: handoff.pendingMs, now: Double(tick) / 10)
        }
        #expect(control.baseRtt == 25)
        control.update(stats: handoff.stats, pendingMs: handoff.pendingMs, now: 2.1)
        #expect(control.baseRtt == 90)
        let floor = control.bitrate
        for tick in 22 ... 32 {
            control.update(stats: handoff.stats, pendingMs: handoff.pendingMs, now: Double(tick) / 10)
        }
        #expect(control.bitrate > floor)
        control.update(stats: initial.stats, pendingMs: initial.pendingMs, now: 3.3)
        #expect(control.baseRtt == 25)
    }

    @Test
    func roamingBoundsRttAdjustmentDuringPersistentCongestion() {
        let control = AdaptiveController(target: 4_500_000, latencyMs: 1000, mode: "roam")
        let initial = Sample(now: 0.1, pendingMs: 50, rttMs: 25, flight: 10)
        control.update(stats: initial.stats, pendingMs: initial.pendingMs, now: initial.now)
        let delayed = Sample(now: 0.2, pendingMs: 500, rttMs: 320, flight: 80)
        for tick in 2 ... 30 {
            control.update(stats: delayed.stats, pendingMs: delayed.pendingMs, now: Double(tick) / 10)
        }
        #expect(control.baseRtt == 125)
        #expect(control.bitrate == 250_000)
    }

    @Test
    func recoveryNeedsThreeQuietTicksAfterADrop() {
        let control = AdaptiveController(target: 4_500_000, latencyMs: 1000, mode: "recovery")
        var sample = Sample(now: 0.1, pendingMs: 50, rttMs: 25, flight: 20)
        control.update(stats: sample.stats, pendingMs: 50, now: 0.1)
        sample.drops = 1
        control.update(stats: sample.stats, pendingMs: 50, now: 0.2)
        #expect(control.bitrate == 500_000)
        control.update(stats: sample.stats, pendingMs: 180, now: 0.6)
        control.update(stats: sample.stats, pendingMs: 50, now: 0.7)
        control.update(stats: sample.stats, pendingMs: 50, now: 0.8)
        #expect(control.bitrate == 500_000)
        control.update(stats: sample.stats, pendingMs: 50, now: 0.9)
        #expect(control.bitrate == 800_000)
        #expect(control.state == "recover")
    }

    @Test
    func recoveryRespectsCeilingAndBacksOffOnRenewedCongestion() {
        let control = AdaptiveController(target: 1_500_000, latencyMs: 1000, mode: "recovery")
        for sample in steady(15) {
            control.update(stats: sample.stats, pendingMs: sample.pendingMs, now: sample.now)
        }
        #expect(control.bitrate == 1_500_000)
        let spike = Sample(now: 1.6, pendingMs: 100, rttMs: 320, flight: 20)
        control.update(stats: spike.stats, pendingMs: spike.pendingMs, now: spike.now)
        #expect(control.bitrate == 750_000)
        #expect(control.state == "emergency")
        #expect(control.tier == .full)
    }


    @Test
    func firesOnLoggedOnsetWithoutEarlierTriggers() {
        let detector = CollapseDetector()
        let fired = stressOnset.filter {
            detector.update(stats: $0.stats, pendingMs: $0.pendingMs, now: $0.now, latencyMs: 1000)
        }
        #expect(fired.map(\.now) == [8.4])
    }

    @Test
    func ignoresLoggedBurstThatClears() {
        let detector = CollapseDetector()
        let fired = soakBurst.filter {
            detector.update(stats: $0.stats, pendingMs: $0.pendingMs, now: $0.now, latencyMs: 1000)
        }
        #expect(fired.isEmpty)
    }

    @Test
    func ignoresLoggedKeyframeSpikes() {
        let detector = CollapseDetector()
        let fired = crowdBursts.filter {
            detector.update(stats: $0.stats, pendingMs: $0.pendingMs, now: $0.now, latencyMs: 1000)
        }
        #expect(fired.isEmpty)
    }

    @Test(arguments: [
        OverloadCase(sendMbps: 4.5, capacityMbps: 3, latencyMs: 1000, deadline: 8.8),
        OverloadCase(sendMbps: 4.5, capacityMbps: 3, latencyMs: 2000, deadline: 9.0),
        OverloadCase(sendMbps: 4.5, capacityMbps: 1.5, latencyMs: 1000, deadline: 8.6),
        OverloadCase(sendMbps: 3.6, capacityMbps: 3, latencyMs: 1000, deadline: 9.5),
    ])
    func firesSoonAfterSyntheticOverload(scenario: OverloadCase) throws {
        let samples = overload(from: 8, sendMbps: scenario.sendMbps, capacityMbps: scenario.capacityMbps)
        let detector = CollapseDetector()
        let fired = samples.filter {
            detector.update(stats: $0.stats, pendingMs: $0.pendingMs, now: $0.now, latencyMs: scenario.latencyMs)
        }
        let first = try #require(fired.first)
        #expect(first.now > 8 && first.now <= scenario.deadline)
    }

    @Test
    func firesWhenEveryLinkStalls() throws {
        let samples = simulate(
            seconds: 8,
            sendBps: { _ in 3_000_000 },
            capacityBps: { $0 < 5 ? 6_000_000 : 0 }
        )
        let detector = CollapseDetector()
        let fired = samples.filter {
            detector.update(stats: $0.stats, pendingMs: $0.pendingMs, now: $0.now, latencyMs: 1000)
        }
        let first = try #require(fired.first)
        #expect(first.now > 5 && first.now <= 5.5)
    }

    @Test(arguments: [
        KeyframeCase(sendMbps: 2, capacityMbps: 3, keyframeBytes: 60000),
        KeyframeCase(sendMbps: 2.7, capacityMbps: 3, keyframeBytes: 40000),
        KeyframeCase(sendMbps: 4, capacityMbps: 6, keyframeBytes: 100_000),
        KeyframeCase(sendMbps: 0.5, capacityMbps: 1, keyframeBytes: 25000),
    ])
    func ignoresSyntheticKeyframes(scenario: KeyframeCase) {
        let samples = simulate(
            seconds: 20,
            sendBps: { _ in scenario.sendMbps * 1_000_000 },
            capacityBps: { _ in scenario.capacityMbps * 1_000_000 },
            keyframeBytes: scenario.keyframeBytes
        )
        let detector = CollapseDetector()
        let fired = samples.filter {
            detector.update(stats: $0.stats, pendingMs: $0.pendingMs, now: $0.now, latencyMs: 1000)
        }
        #expect(fired.isEmpty)
    }

    @Test
    func ignoresReorderingNaks() {
        let samples = simulate(
            seconds: 20,
            sendBps: { _ in 2_000_000 },
            capacityBps: { _ in 6_000_000 },
            keyframeBytes: 60000,
            naksPerTick: 40
        )
        let detector = CollapseDetector()
        let fired = samples.filter {
            detector.update(stats: $0.stats, pendingMs: $0.pendingMs, now: $0.now, latencyMs: 1000)
        }
        #expect(fired.isEmpty)
    }

    @Test
    func respectsCooldownDuringSustainedOverload() {
        let samples = overload(from: 4, sendMbps: 4.5, capacityMbps: 3)
        let detector = CollapseDetector()
        let fired = samples.filter {
            detector.update(stats: $0.stats, pendingMs: $0.pendingMs, now: $0.now, latencyMs: 1000)
        }
        #expect(fired.count > 1)
        #expect(zip(fired, fired.dropFirst()).allSatisfy { $1.now - $0.now >= CollapseDetector.cooldown - 1e-9 })
    }

    @Test
    func firesOnSenderDropsAboveGate() {
        let detector = CollapseDetector()
        let quiet = steady(10).filter {
            detector.update(stats: $0.stats, pendingMs: $0.pendingMs, now: $0.now, latencyMs: 1000)
        }
        let drop = Sample(now: 1.1, pendingMs: 300, rttMs: 25, flight: 20, drops: 3)
        #expect(quiet.isEmpty)
        #expect(detector.update(stats: drop.stats, pendingMs: drop.pendingMs, now: drop.now, latencyMs: 1000))
    }

    @Test
    func ignoresSenderDropsBelowGate() {
        let detector = CollapseDetector()
        _ = steady(10).filter {
            detector.update(stats: $0.stats, pendingMs: $0.pendingMs, now: $0.now, latencyMs: 1000)
        }
        let drop = Sample(now: 1.1, pendingMs: 60, rttMs: 25, flight: 20, drops: 3)
        #expect(!detector.update(stats: drop.stats, pendingMs: drop.pendingMs, now: drop.now, latencyMs: 1000))
    }

    @Test
    func ignoresStallAcrossTimerGap() {
        let detector = CollapseDetector()
        _ = steady(10).filter {
            detector.update(stats: $0.stats, pendingMs: $0.pendingMs, now: $0.now, latencyMs: 1000)
        }
        let late = Sample(now: 2.0, pendingMs: 350, rttMs: 25, flight: 20)
        #expect(!detector.update(stats: late.stats, pendingMs: late.pendingMs, now: late.now, latencyMs: 1000))
    }
}
