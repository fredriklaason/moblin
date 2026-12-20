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

    init(pacing: Bool, adaptive: Bool = false) {
        sender = SrtSender(streamId: nil, latency: 1000, experimental: false, keyframePacing: pacing,
                           paceBursts: adaptive, adaptivePacing: adaptive)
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

    var sequenceNumbers: [UInt32] {
        recorder.data.map { $0.getUInt32Be(offset: 0) }
    }

    var sentBytes: Int {
        recorder.data.reduce(0) { $0 + $1.count }
    }
}

private func blockedPacer(keyframe: Bool = true) -> SrtKeyframePacer {
    var pacer = SrtKeyframePacer(latencyMs: 1000)
    pacer.enqueued(bytes: 100 * packetBytes, keyframe: keyframe, now: .now)
    pacer.retransmitted(bytes: Int(SrtKeyframePacer.burstBytes))
    return pacer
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
