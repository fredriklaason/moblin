import Foundation
@testable import Harness
import Testing

private let smoothPacketBytes = 1332

private func smoothControlPacket(_ values: [UInt32]) -> Data {
    var data = Data()
    for value in values {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }
    return data
}

private struct SmoothRig {
    let sender: SrtSender
    let recorder = PacingRecorder()
    let start = ContinuousClock.now + .seconds(1)

    init(smooth: Bool, adaptive: Bool = false) {
        sender = SrtSender(streamId: nil, latency: 1000, experimental: false, keyframePacing: true,
                           paceBursts: adaptive, adaptivePacing: adaptive, smoothDeadlines: smooth)
        sender.delegate = recorder
        input(smoothControlPacket([
            0x8000_0000, 0, 0, 0, 5, 0, 0, 1500, 8192, 0xFFFF_FFFF, 0x1234, 0x5678, 0, 0, 0, 0,
        ]))
    }

    func input(_ packet: Data) {
        let sender = sender
        srtlaClientQueue.sync { sender.input(packet: packet) }
    }

    func enqueue(count: Int, keyframe: Bool = false, audio: Bool = false, atMs: Int = 0) {
        let payload = [UInt8](repeating: 0, count: smoothPacketBytes - 16)
        for _ in 0 ..< count {
            let packet = payload.withUnsafeBytes { sender.newDataPacket(payload: $0) }
            packet.containsKeyframe = keyframe
            packet.containsAudio = audio
            sender.enqueue(packet: packet, now: start + .milliseconds(atMs))
        }
    }

    func tick(fromMs: Int = 0, throughMs: Int) -> [Int] {
        var counts: [Int] = []
        for ms in stride(from: fromMs, through: throughMs, by: 4) {
            let before = recorder.data.count
            sender.send(now: start + .milliseconds(ms))
            counts.append(recorder.data.count - before)
        }
        return counts
    }

    var sequenceNumbers: [UInt32] {
        recorder.data.map { $0.getUInt32Be(offset: 0) }
    }
}

private func queuedPacer(packets: Int) -> SrtKeyframePacer {
    var pacer = SrtKeyframePacer(latencyMs: 1000, smoothDeadlines: true)
    pacer.enqueued(bytes: packets * smoothPacketBytes, keyframe: true, now: .now)
    return pacer
}

struct SmoothRateCase: CustomTestStringConvertible {
    let name: String
    let packets: Int
    let headAgeUs: Int64
    let rateBps: Double

    var testDescription: String {
        name
    }
}

struct PacingToggleCase: CustomTestStringConvertible {
    let name: String
    let enabled: Bool
    let rateKbps: Int
    let holdBudgetMs: Int
    let linkLimitedTicks: Int

    var testDescription: String {
        name
    }
}

struct SmoothDeadlineSuite {
    @Test(arguments: [
        SmoothRateCase(name: "drainable burst needs no extra rate", packets: 140, headAgeUs: 0, rateBps: 0),
        SmoothRateCase(name: "oversized burst drains by deadline", packets: 400, headAgeUs: 0,
                       rateBps: 11_312_000),
        SmoothRateCase(name: "less headroom drains faster", packets: 400, headAgeUs: 100_000,
                       rateBps: 32_624_000),
        SmoothRateCase(name: "expired head leaves hard deadline", packets: 400, headAgeUs: 200_000,
                       rateBps: 0),
    ])
    func smoothRateFollowsRemainingHeadroom(testCase: SmoothRateCase) {
        let pacer = queuedPacer(packets: testCase.packets)
        #expect(abs(pacer.smoothRateBps(headAgeUs: testCase.headAgeUs) - testCase.rateBps) < 1)
    }

    @Test(arguments: [false, true])
    func smoothReleasesKeyOnlyWhenEnabled(smooth: Bool) {
        let rig = SmoothRig(smooth: smooth)
        #expect(rig.sender.pacingStats["smoothReleases"] == (smooth ? 0 : nil))
    }

    @Test
    func drainableBurstIsUnchanged() {
        let baseline = SmoothRig(smooth: false)
        let smooth = SmoothRig(smooth: true)
        baseline.enqueue(count: 140, keyframe: true)
        smooth.enqueue(count: 140, keyframe: true)
        let baselineCounts = baseline.tick(throughMs: 400)
        let smoothCounts = smooth.tick(throughMs: 400)
        #expect(smoothCounts == baselineCounts)
        #expect(smooth.sender.pacingStats["smoothReleases"] == 0)
    }

