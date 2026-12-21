import Foundation
@testable import Harness
import Testing

final class PacingRecorder: SrtSenderDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var packets: [Data] = []

    func srtSenderConnected() {}

    func srtSenderDisconnected() {}

    func srtSenderOutput(packet: Data) {
        lock.withLock { packets.append(packet) }
    }

    var data: [Data] {
        lock.withLock { packets.filter { $0.count > 16 && $0[0] & 0x80 == 0 } }
    }
}

private func controlPacket(_ values: [UInt32]) -> Data {
    var data = Data()
    for value in values {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }
    return data
}

private let packetBytes = 1332

struct PacingRig {
    let sender: SrtSender
    let recorder = PacingRecorder()
    let start = ContinuousClock.now + .seconds(1)

    init(pacing: Bool, adaptive: Bool = false, deadlineDrain: Bool = false, conditional: Bool = false) {
        sender = SrtSender(streamId: nil, latency: 1000, experimental: false, keyframePacing: pacing,
                           paceBursts: adaptive, adaptivePacing: adaptive, pacingDeadlineDrain: deadlineDrain,
                           conditionalPacing: conditional)
        sender.delegate = recorder
        input(controlPacket([0x8000_0000, 0, 0, 0, 5, 0, 0, 1500, 8192, 0xFFFF_FFFF, 0x1234, 0x5678, 0, 0, 0, 0]))
    }

    func input(_ packet: Data) {
        let sender = sender
        srtlaClientQueue.sync { sender.input(packet: packet) }
    }

    func enqueue(count: Int, keyframe: Bool = false, audio: Bool = false, atMs: Int = 0) {
        let payload = [UInt8](repeating: 0, count: packetBytes - 16)
        for _ in 0 ..< count {
            let packet = payload.withUnsafeBytes { sender.newDataPacket(payload: $0) }
            packet.containsKeyframe = keyframe
            packet.containsAudio = audio
            sender.enqueue(packet: packet, now: start + .milliseconds(atMs))
        }
    }

    func tick(fromMs: Int = 0, throughMs: Int) {
        for ms in stride(from: fromMs, through: throughMs, by: 4) {
            sender.send(now: start + .milliseconds(ms))
        }
    }

    func steady(fromMs: Int = 0, throughMs: Int) {
        for ms in stride(from: fromMs, through: throughMs, by: 10) {
            enqueue(count: 4, atMs: ms)
            tick(fromMs: ms, throughMs: ms + 8)
            if let last = sequenceNumbers.last {
                input(controlPacket([0x8002_0000, 0, 0, 0, last &+ 1]))
            }
        }
    }

    var sequenceNumbers: [UInt32] {
        recorder.data.map { $0.getUInt32Be(offset: 0) }
    }

    var sentBytes: Int {
        recorder.data.reduce(0) { $0 + $1.count }
    }
}

private func blockedPacer(keyframe: Bool = true, deadlineDrain: Bool = false) -> SrtKeyframePacer {
    var pacer = SrtKeyframePacer(latencyMs: 1000, deadlineDrain: deadlineDrain)
    pacer.enqueued(bytes: 100 * packetBytes, keyframe: keyframe, now: .now)
    pacer.retransmitted(bytes: Int(SrtKeyframePacer.burstBytes))
    return pacer
}

struct GateFixture {
    var pacer = SrtKeyframePacer(latencyMs: 1000, conditional: true)
    let start = ContinuousClock.now
    var windows = 0

    init() {
        pacer.evaluateGate(now: start, inFlightAgeUs: 20000, rttUs: 20000)
    }

    init(openThenFeed ackShare: Double, windows: Int) {
        self.init()
        feed(ackShare: 1, windows: SrtPacingGate.openWindows)
        feed(ackShare: ackShare, windows: windows)
    }

    var now: ContinuousClock.Instant {
        start + .milliseconds(250 * windows)
    }

