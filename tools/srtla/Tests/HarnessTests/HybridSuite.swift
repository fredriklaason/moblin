@testable import Harness
import Testing

struct HybridSuite {
    @Test
    func hybridLimitsRecoveryAndWaitsAfterAStall() {
        let control = HybridController(target: 4_500_000, latencyMs: 1000)
        var stats = SrtPerformanceData.zero
        stats.msRtt = 30
        let first = control.update(stats: stats, pendingMs: 50, now: 0.1, fight: 1_000_000, roam: 4_000_000)
        #expect(first == 1_000_000)
        let rise = control.update(stats: stats, pendingMs: 50, now: 0.4, fight: 1_000_000, roam: 4_000_000)
        #expect(rise == 1_300_000)
        let cut = control.update(stats: stats, pendingMs: 400, now: 0.5, fight: 1_000_000, roam: 4_000_000)
        #expect(cut == 650_000)
        let wait = control.update(stats: stats, pendingMs: 50, now: 0.8, fight: 1_000_000, roam: 4_000_000)
        #expect(wait == cut)
    }

    @Test
    func blendOnlyAddsHeadroomOnCleanFeedback() {
        var stats = SrtPerformanceData.zero
        stats.msRtt = 25
        let control = BlendController(target: 4_500_000, latencyMs: 1000)
        var rate: Int64 = 0
        for tick in 1 ... 15 {
            rate = control.update(stats: stats, pendingMs: 60, now: Double(tick) / 10,
                                  fight: 1_000_000, roam: 4_500_000)
            if tick < 4 { #expect(rate == 1_000_000) }
        }
        #expect(rate == 1_500_000)
        let stalled = control.update(stats: stats, pendingMs: 400, now: 1.6, fight: 900_000, roam: 4_500_000)
        #expect(stalled == 900_000)
    }

    @Test
    func blendRemovesBonusAfterTimerGap() {
        let control = BlendController(target: 1_200_000, latencyMs: 1000)
        var stats = SrtPerformanceData.zero
        stats.msRtt = 30
        var rate: Int64 = 0
        for tick in 1 ... 15 {
            rate = control.update(stats: stats, pendingMs: 60, now: Double(tick) / 10,
                                  fight: 1_100_000, roam: 1_200_000)
        }
        #expect(rate == 1_200_000)
        let after = control.update(stats: stats, pendingMs: 60, now: 2.5, fight: 800_000, roam: 1_200_000)
        #expect(after == 800_000)
    }

    @Test
    func burstyFeedbackKeepsBothPoliciesWithinTheEncoderBudget() {
        for target: UInt32 in [500_000, 4_500_000, 15_000_000] {
            let hybrid = HybridController(target: target, latencyMs: 1000)
            let blend = BlendController(target: target, latencyMs: 1000)
            var stats = SrtPerformanceData.zero
            for tick in 1 ... 1500 {
                let t = Double(tick) / 10
                stats.msRtt = Double(tick * 373 % 450)
                stats.pktSndDropTotal = Int32(tick / 13)
                let age = Double(tick * 101 % 1200)
                let fight = max(50_000, Int64(tick * 99991) % Int64(target))
                let roam = max(250_000, Int64(tick * 217063) % Int64(target))
                let a = hybrid.update(stats: stats, pendingMs: age, now: t, fight: fight, roam: roam)
                let b = blend.update(stats: stats, pendingMs: age, now: t, fight: fight, roam: roam)
                #expect(a >= 50_000 && a <= target)
                #expect(b >= fight && b <= target)
            }
        }
    }
}
