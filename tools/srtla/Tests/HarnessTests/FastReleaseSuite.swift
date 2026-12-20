@testable import Harness
import Testing

private struct Sample {
    var requested: Int64 = 8_000_000
    var delivered: Int64?
    var sendMbps: Double = 8
    var pendingMs: Int64
    var rttMs: Double
    var inFlight: Int32
}

private func steady(_ count: Int) -> [Sample] {
    (0 ..< count).map {
        Sample(delivered: 7_800_000, pendingMs: 90 + Int64($0 % 2) * 10, rttMs: 60 + Double($0 % 2) * 2, inFlight: 40)
    }
}

private func stall(_ count: Int, delivered: Int64) -> [Sample] {
    (0 ..< count).map {
        Sample(delivered: delivered, pendingMs: 90 + 200 * Int64($0 + 1), rttMs: 62, inFlight: 40 + 30 * Int32($0))
    }
}

private func recovery(_ count: Int, delivered: Int64 = 7_500_000, rttMs: Double = 70) -> [Sample] {
    (0 ..< count).map {
        Sample(delivered: delivered, pendingMs: 100, rttMs: rttMs + Double($0 % 2) * 2, inFlight: 40)
    }
}

private let classicRamp: [Int64] = [2_500_000, 3_125_000, 3_906_250, 4_882_812, 6_103_515, 7_629_393]

struct BlockedRecoveryCase: CustomTestStringConvertible, Sendable {
    let name: String
    let delivered: Int64
    let rttMs: Double
    var testDescription: String { name }
}

struct FastReleaseSuite {
    @Test
    func restoresEightMegabitsWithinOneSecondOfAStableRecovery() {
        var cut = EmergencyCut(fastRelease: true)
        let samples = steady(10) + stall(10, delivered: 0) + recovery(15)
        let output = samples.map {
            cut.update(requestedBps: $0.requested, deliveredBps: $0.delivered, sendMbps: $0.sendMbps,
                       pendingMs: $0.pendingMs, rttMs: $0.rttMs, retransmitted: 0, dropped: 0, inFlight: $0.inFlight)
        }
        #expect(output[..<11].allSatisfy { $0 == 8_000_000 })
        #expect(output[11 ..< 22].allSatisfy { $0 == 2_000_000 })
        #expect(output[22 ..< 24].allSatisfy { $0 == 4_000_000 })
        #expect(output[24...].allSatisfy { $0 == 8_000_000 })
        #expect(cut.stats["fastSteps"] == 2)
        #expect(cut.stats["releases"] == 1)
        #expect(cut.stats["cuts"] == 1)
    }

    @Test
    func stepsUpFromADeepCutOneStableStepAtATime() {
        var cut = EmergencyCut(fastRelease: true)
        let samples = steady(10) + stall(4, delivered: 1_000_000) + recovery(12)
        let output = samples.map {
            cut.update(requestedBps: $0.requested, deliveredBps: $0.delivered, sendMbps: $0.sendMbps,
                       pendingMs: $0.pendingMs, rttMs: $0.rttMs, retransmitted: 0, dropped: 0, inFlight: $0.inFlight)
        }
        #expect(output[11 ..< 16].allSatisfy { $0 == 800_000 })
        #expect(Array(output[16 ..< 22]) == [1_800_000, 1_800_000, 3_600_000, 3_600_000, 7_200_000, 7_200_000])
        #expect(output[22...].allSatisfy { $0 == 8_000_000 })
        #expect(cut.stats["fastSteps"] == 4)
    }

    @Test
    func keepsTheClassicRampWhenDisabled() {
        var cut = EmergencyCut(fastRelease: false)
        let samples = steady(10) + stall(10, delivered: 0) + recovery(15)
        let output = samples.map {
            cut.update(requestedBps: $0.requested, deliveredBps: $0.delivered, sendMbps: $0.sendMbps,
                       pendingMs: $0.pendingMs, rttMs: $0.rttMs, retransmitted: 0, dropped: 0, inFlight: $0.inFlight)
        }
        #expect(output[11 ..< 24].allSatisfy { $0 == 2_000_000 })
        #expect(Array(output[24 ..< 30]) == classicRamp)
        #expect(output[30...].allSatisfy { $0 == 8_000_000 })
        #expect(cut.stats["fastSteps"] == 0)
    }

    @Test(arguments: [
        BlockedRecoveryCase(name: "delivery lags sending", delivered: 6_000_000, rttMs: 70),
        BlockedRecoveryCase(name: "rtt stays elevated", delivered: 7_500_000, rttMs: 200),
    ])
    func fallsBackToTheClassicRampWithoutEvidenceOfAStablePath(scenario: BlockedRecoveryCase) {
        var cut = EmergencyCut(fastRelease: true)
        let samples = steady(10) + stall(10, delivered: 0)
            + recovery(15, delivered: scenario.delivered, rttMs: scenario.rttMs)
        let output = samples.map {
            cut.update(requestedBps: $0.requested, deliveredBps: $0.delivered, sendMbps: $0.sendMbps,
                       pendingMs: $0.pendingMs, rttMs: $0.rttMs, retransmitted: 0, dropped: 0, inFlight: $0.inFlight)
        }
        #expect(Array(output[24 ..< 30]) == classicRamp)
        #expect(cut.stats["fastSteps"] == 0)
    }

    @Test
    func disablesFastReleaseAfterAStallFollowsAFastStep() {
        var cut = EmergencyCut(fastRelease: true)
        let samples = steady(10) + stall(10, delivered: 0) + recovery(4) + stall(10, delivered: 0)
            + recovery(15)
        let output = samples.map {
            cut.update(requestedBps: $0.requested, deliveredBps: $0.delivered, sendMbps: $0.sendMbps,
                       pendingMs: $0.pendingMs, rttMs: $0.rttMs, retransmitted: 0, dropped: 0, inFlight: $0.inFlight)
        }
        #expect(output[22 ..< 25].allSatisfy { $0 == 4_000_000 })
        #expect(output[25 ..< 38].allSatisfy { $0 == 2_000_000 })
        #expect(Array(output[38 ..< 44]) == classicRamp)
        #expect(output[44...].allSatisfy { $0 == 8_000_000 })
        #expect(cut.stats["fastSteps"] == 1)
        #expect(cut.stats["fastRecuts"] == 1)
        #expect(cut.stats["cuts"] == 2)
    }
}