    @Test
    func oversizedBurstDrainsWithoutCliff() {
        let baseline = SmoothRig(smooth: false)
        let smooth = SmoothRig(smooth: true)
        baseline.enqueue(count: 400, keyframe: true)
        smooth.enqueue(count: 400, keyframe: true)
        let baselineCounts = baseline.tick(throughMs: 800)
        let smoothCounts = smooth.tick(throughMs: 800)
        #expect(smooth.recorder.data.count == 400)
        #expect(smooth.sender.pacingStats["smoothReleases", default: 0] > 0)
        #expect(smooth.sender.pacingStats["deadlineReleases", default: .max]
            < baseline.sender.pacingStats["deadlineReleases", default: 0])
        #expect((smoothCounts.dropFirst().max() ?? 0) < (baselineCounts.dropFirst().max() ?? 0))
        #expect(smooth.sender.pacingStats["maxDelayMs", default: .max]
            <= baseline.sender.pacingStats["maxDelayMs", default: 0])
    }

    @Test
    func smoothDrainPreservesOrder() {
        let rig = SmoothRig(smooth: true)
        rig.enqueue(count: 400, keyframe: true)
        rig.enqueue(count: 5, audio: true, atMs: 2)
        rig.enqueue(count: 20, atMs: 10)
        _ = rig.tick(throughMs: 800)
        let sequenceNumbers = rig.sequenceNumbers
        #expect(sequenceNumbers.count == 425)
        #expect(zip(sequenceNumbers, sequenceNumbers.dropFirst()).allSatisfy { $1 == $0 &+ 1 })
    }

    @Test
    func retransmitsBypassSmoothDrain() {
        let rig = SmoothRig(smooth: true)
        rig.enqueue(count: 400, keyframe: true)
        _ = rig.tick(throughMs: 20)
        let lost = rig.sequenceNumbers[0]
        let before = rig.recorder.data.count
        rig.input(smoothControlPacket([0x8003_0000, 0, 0, 0, lost]))
        _ = rig.tick(fromMs: 24, throughMs: 24)
        let retransmission = rig.recorder.data[before]
        #expect(retransmission.getUInt32Be(offset: 0) == lost)
        #expect(retransmission[4] & 0x4 != 0)
    }

    @Test(arguments: [
        PacingToggleCase(name: "enabled follows delivery", enabled: true, rateKbps: 3600, holdBudgetMs: 60,
                         linkLimitedTicks: 1),
        PacingToggleCase(name: "disabled keeps fixed rate and budget", enabled: false, rateKbps: 10000,
                         holdBudgetMs: 200, linkLimitedTicks: 0),
    ])
    func updatePacingCanDisableAdaptation(testCase: PacingToggleCase) {
        let rig = PacingRig(pacing: true, adaptive: true)
        let sender = rig.sender
        srtlaClientQueue.sync {
            sender.updatePacing(deliveredBps: 3_000_000, sendMbps: 6, pendingMs: 800, rttMs: 100,
                                now: rig.start, enabled: testCase.enabled)
        }
        #expect(sender.pacingStats["adaptiveTicks"] == 1)
        #expect(sender.pacingStats["rateKbps"] == testCase.rateKbps)
        #expect(sender.pacingStats["holdBudgetMs"] == testCase.holdBudgetMs)
        #expect(sender.pacingStats["linkLimitedTicks"] == testCase.linkLimitedTicks)
    }

    @Test
    func disablingRestoresFixedBudgetAfterExhaustedHeadroom() {
        let rig = PacingRig(pacing: true, adaptive: true)
        let sender = rig.sender
        srtlaClientQueue.sync {
            sender.updatePacing(deliveredBps: 1_000_000, sendMbps: 6, pendingMs: 1000, rttMs: 100,
                                now: rig.start)
            sender.updatePacing(deliveredBps: 1_000_000, sendMbps: 6, pendingMs: 1000, rttMs: 100,
                                now: rig.start + .milliseconds(1), enabled: false)
        }
        rig.enqueue(count: 140, keyframe: true)
        rig.tick(throughMs: 60)
        #expect(rig.recorder.data.count < 140)
        #expect(sender.pacingStats["heldTicks", default: 0] > 0)
        #expect(sender.pacingStats["adaptiveTicks"] == 2)
        #expect(sender.pacingStats["holdBudgetMs"] == 200)
    }

    @Test
    func disabledUpdateIsIgnoredWithoutAdaptivePacing() {
        let rig = PacingRig(pacing: true)
        let sender = rig.sender
        srtlaClientQueue.sync {
            sender.updatePacing(deliveredBps: 3_000_000, sendMbps: 6, pendingMs: 800, rttMs: 100,
                                now: rig.start, enabled: false)
        }
        #expect(sender.pacingStats["adaptiveTicks"] == nil)
        #expect(sender.pacingStats["rateKbps"] == 0)
    }
}
