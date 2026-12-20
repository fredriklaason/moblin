@testable import Harness
import Testing

private let base = ContinuousClock.now

private func at(_ ms: Int64) -> ContinuousClock.Instant {
    base + .milliseconds(ms)
}

enum DeliveryEvent {
    case send(UInt32, Int, Int64)
    case ack(UInt32, Int64)

    var ms: Int64 {
        switch self {
        case let .send(_, _, ms), let .ack(_, ms):
            ms
        }
    }
}

struct DeliveryRateCase: CustomTestStringConvertible {
    let testDescription: String
    let events: [DeliveryEvent]
    let nowMs: Int64
    var rttMs = 100
    let expected: Int64?
}

private func makeDeliveryRate(_ events: [DeliveryEvent], rttMs: Int) -> SrtlaDeliveryRate {
    var rate = SrtlaDeliveryRate()
    for event in events {
        switch event {
        case let .send(sn, bytes, ms):
            rate.recordSend(sn: sn, bytes: bytes, now: at(ms), rttMs: rttMs)
        case let .ack(sn, ms):
            rate.recordAck(sn: sn, now: at(ms))
        }
    }
    return rate
}

private let steadyEvents = (0 ..< 100).flatMap { index -> [DeliveryEvent] in
    [.send(UInt32(index), 1250, Int64(index) * 10), .ack(UInt32(index), Int64(index) * 10 + 40)]
}.filter { $0.ms <= 1000 }.sorted { $0.ms < $1.ms }

private func deliverySample(buffer: Int64 = 0, sendMbps: Double = 2, delivered: Int64? = 2_000_000,
                            dropped: Int32 = 0) -> ReboundSample
{
    ReboundSample(rttMs: 100, pendingMs: 100 + buffer, retransmitted: 0, dropped: dropped, sendMbps: sendMbps,
                  transportBps: nil, deliveredBps: delivered)
}

private let steady = (0 ..< 10).map { _ in deliverySample() }

private func deliveryController(warmup: [ReboundSample], deliveryAware: Bool = true) -> ReboundController {
    let controller = ReboundController(target: 2_000_000, latencyMs: 1000, start: 2_000_000, surge: true,
                                       deliveryAware: deliveryAware)
    for item in steady + warmup {
        controller.update(item)
    }
    return controller
}

struct DeliveryCutCase: CustomTestStringConvertible {
    let testDescription: String
    let warmup: [ReboundSample]
    let next: ReboundSample
    let expected: Int64
    var deliveryAware = true
}

struct DeliverySuite {
    @Test(arguments: [
        DeliveryRateCase(testDescription: "cold start", events: [.send(1, 1000, 0)], nowMs: 100,
                         expected: nil),
        DeliveryRateCase(testDescription: "stale flight without delivery", events: [.send(1, 1000, 0)],
                         nowMs: 1200, expected: 0),
        DeliveryRateCase(testDescription: "single delivery", events: [.send(1, 1000, 0), .ack(1, 50)],
                         nowMs: 100, expected: 80000),
        DeliveryRateCase(testDescription: "duplicate ack",
                         events: [.send(1, 1000, 0), .ack(1, 50), .ack(1, 60)], nowMs: 100, expected: 80000),
        DeliveryRateCase(testDescription: "untracked retransmission ack",
                         events: [.send(1, 1000, 0), .ack(1, 50), .ack(2, 60)], nowMs: 100, expected: 80000),
        DeliveryRateCase(testDescription: "outage after delivery", events: [.send(1, 1000, 0), .ack(1, 50)],
                         nowMs: 700, expected: 0),
        DeliveryRateCase(testDescription: "steady window", events: steadyEvents, nowMs: 1000,
                         expected: 1_000_000),
        DeliveryRateCase(testDescription: "expired flight", events: [.send(1, 1000, 0), .send(2, 1000, 2500),
                                                                     .ack(1, 2600)],
                         nowMs: 2700, rttMs: 0, expected: nil),
    ])
    func deliveryRate(_ test: DeliveryRateCase) {
        var rate = makeDeliveryRate(test.events, rttMs: test.rttMs)
        #expect(rate.deliveredBps(now: at(test.nowMs), rttMs: test.rttMs) == test.expected)
    }

    @Test(arguments: [
        DeliveryCutCase(testDescription: "goodput falls behind growing backlog",
                        warmup: [deliverySample(buffer: 50, delivered: 1_200_000)],
                        next: deliverySample(buffer: 100, delivered: 1_200_000), expected: 1_080_000),
        DeliveryCutCase(testDescription: "full outage", warmup: [deliverySample(buffer: 50, delivered: 0)],
                        next: deliverySample(buffer: 100, delivered: 0), expected: 1_000_000),
        DeliveryCutCase(testDescription: "single shortfall tick", warmup: [],
                        next: deliverySample(buffer: 50, delivered: 1_200_000), expected: 2_000_000),
        DeliveryCutCase(testDescription: "application limited",
                        warmup: [deliverySample(sendMbps: 0.8, delivered: 300_000)],
                        next: deliverySample(sendMbps: 0.8, delivered: 300_000), expected: 2_000_000),
        DeliveryCutCase(testDescription: "isolated keyframe",
                        warmup: [deliverySample(buffer: 60, sendMbps: 6, delivered: 1_500_000)],
                        next: deliverySample(buffer: 100, delivered: 2_200_000), expected: 2_000_000),
        DeliveryCutCase(testDescription: "delivery keeps up with backlog",
                        warmup: [deliverySample(buffer: 50)], next: deliverySample(buffer: 100),
                        expected: 2_000_000),
        DeliveryCutCase(testDescription: "unknown delivery",
                        warmup: [deliverySample(buffer: 50, delivered: nil)],
                        next: deliverySample(buffer: 100, delivered: nil), expected: 2_000_000),
        DeliveryCutCase(testDescription: "disabled",
                        warmup: [deliverySample(buffer: 50, delivered: 1_200_000)],
                        next: deliverySample(buffer: 100, delivered: 1_200_000), expected: 2_000_000,
                        deliveryAware: false),
        DeliveryCutCase(testDescription: "drops pace to goodput",
                        warmup: [deliverySample(buffer: 50, delivered: 600_000)],
                        next: deliverySample(buffer: 100, delivered: 600_000, dropped: 1),
                        expected: 1_000_000),
    ])
    func deliveryCut(_ test: DeliveryCutCase) {
        let controller = deliveryController(warmup: test.warmup, deliveryAware: test.deliveryAware)
        #expect(controller.update(test.next) == test.expected)
    }

    @Test
    func deliveryCutReportsState() {
        let controller = deliveryController(warmup: [deliverySample(buffer: 50, delivered: 1_200_000)])
        controller.update(deliverySample(buffer: 100, delivered: 1_200_000))
        #expect(controller.state == "delivery")
    }

    @Test
    func deliveryCutsAreCounted() {
        let controller = deliveryController(warmup: [deliverySample(buffer: 50, delivered: 1_200_000)])
        controller.update(deliverySample(buffer: 100, delivered: 1_200_000))
        #expect(controller.deliveryCuts == 1)
    }

    @Test
    func recoversAfterDeliveryCut() {
        let controller = deliveryController(warmup: [deliverySample(buffer: 50, delivered: 1_200_000),
                                                     deliverySample(buffer: 100, delivered: 1_200_000)]
            + (0 ..< 30).map { _ in deliverySample(sendMbps: 1.1, delivered: 1_100_000) })
        #expect(controller.update(deliverySample()) == 2_000_000)
    }
}