    mutating func feed(ackShare: Double, windows count: Int, retryShare: Double = 0) {
        let bytes = 10 * packetBytes
        for _ in 0 ..< count {
            windows += 1
            pacer.enqueued(bytes: bytes, keyframe: false, now: now)
            pacer.dequeued(bytes: bytes, keyframe: false)
            pacer.acknowledged(bytes: Int(ackShare * Double(bytes)))
            pacer.retransmitted(bytes: Int(retryShare * Double(bytes)))
            pacer.evaluateGate(now: now, inFlightAgeUs: 20000, rttUs: 20000)
        }
    }

    mutating func block() {
        pacer.enqueued(bytes: 100 * packetBytes, keyframe: true, now: now)
        pacer.retransmitted(bytes: Int(SrtKeyframePacer.burstBytes))
    }
}

struct GateOpeningCase: CustomTestStringConvertible {
    let name: String
    let ackShare: Double
    let windows: Int
    var retryShare = 0.0
    let open: Bool

    var testDescription: String {
        name
    }
}

struct GateShortageCase: CustomTestStringConvertible {
    let name: String
    let ackShare: Double
    let windows: Int
    let open: Bool

    var testDescription: String {
        name
    }
}

struct GateStallCase: CustomTestStringConvertible {
    let name: String
    let silenceMs: Int
    let inFlightAgeUs: Int64
    let open: Bool
    let stallClosings: Int
    let lateClosings: Int

    var testDescription: String {
        name
    }
}

struct GateHoldBudgetCase: CustomTestStringConvertible {
    let inFlightAgeUs: Int64
    let budgetUs: Int64

    var testDescription: String {
        "\(inFlightAgeUs / 1000) ms in flight"
    }
}

struct GateFlapCase: CustomTestStringConvertible {
    let healthyWindows: Int
    let open: Bool

    var testDescription: String {
        "\(healthyWindows) healthy windows after a flap"
    }
}

struct KeyframeReleaseCase: CustomTestStringConvertible {
    let name: String
    let ageUs: Int64
    let released: Bool

    var testDescription: String {
        name
    }
}

struct KeyframeHoldBudgetCase: CustomTestStringConvertible {
    let latencyMs: UInt16
    let budgetUs: Int64

    var testDescription: String {
        "\(latencyMs) ms latency"
    }
}

struct KeyframeHoldOverrideCase: CustomTestStringConvertible {
    let latencyMs: UInt16
    let holdBudgetMs: Int
    let budgetUs: Int64

    var testDescription: String {
        "\(holdBudgetMs) ms hold at \(latencyMs) ms latency"
    }
}

struct DeadlineDrainCase: CustomTestStringConvertible {
    let name: String
    let refillMs: Int
    let ageUs: Int64
    let released: Bool

    var testDescription: String {
        name
    }
}

struct KeyframeOfferedRateCase: CustomTestStringConvertible {
    let name: String
    let bytesPerSecond: Int
    let rateBps: Double

    var testDescription: String {
        name
    }
}

