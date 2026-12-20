@testable import Harness
import Testing

private let collapse = ReboundSample(rttMs: 50, pendingMs: 1800, retransmitted: 0, dropped: 0, sendMbps: 2,
                                     transportBps: 2_000_000, deliveredBps: 0)

private let congestion = ReboundSample(rttMs: 50, pendingMs: 700, retransmitted: 0, dropped: 0, sendMbps: 6,
                                       transportBps: 6_000_000, deliveredBps: 6_000_000)

private func healthy(_ rate: Int64, delivered: Int64? = nil) -> ReboundSample {
    ReboundSample(rttMs: 50, pendingMs: 55, retransmitted: 0, dropped: 0, sendMbps: Double(rate) / 1e6,
                  transportBps: rate, deliveredBps: delivered ?? rate)
}

private func limitedController(target: UInt32 = 10_000_000, probe: Bool = true,
                               limited: Bool = true) -> ReboundController
{
    let controller = ReboundController(target: target, latencyMs: 2000, start: 4_000_000, surge: true,
                                       capacityProbe: probe)
    if limited {
        controller.recordEmergencyLimit()
    }
    controller.update(collapse)
    return controller
}

struct CapacityProbeSuite {
    @Test(arguments: [true, false])
    func probesOnlyWhenEnabled(enabled: Bool) {
        let controller = limitedController(probe: enabled)
        let rates = (0 ..< 8).map { _ in controller.update(healthy(controller.bitrate)) }
        #expect((controller.probeSteps > 0) == enabled)
        #expect(rates.allSatisfy { $0 <= 10_000_000 })
    }

    @Test
    func requiresEmergencyLimit() {
        let controller = limitedController(limited: false)
        _ = (0 ..< 12).map { _ in controller.update(healthy(controller.bitrate)) }
        #expect(controller.probeSteps == 0)
    }

    @Test
    func requiresDelivery() {
        let controller = limitedController()
        _ = (0 ..< 12).map { _ in controller.update(healthy(controller.bitrate, delivered: controller.bitrate / 2)) }
        #expect(controller.probeSteps == 0)
    }

    @Test(arguments: [4_500_000, 6_000_000] as [UInt32])
    func staysWithinTarget(target: UInt32) {
        let controller = limitedController(target: target)
        let rates = (0 ..< 20).map { _ in controller.update(healthy(controller.bitrate)) }
        #expect(rates.allSatisfy { $0 <= Int64(target) })
    }

    @Test
    func backsOffBelowOrdinaryCut() {
        let controller = limitedController()
        _ = (0 ..< 8).map { _ in controller.update(healthy(controller.bitrate)) }
        #expect(controller.probeSteps == 1)
        let probed = controller.bitrate
        #expect(controller.update(congestion) < probed * 85 / 100)
        #expect(controller.probeBackoffs == 1)
    }
}
