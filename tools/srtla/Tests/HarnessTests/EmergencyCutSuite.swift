@testable import Harness
import Testing

private struct Tick {
    var requested: Int64 = 8_000_000
    var delivered: Int64?
    var sendMbps: Double
    var pendingMs: Int64
    var rttMs: Double
    var inFlight: Int32
}

private func logged(_ rows: [(Int64, Int, Double, Int32)]) -> [Tick] {
    rows.map { Tick(sendMbps: Double($0.1) / 1000, pendingMs: $0.0, rttMs: $0.2, inFlight: $0.3) }
}

private let wifiLoss = logged([
    (223, 884, 157.881, 24), (390, 859, 177.701, 36), (590, 859, 177.701, 55), (254, 869, 185.06, 22),
    (284, 800, 177.967, 19), (251, 707, 174.672, 9), (184, 627, 179.747, 12), (384, 563, 175.942, 24),
    (584, 563, 175.942, 39), (784, 563, 175.942, 53), (984, 563, 175.942, 64), (1184, 563, 175.942, 76),
    (1185, 603, 208.725, 75), (1152, 562, 208.725, 72), (1186, 579, 225.559, 67), (918, 556, 248.855, 48),
    (1118, 556, 248.855, 57), (1185, 520, 241.481, 60), (1023, 562, 238.748, 49), (1222, 562, 238.748, 60),
    (1193, 565, 267.91, 62), (1021, 565, 267.91, 55), (1221, 565, 267.91, 66), (1252, 556, 284.069, 73),
    (1157, 578, 284.069, 65), (1221, 643, 274.924, 69), (956, 607, 265.606, 55), (1156, 607, 265.606, 67),
    (1152, 629, 244.233, 67), (991, 590, 238.557, 55), (1119, 590, 249.264, 62), (1185, 561, 253.603, 66),
    (1018, 559, 257.656, 57), (1085, 571, 246.661, 63), (186, 529, 252.423, 10), (218, 529, 243.395, 13),
    (318, 493, 232.843, 17), (255, 474, 228.325, 13), (319, 469, 235.338, 17), (185, 454, 215.814, 11),
    (185, 444, 201.428, 10), (253, 453, 180.517, 14), (253, 480, 175.612, 18), (218, 542, 167.789, 13),
    (256, 592, 164.89, 25), (186, 793, 174.819, 24), (251, 819, 169.026, 26),
])

private let highRttClean = logged([
    (325, 305, 211.092, 31), (427, 489, 194.117, 44), (226, 655, 188.315, 24), (392, 788, 193.06, 40),
    (357, 871, 192.04, 42), (292, 871, 192.047, 28), (291, 939, 212.195, 31), (292, 953, 227.207, 26),
    (393, 979, 225.856, 33), (391, 836, 221.777, 30), (225, 762, 242.197, 12), (393, 562, 231.171, 22),
    (392, 551, 231.171, 22), (258, 516, 246.997, 14), (260, 501, 252.998, 14), (228, 479, 256.84, 13),
    (361, 489, 248.739, 20), (260, 482, 229.798, 14), (226, 469, 213.681, 12), (259, 469, 206.217, 15),
    (328, 506, 194.558, 21), (325, 528, 194.558, 27), (292, 660, 201.094, 29), (324, 743, 201.218, 29),
    (358, 795, 208.909, 34), (358, 841, 241.304, 35), (328, 1013, 241.304, 39), (392, 1000, 225.308, 42),
    (394, 978, 220.006, 39), (223, 975, 234.245, 20), (324, 975, 230.492, 28), (260, 917, 202.694, 24),
    (225, 886, 199.383, 20), (401, 841, 205.218, 34), (327, 818, 236.231, 35), (389, 930, 242.124, 44),
    (393, 1153, 237.984, 50), (224, 1103, 217.23, 23), (357, 1060, 217.23, 38), (226, 1017, 212.748, 23),
    (297, 950, 216.939, 27), (258, 958, 213.37, 22), (327, 959, 228.743, 31), (260, 936, 245.54, 25),
    (263, 942, 246.491, 25), (390, 1078, 219.95, 47), (259, 979, 222.335, 21), (293, 976, 217.286, 26),
    (265, 966, 220.264, 25), (393, 945, 220.264, 39), (331, 945, 218.406, 32), (325, 961, 233.048, 32),
    (397, 922, 188.216, 34), (292, 898, 194.698, 28), (297, 944, 194.698, 25), (332, 921, 211.319, 32),
    (260, 893, 212.317, 25), (426, 857, 212.317, 50), (240, 695, 226.738, 38), (184, 584, 217.314, 29),
    (272, 509, 195.108, 41), (335, 445, 194.941, 48), (268, 445, 217.737, 40),
])