struct KeyframePacingSuite {
    @Test(arguments: [
        KeyframeReleaseCase(name: "fresh packet waits for tokens", ageUs: 0, released: false),
        KeyframeReleaseCase(name: "just inside hold budget", ageUs: 199_999, released: false),
        KeyframeReleaseCase(name: "hold budget reached", ageUs: 200_000, released: true),
        KeyframeReleaseCase(name: "long past hold budget", ageUs: 500_000, released: true),
    ])
    func holdIsBoundedByBudget(testCase: KeyframeReleaseCase) {
        var pacer = blockedPacer()
        #expect(pacer.mayRelease(bytes: packetBytes, ageUs: testCase.ageUs, sequenceNumber: 1,
                                 queued: 10) == testCase.released)
    }

    @Test(arguments: [
        KeyframeHoldBudgetCase(latencyMs: 400, budgetUs: 100_000),
        KeyframeHoldBudgetCase(latencyMs: 1000, budgetUs: 200_000),
        KeyframeHoldBudgetCase(latencyMs: 2000, budgetUs: 200_000),
    ])
    func holdBudgetFollowsLatency(testCase: KeyframeHoldBudgetCase) {
        #expect(SrtKeyframePacer(latencyMs: testCase.latencyMs).holdBudgetUs == testCase.budgetUs)
    }

    @Test(arguments: [
        KeyframeHoldOverrideCase(latencyMs: 2000, holdBudgetMs: 500, budgetUs: 500_000),
        KeyframeHoldOverrideCase(latencyMs: 1000, holdBudgetMs: 800, budgetUs: 500_000),
        KeyframeHoldOverrideCase(latencyMs: 1000, holdBudgetMs: -5, budgetUs: 0),
    ])
    func holdBudgetOverrideKeepsHalfTheLatency(testCase: KeyframeHoldOverrideCase) {
        let pacer = SrtKeyframePacer(latencyMs: testCase.latencyMs, holdBudgetMs: testCase.holdBudgetMs)
        #expect(pacer.holdBudgetUs == testCase.budgetUs)
    }

    @Test(arguments: [
        DeadlineDrainCase(name: "overdue packet waits for drain tokens", refillMs: 0, ageUs: 200_000,
                          released: false),
        DeadlineDrainCase(name: "drain tokens release overdue packet", refillMs: 4, ageUs: 200_000,
                          released: true),
        DeadlineDrainCase(name: "twice the budget releases at once", refillMs: 0, ageUs: 400_000,
                          released: true),
    ])
    func deadlineDrainPacesOverduePackets(testCase: DeadlineDrainCase) {
        var pacer = blockedPacer(deadlineDrain: true)
        let start = ContinuousClock.now
        pacer.refill(now: start, headAgeUs: testCase.ageUs)
        pacer.retransmitted(bytes: Int(SrtKeyframePacer.burstBytes))
        pacer.refill(now: start + .milliseconds(testCase.refillMs), headAgeUs: testCase.ageUs)
        pacer.retransmitted(bytes: Int(SrtKeyframePacer.burstBytes))
        #expect(pacer.mayRelease(bytes: packetBytes, ageUs: testCase.ageUs, sequenceNumber: 1,
                                 queued: 10) == testCase.released)
    }

    @Test(arguments: [
        KeyframeOfferedRateCase(name: "low bitrate keeps floor", bytesPerSecond: 500_000, rateBps: 10_000_000),
        KeyframeOfferedRateCase(name: "high bitrate stays ahead", bytesPerSecond: 2_500_000,
                                rateBps: 30_000_000),
    ])
    func rateStaysAheadOfOfferedLoad(testCase: KeyframeOfferedRateCase) {
        var pacer = SrtKeyframePacer(latencyMs: 1000)
        let start = ContinuousClock.now
        pacer.enqueued(bytes: testCase.bytesPerSecond / 2, keyframe: false, now: start)
        pacer.enqueued(bytes: testCase.bytesPerSecond / 2, keyframe: false, now: start + .seconds(1))
        #expect(pacer.rateBps == testCase.rateBps)
    }

    @Test(arguments: [
        KeyframeOfferedRateCase(name: "multiplier keeps floor", bytesPerSecond: 500_000, rateBps: 10_000_000),
        KeyframeOfferedRateCase(name: "multiplier scales offered load", bytesPerSecond: 2_500_000,
                                rateBps: 24_000_000),
    ])
    func rateMultiplierReplacesDefault(testCase: KeyframeOfferedRateCase) {
        var pacer = SrtKeyframePacer(latencyMs: 1000, rateMultiplier: 1.2)
        let start = ContinuousClock.now
        pacer.enqueued(bytes: testCase.bytesPerSecond / 2, keyframe: false, now: start)
        pacer.enqueued(bytes: testCase.bytesPerSecond / 2, keyframe: false, now: start + .seconds(1))
        #expect(pacer.rateBps == testCase.rateBps)
    }

    @Test(arguments: [false, true])
    func largeNonKeyframeBurst(enabled: Bool) {
        var pacer = SrtKeyframePacer(latencyMs: 2000, paceBursts: enabled)
        let now = ContinuousClock.now
        pacer.enqueued(bytes: 63_999, keyframe: false, now: now)
        #expect(!pacer.isActive)
        pacer.enqueued(bytes: 1, keyframe: false, now: now)
        #expect(pacer.isActive == enabled)
        #expect(pacer.stats.otherBursts == (enabled ? 1 : 0))
        #expect(pacer.stats.keyframes == 0)
        pacer.dequeued(bytes: 32_000, keyframe: false)
        pacer.refill(now: now + .milliseconds(4))
        #expect(!pacer.isActive)
    }

    @Test
    func steadyTrafficIsNeverHeld() {
        var pacer = blockedPacer(keyframe: false)
        let released = pacer.mayRelease(bytes: packetBytes, ageUs: 0, sequenceNumber: 1, queued: 100)
        #expect(released)
        #expect(pacer.stats.heldTicks == 0)
    }

    @Test
    func heldPacketsAreCountedOnce() {
        var pacer = blockedPacer()
        _ = pacer.mayRelease(bytes: packetBytes, ageUs: 0, sequenceNumber: 100, queued: 10)
        _ = pacer.mayRelease(bytes: packetBytes, ageUs: 4000, sequenceNumber: 100, queued: 10)
        let released = pacer.mayRelease(bytes: packetBytes, ageUs: 8000, sequenceNumber: 100, queued: 15)
        #expect(!released)
        #expect(pacer.stats.heldTicks == 3)
        #expect(pacer.stats.heldPackets == 15)
    }

    @Test
    func pacingEndsWhenKeyframeDrains() {
        var pacer = SrtKeyframePacer(latencyMs: 1000)
        pacer.enqueued(bytes: packetBytes, keyframe: true, now: .now)
        pacer.dequeued(bytes: packetBytes, keyframe: true)
        pacer.refill(now: .now)
        #expect(!pacer.isActive)
        #expect(pacer.stats.keyframes == 1)
    }

    @Test
    func defaultSenderFlushesKeyframeBurst() {
        let rig = PacingRig(pacing: false)
        rig.enqueue(count: 140, keyframe: true)
        rig.tick(throughMs: 60)
        #expect(rig.recorder.data.count == 140)
        #expect(rig.sender.pacingStats.values.allSatisfy { $0 == 0 })
    }

    @Test
    func keyframeBurstFollowsTokenBucket() {
        let rig = PacingRig(pacing: true)
        rig.enqueue(count: 140, keyframe: true)
        rig.tick(throughMs: 60)
        #expect(rig.sentBytes <= Int(SrtKeyframePacer.burstBytes) + 1_250_000 * 60 / 1000)
        #expect(rig.sender.pacingStats["keyframes"] == 1)
        #expect(rig.sender.pacingStats["heldTicks", default: 0] > 0)
    }

    @Test
    func keyframeBurstDrainsWithinHoldBudget() {
        let rig = PacingRig(pacing: true)
        rig.enqueue(count: 140, keyframe: true)
        rig.tick(throughMs: 400)
        #expect(rig.recorder.data.count == 140)
        #expect(rig.sender.pacingStats["deadlineReleases"] == 0)
        #expect(rig.sender.pacingStats["maxDelayMs", default: .max] < 200)
    }

    @Test
    func oversizedBurstIsReleasedAtHoldBudget() {
        let rig = PacingRig(pacing: true)
        rig.enqueue(count: 400, keyframe: true)
        rig.tick(throughMs: 800)
        #expect(rig.recorder.data.count == 400)
        #expect(rig.sender.pacingStats["deadlineReleases", default: 0] > 0)
    }

    @Test
    func oversizedBurstDrainsAfterHoldBudget() {
        let rig = PacingRig(pacing: true, deadlineDrain: true)
        rig.enqueue(count: 400, keyframe: true)
        rig.tick(throughMs: 800)
        #expect(rig.recorder.data.count == 400)
        #expect(rig.sender.pacingStats["deadlineReleases"] == 0)
        #expect(rig.sender.pacingStats["drainReleases", default: 0] > 0)
        #expect(rig.sender.pacingStats["maxDelayMs", default: .max] < 400)
    }

    @Test
    func sequenceOrderIsPreserved() {
        let rig = PacingRig(pacing: true)
        rig.enqueue(count: 140, keyframe: true)
        rig.enqueue(count: 5, audio: true, atMs: 2)
        rig.enqueue(count: 20, atMs: 10)
        rig.tick(throughMs: 400)
        let sequenceNumbers = rig.sequenceNumbers
        #expect(sequenceNumbers.count == 165)
        #expect(zip(sequenceNumbers, sequenceNumbers.dropFirst()).allSatisfy { $0 < $1 })
    }

    @Test(arguments: [
        GateOpeningCase(name: "sustained acks open after four windows", ackShare: 1, windows: 4, open: true),
        GateOpeningCase(name: "three windows are not enough", ackShare: 1, windows: 3, open: false),
        GateOpeningCase(name: "marginal acks keep gate closed", ackShare: 0.8, windows: 8, open: false),
        GateOpeningCase(name: "capacity shortage keeps gate closed", ackShare: 0.5, windows: 8, open: false),
        GateOpeningCase(name: "heavy retransmission keeps gate closed", ackShare: 1, windows: 8,
                        retryShare: 0.2, open: false),
    ])
    func gateOpensOnSustainableAcks(testCase: GateOpeningCase) {
        var fixture = GateFixture()
        fixture.feed(ackShare: testCase.ackShare, windows: testCase.windows, retryShare: testCase.retryShare)
        #expect(fixture.pacer.isGateOpen == testCase.open)
    }

    @Test(arguments: [
        GateShortageCase(name: "one short window keeps pacing", ackShare: 0.3, windows: 1, open: true),
        GateShortageCase(name: "two short windows back off", ackShare: 0.3, windows: 2, open: false),
        GateShortageCase(name: "blackout backs off", ackShare: 0, windows: 2, open: false),
        GateShortageCase(name: "healthy link stays open", ackShare: 1, windows: 8, open: true),
    ])
    func shortageClosesGate(testCase: GateShortageCase) {
        let fixture = GateFixture(openThenFeed: testCase.ackShare, windows: testCase.windows)
        #expect(fixture.pacer.isGateOpen == testCase.open)
        #expect(fixture.pacer.stats.gateClosings == (testCase.open ? 0 : 1))
    }

    @Test(arguments: [
        GateStallCase(name: "brief ack gap keeps pacing", silenceMs: 200, inFlightAgeUs: 200_000, open: true,
                      stallClosings: 0, lateClosings: 0),
        GateStallCase(name: "ack stall backs off", silenceMs: 350, inFlightAgeUs: 350_000, open: false,
                      stallClosings: 1, lateClosings: 0),
        GateStallCase(name: "late in-flight head backs off", silenceMs: 10, inFlightAgeUs: 600_000, open: false,
                      stallClosings: 0, lateClosings: 1),
    ])
    func stalledAcksCloseGate(testCase: GateStallCase) {
        var fixture = GateFixture(openThenFeed: 1, windows: 0)
        fixture.pacer.evaluateGate(now: fixture.now + .milliseconds(testCase.silenceMs),
                                   inFlightAgeUs: testCase.inFlightAgeUs, rttUs: 20000)
        #expect(fixture.pacer.isGateOpen == testCase.open)
        #expect(fixture.pacer.stats.stallClosings == testCase.stallClosings)
        #expect(fixture.pacer.stats.lateClosings == testCase.lateClosings)
    }

    @Test(arguments: [
        GateHoldBudgetCase(inFlightAgeUs: 20000, budgetUs: 400_000),
        GateHoldBudgetCase(inFlightAgeUs: 400_000, budgetUs: 280_000),
        GateHoldBudgetCase(inFlightAgeUs: 600_000, budgetUs: 180_000),
        GateHoldBudgetCase(inFlightAgeUs: 980_000, budgetUs: 0),
    ])
    func holdBudgetShrinksWithInFlightAge(testCase: GateHoldBudgetCase) {
        var pacer = SrtKeyframePacer(latencyMs: 1000, holdBudgetMs: 400, conditional: true)
        pacer.evaluateGate(now: .now, inFlightAgeUs: testCase.inFlightAgeUs, rttUs: 20000)
        #expect(pacer.currentHoldBudgetUs == testCase.budgetUs)
    }

    @Test(arguments: [
        GateFlapCase(healthyWindows: 6, open: false),
        GateFlapCase(healthyWindows: 10, open: true),
    ])
    func flappingDelaysReopening(testCase: GateFlapCase) {
        var fixture = GateFixture(openThenFeed: 0, windows: 2)
        fixture.feed(ackShare: 1, windows: testCase.healthyWindows)
        #expect(fixture.pacer.isGateOpen == testCase.open)
    }

    @Test
    func closedGateReleasesBurstUnpaced() {
        var fixture = GateFixture()
        fixture.block()
        let released = fixture.pacer.mayRelease(bytes: packetBytes, ageUs: 0, sequenceNumber: 1, queued: 100)
        #expect(released)
        #expect(fixture.pacer.stats.gatedBursts == 1)
        #expect(fixture.pacer.stats.bypassReleases == 1)
    }

    @Test
    func openGateHoldsBurst() {
        var fixture = GateFixture(openThenFeed: 1, windows: 0)
        fixture.block()
        let released = fixture.pacer.mayRelease(bytes: packetBytes, ageUs: 0, sequenceNumber: 1, queued: 100)
        #expect(!released)
        #expect(fixture.pacer.stats.gatedBursts == 0)
    }

    @Test
    func conditionalSenderWithoutAcksFlushesBurst() {
        let rig = PacingRig(pacing: false, conditional: true)
        rig.enqueue(count: 140, keyframe: true)
        rig.tick(throughMs: 60)
        #expect(rig.recorder.data.count == 140)
        #expect(rig.sender.pacingStats["heldTicks"] == 0)
        #expect(rig.sender.pacingStats["gatedBursts"] == 1)
    }

    @Test
    func conditionalSenderPacesBurstAfterSustainedAcks() {
        let rig = PacingRig(pacing: false, conditional: true)
        rig.steady(throughMs: 1250)
        let before = rig.recorder.data.count
        rig.enqueue(count: 140, keyframe: true, atMs: 1300)
        rig.tick(fromMs: 1300, throughMs: 1360)
        #expect(rig.sender.pacingStats["gateOpenings"] == 1)
        #expect(rig.sender.pacingStats["heldTicks", default: 0] > 0)
        #expect(rig.recorder.data.count - before < 140)
    }

    @Test
    func retransmitsBypassHeldKeyframe() {
        let rig = PacingRig(pacing: true)
        rig.enqueue(count: 140, keyframe: true)
        rig.tick(throughMs: 20)
        let lost = rig.sequenceNumbers[0]
        let before = rig.recorder.data.count
        rig.input(controlPacket([0x8003_0000, 0, 0, 0, lost]))
        rig.tick(fromMs: 24, throughMs: 24)
        let retransmission = rig.recorder.data[before]
        #expect(retransmission.getUInt32Be(offset: 0) == lost)
        #expect(retransmission[4] & 0x4 != 0)
    }
}
