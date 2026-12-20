@testable import Harness
import Testing

private func stats(rtt: Double = 25, drops: Int32 = 0) -> SrtPerformanceData {
    var sample = SrtPerformanceData.zero
    sample.msRtt = rtt
    sample.pktSndDropTotal = drops
    return sample
}

struct AdaptiveSuite {
    @Test
    func waitsForRttBeforeGrowing() {
        let controller = AdaptiveController(target: 4_500_000, latencyMs: 1000)
        controller.update(stats: .zero, pendingMs: 0, now: 1)
        #expect(controller.bitrate == 1_000_000)
    }

    @Test
    func respectsCeiling() {
        let controller = AdaptiveController(target: 1_100_000, latencyMs: 1000)
        controller.update(stats: stats(), pendingMs: 40, now: 1)
        #expect(controller.bitrate == 1_100_000)
    }

    @Test
    func toleratesShortBurst() {
        let controller = AdaptiveController(target: 4_500_000, latencyMs: 1000)
        controller.update(stats: stats(), pendingMs: 450, now: 0.1)
        controller.update(stats: stats(), pendingMs: 40, now: 0.2)
        #expect(controller.bitrate == 1_000_000)
    }

    @Test
    func persistentBacklogCutsEvenWithoutRttChange() {
        let controller = AdaptiveController(target: 4_500_000, latencyMs: 1000)
        controller.update(stats: stats(), pendingMs: 450, now: 0.1)
        controller.update(stats: stats(), pendingMs: 450, now: 0.2)
        #expect(controller.bitrate == 500_000)
    }

    @Test
    func emergencyOverridesRecentGradualCut() {
        let controller = AdaptiveController(target: 4_500_000, latencyMs: 1000)
        controller.update(stats: stats(), pendingMs: 530, now: 0.1)
        controller.update(stats: stats(), pendingMs: 630, now: 0.2)
        #expect(controller.bitrate == 375_000)
    }

    @Test(arguments: [(Int32(250), Int64(375_000)), (1000, 1_000_000)])
    func latencyBudgetMatters(latency: Int32, expected: Int64) {
        let controller = AdaptiveController(target: 4_500_000, latencyMs: latency)
        controller.update(stats: stats(), pendingMs: 150, now: 0.1)
        controller.update(stats: stats(), pendingMs: 150, now: 0.2)
        #expect(controller.bitrate == expected)
    }

    @Test
    func resumesGrowthAfterDrop() {
        let controller = AdaptiveController(target: 4_500_000, latencyMs: 1000)
        controller.update(stats: stats(drops: 1), pendingMs: 25, now: 0.1)
        controller.update(stats: stats(drops: 1), pendingMs: 25, now: 1)
        controller.update(stats: stats(drops: 1), pendingMs: 25, now: 1.4)
        #expect(controller.bitrate == 620_000)
    }

    @Test
    func protectsFloorDuringCongestion() {
        let controller = AdaptiveController(target: 500_000, latencyMs: 1000)
        controller.update(stats: stats(), pendingMs: 25, now: 0.1)
        controller.update(stats: stats(rtt: 320), pendingMs: 400, now: 0.2)
        controller.update(stats: stats(rtt: 320), pendingMs: 400, now: 1)
        #expect(controller.bitrate == 250_000)
    }
}