private func clean(_ count: Int) -> [Tick] {
    (0 ..< count).map {
        Tick(delivered: 7_800_000, sendMbps: 8, pendingMs: 90 + Int64($0 % 2) * 10, rttMs: 60 + Double($0 % 2) * 2,
             inFlight: 40)
    }
}

private func stalled(_ count: Int, delivered: Int64) -> [Tick] {
    (0 ..< count).map {
        Tick(delivered: delivered, sendMbps: 8, pendingMs: 90 + 200 * Int64($0 + 1), rttMs: 62,
             inFlight: 40 + 30 * Int32($0))
    }
}

private func recovered(_ count: Int) -> [Tick] {
    (0 ..< count).map {
        Tick(delivered: 7_500_000, sendMbps: 8, pendingMs: 100, rttMs: 70 + Double($0 % 2) * 2, inFlight: 40)
    }
}

private let keyframe = [
    Tick(delivered: 5_000_000, sendMbps: 8, pendingMs: 260, rttMs: 75, inFlight: 160),
    Tick(delivered: 7_800_000, sendMbps: 8, pendingMs: 95, rttMs: 64, inFlight: 40),
]

private let overload = [
    Tick(delivered: 4_000_000, sendMbps: 8, pendingMs: 170, rttMs: 100, inFlight: 80),
    Tick(delivered: 4_000_000, sendMbps: 8, pendingMs: 240, rttMs: 150, inFlight: 120),
]

struct WifiLossCase: CustomTestStringConvertible, Sendable {
    let requested: Int64
    let cutIndex: Int?
    var testDescription: String { "\(requested / 1000) kbps requested" }
}

struct EmergencyCutSuite {
    @Test(arguments: [
        WifiLossCase(requested: 8_000_000, cutIndex: 9),
        WifiLossCase(requested: 1_500_000, cutIndex: nil),
    ])
    func cutsLoggedLinkLossWithinTwoStaleTicksOnlyAboveTheCeiling(scenario: WifiLossCase) {
        var cut = EmergencyCut()
        let output = wifiLoss.map {
            cut.update(requestedBps: scenario.requested, deliveredBps: nil, sendMbps: $0.sendMbps,
                       pendingMs: $0.pendingMs, rttMs: $0.rttMs, retransmitted: 0, dropped: 0, inFlight: $0.inFlight)
        }
        #expect(output.firstIndex(where: { $0 < scenario.requested }) == scenario.cutIndex)
        #expect(cut.stats["cuts"] == (scenario.cutIndex == nil ? 0 : 1))
    }

    @Test
    func releasesLoggedLinkLossWithinTwoSecondsOfRecovery() {
        var cut = EmergencyCut()
        let output = wifiLoss.map {
            cut.update(requestedBps: $0.requested, deliveredBps: nil, sendMbps: $0.sendMbps, pendingMs: $0.pendingMs,
                       rttMs: $0.rttMs, retransmitted: 0, dropped: 0, inFlight: $0.inFlight)
        }
        #expect(output[9 ..< 34].allSatisfy { $0 == 2_000_000 })
        #expect(output[34 ..< 40].allSatisfy { $0 > 2_000_000 && $0 < 8_000_000 })
        #expect(output[40...].allSatisfy { $0 == 8_000_000 })
        #expect(cut.stats["releases"] == 1)
        #expect(cut.stats["limitedTicks"] == 31)
    }

