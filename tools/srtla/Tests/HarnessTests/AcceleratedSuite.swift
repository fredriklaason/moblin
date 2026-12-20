@testable import Harness
import Testing

private func sample(rtt: Double = 250, buffer: Int32 = 0, dropped: Int32 = 0, sendMbps: Double = 1) -> ReboundSample {
    ReboundSample(rttMs: rtt, pendingMs: Int64(rtt) + Int64(buffer), retransmitted: 0, dropped: dropped,
                  sendMbps: sendMbps, transportBps: nil)
}

private let collapse = [sample()] + (0 ..< 9).map { _ in sample(buffer: 900) }

private func controller(collapsed: Bool = true, accelerated: Bool = true) -> ReboundController {
    let controller = ReboundController(target: 4_500_000, latencyMs: 1000, start: collapsed ? 3_000_000 : 1_000_000,
                                       accelerated: accelerated)
    if collapsed {
        for item in collapse {
            controller.update(item)
        }
    }
    return controller
}

private func delivering(_ controller: ReboundController, ratio: Double = 1, buffer: Int32 = 0) -> ReboundSample {
    sample(buffer: buffer, sendMbps: Double(controller.bitrate) * ratio / 1e6)
}

private func feed(_ controller: ReboundController, ticks: Int, ratio: Double = 1, buffer: Int32 = 0) {
    for _ in 0 ..< ticks {
        controller.update(delivering(controller, ratio: ratio, buffer: buffer))
    }
}

private func activated() -> ReboundController {
    let controller = controller()
    feed(controller, ticks: 5)
    return controller
}

struct AcceleratedGateCase: CustomTestStringConvertible, Sendable {
    let testDescription: String
    let prepare: @Sendable (ReboundController) -> Void
    var collapsed = true
    var ratio = 1.0
}

struct AcceleratedSuite {
    @Test
    func activatesAfterSustainedEvidence() {
        let controller = controller()
        feed(controller, ticks: 4)
        controller.update(delivering(controller))
        #expect(controller.state == "accelerate")
        #expect(controller.accelerations == 1)
    }

    @Test
    func stepIsLargerThanPlainReboundButBoundedByDeliveredRate() {
        let controller = controller()
        feed(controller, ticks: 4)
        let delivered = controller.bitrate
        controller.update(delivering(controller))
        #expect(controller.bitrate > 1_400_000)
        #expect(controller.bitrate <= delivered * 3 / 2)
    }

    @Test
    func plainReboundIsSlowerOnTheSameInput() {
        let controller = controller(accelerated: false)
        feed(controller, ticks: 4)
        controller.update(delivering(controller))
        #expect(controller.bitrate < 1_200_000)
    }

    @Test
    func doesNotStepImmediatelyAfterDrainLikeSurge() {
        let controller = controller()
        controller.update(sample())
        #expect(controller.accelerations == 0)
    }

    @Test(arguments: [
        AcceleratedGateCase(testDescription: "brief return", prepare: { controller in
            feed(controller, ticks: 3)
            feed(controller, ticks: 1, buffer: 200)
            feed(controller, ticks: 3)
        }),
        AcceleratedGateCase(testDescription: "weak link delivering 60%", prepare: { controller in
            feed(controller, ticks: 10, ratio: 0.6)
        }, ratio: 0.6),
        AcceleratedGateCase(testDescription: "no prior collapse", prepare: { controller in
            feed(controller, ticks: 20)
        }, collapsed: false),
    ])
    func staysGatedWithoutEvidence(_ test: AcceleratedGateCase) {
        let controller = controller(collapsed: test.collapsed)
        test.prepare(controller)
        controller.update(delivering(controller, ratio: test.ratio))
        #expect(controller.accelerations == 0)
    }

    @Test
    func cutSoonAfterStepCountsAsOvershoot() {
        let controller = activated()
        controller.update(sample(buffer: 900))
        #expect(controller.overshoots == 1)
        #expect(controller.state == "severe")
    }

    @Test
    func doesNotReaccelerateIntoTheOvershoot() {
        let controller = activated()
        controller.update(sample(buffer: 900))
        feed(controller, ticks: 12)
        controller.update(delivering(controller))
        #expect(controller.accelerations == 1)
    }

    @Test
    func surgeIsUnaffected() {
        let controller = ReboundController(target: 4_500_000, latencyMs: 1000, start: 3_000_000, surge: true)
        for item in collapse + [sample(), sample()] {
            controller.update(item)
        }
        #expect(controller.update(sample()) == 1_599_000)
        #expect(controller.accelerations == 0)
    }
}