    @Test
    func leavesLoggedHighRttCleanTrafficAlone() {
        var cut = EmergencyCut()
        let output = highRttClean.map {
            cut.update(requestedBps: $0.requested, deliveredBps: nil, sendMbps: $0.sendMbps, pendingMs: $0.pendingMs,
                       rttMs: $0.rttMs, retransmitted: 0, dropped: 0, inFlight: $0.inFlight)
        }
        #expect(output.allSatisfy { $0 == 8_000_000 })
        #expect(cut.stats["detections"] == 0)
    }

    @Test
    func holdsTwoMegabitsThroughATotalOutageAndReleasesAfterRecovery() {
        var cut = EmergencyCut()
        let output = (clean(10) + stalled(10, delivered: 0) + recovered(15)).map {
            cut.update(requestedBps: $0.requested, deliveredBps: $0.delivered, sendMbps: $0.sendMbps,
                       pendingMs: $0.pendingMs, rttMs: $0.rttMs, retransmitted: 0, dropped: 0, inFlight: $0.inFlight)
        }
        #expect(output[..<11].allSatisfy { $0 == 8_000_000 })
        #expect(output[11 ..< 24].allSatisfy { $0 == 2_000_000 })
        #expect(Array(output[24 ..< 30]) == [2_500_000, 3_125_000, 3_906_250, 4_882_812, 6_103_515, 7_629_393])
        #expect(output[30...].allSatisfy { $0 == 8_000_000 })
        #expect(cut.stats["cuts"] == 1)
        #expect(cut.stats["limitedTicks"] == 19)
    }

    @Test
    func cutsBelowTwoMegabitsWhenSurvivingLinksDeliverLess() {
        var cut = EmergencyCut()
        let output = (clean(10) + stalled(4, delivered: 1_000_000)).map {
            cut.update(requestedBps: $0.requested, deliveredBps: $0.delivered, sendMbps: $0.sendMbps,
                       pendingMs: $0.pendingMs, rttMs: $0.rttMs, retransmitted: 0, dropped: 0, inFlight: $0.inFlight)
        }
        #expect(Array(output.suffix(4)) == [8_000_000, 800_000, 800_000, 800_000])
        #expect(cut.stats["deepCuts"] == 1)
    }

    @Test
    func ignoresAnIsolatedKeyframeSpike() {
        var cut = EmergencyCut()
        let output = (clean(10) + keyframe + clean(5)).map {
            cut.update(requestedBps: $0.requested, deliveredBps: $0.delivered, sendMbps: $0.sendMbps,
                       pendingMs: $0.pendingMs, rttMs: $0.rttMs, retransmitted: 0, dropped: 0, inFlight: $0.inFlight)
        }
        #expect(output.allSatisfy { $0 == 8_000_000 })
        #expect(cut.stats["cuts"] == 0)
    }

    @Test
    func toleratesShortfallUntilTheQueueIsOverdue() {
        var cut = EmergencyCut()
        let output = (clean(10) + overload).map {
            cut.update(requestedBps: $0.requested, deliveredBps: $0.delivered, sendMbps: $0.sendMbps,
                       pendingMs: $0.pendingMs, rttMs: $0.rttMs, retransmitted: 0, dropped: 0, inFlight: $0.inFlight)
        }
        #expect(output.allSatisfy { $0 == 8_000_000 })
    }

    @Test
    func passesRequestsThroughBeforeRttIsKnown() {
        var cut = EmergencyCut()
        #expect(cut.update(requestedBps: 8_000_000, deliveredBps: nil, sendMbps: 0, pendingMs: 0, rttMs: 0,
                           retransmitted: 0, dropped: 0, inFlight: 0) == 8_000_000)
        #expect(cut.stats["limitedTicks"] == 0)
    }
}
