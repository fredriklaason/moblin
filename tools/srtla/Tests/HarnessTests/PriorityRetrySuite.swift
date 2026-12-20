@testable import Harness
import Testing

struct PriorityRetryEligibilityCase: CustomTestStringConvertible {
    let name: String
    let ageUs: Int64
    let sinceRetryUs: Int64
    let rttUs: UInt32
    let eligible: Bool

    var testDescription: String {
        name
    }
}

struct PriorityRetrySuite {
    let start = ContinuousClock.now

    func candidate(_ sequenceNumber: UInt32,
                   keyframe: Bool = false,
                   audio: Bool = false,
                   ageMs: Int = 400,
                   sinceRetryMs: Int = 200) -> SrtPriorityRetryCandidate
    {
        SrtPriorityRetryCandidate(sequenceNumber: sequenceNumber,
                                  createdAt: start - .milliseconds(ageMs),
                                  retransmittedAt: start - .milliseconds(sinceRetryMs),
                                  isKeyframe: keyframe,
                                  isAudio: audio)
    }

    @Test(arguments: [
        PriorityRetryEligibilityCase(name: "retry overdue with time left", ageUs: 400_000,
                                     sinceRetryUs: 150_000, rttUs: 100_000, eligible: true),
        PriorityRetryEligibilityCase(name: "retry may still be in flight", ageUs: 400_000,
                                     sinceRetryUs: 149_999, rttUs: 100_000, eligible: false),
        PriorityRetryEligibilityCase(name: "high rtt caps jitter allowance", ageUs: 300_000,
                                     sinceRetryUs: 450_000, rttUs: 400_000, eligible: true),
        PriorityRetryEligibilityCase(name: "high rtt waits a full rtt", ageUs: 300_000,
                                     sinceRetryUs: 449_999, rttUs: 400_000, eligible: false),
        PriorityRetryEligibilityCase(name: "high rtt leaves no playout time", ageUs: 770_000,
                                     sinceRetryUs: 500_000, rttUs: 400_000, eligible: false),
        PriorityRetryEligibilityCase(name: "just inside playout deadline", ageUs: 919_999,
                                     sinceRetryUs: 300_000, rttUs: 100_000, eligible: true),
        PriorityRetryEligibilityCase(name: "past playout deadline", ageUs: 920_000,
                                     sinceRetryUs: 300_000, rttUs: 100_000, eligible: false),
        PriorityRetryEligibilityCase(name: "floor on tiny rtt", ageUs: 100_000,
                                     sinceRetryUs: 29999, rttUs: 1000, eligible: false),
        PriorityRetryEligibilityCase(name: "no rtt sample", ageUs: 100_000,
                                     sinceRetryUs: 300_000, rttUs: 0, eligible: false),
    ])
    func eligibility(testCase: PriorityRetryEligibilityCase) {
        #expect(SrtPriorityRetry.isEligible(ageUs: testCase.ageUs,
                                            sinceRetryUs: testCase.sinceRetryUs,
                                            rttUs: testCase.rttUs,
                                            latencyMs: 1000) == testCase.eligible)
    }

    @Test
    func keyframesComeFirstMostUrgentFirst() {
        var policy = SrtPriorityRetry()
        let candidates = [
            candidate(1),
            candidate(2, audio: true),
            candidate(3, keyframe: true, ageMs: 300),
            candidate(4, keyframe: true, ageMs: 500),
        ]
        let selected = policy.select(candidates: candidates, now: start, rttUs: 100_000, latencyMs: 1000)
        #expect(selected == [4, 3, 2, 1])
        #expect(policy.selectedKeyframes == 2)
    }

    @Test
    func expiredKeyframesAreSkipped() {
        var policy = SrtPriorityRetry()
        let candidates = [
            candidate(1, keyframe: true, ageMs: 950),
            candidate(2, keyframe: true, ageMs: 400),
        ]
        let selected = policy.select(candidates: candidates, now: start, rttUs: 100_000, latencyMs: 1000)
        #expect(selected == [2])
    }

    @Test
    func nonKeyframesAreCappedPerEvent() {
        var policy = SrtPriorityRetry()
        let candidates = (0 ..< 10).map { candidate(UInt32($0)) }
        let selected = policy.select(candidates: candidates, now: start, rttUs: 100_000, latencyMs: 1000)
        #expect(selected.count == SrtPriorityRetry.maximumNonKeyframePerEvent)
    }

    @Test
    func eachEventIsCapped() {
        var policy = SrtPriorityRetry()
        let candidates = (0 ..< 20).map { candidate(UInt32($0), keyframe: true) }
        let selected = policy.select(candidates: candidates, now: start, rttUs: 100_000, latencyMs: 1000)
        #expect(selected.count == SrtPriorityRetry.maximumPerEvent)
    }

    @Test
    func burstBudgetBoundsExtraTraffic() {
        var policy = SrtPriorityRetry()
        let candidates = (0 ..< 20).map { candidate(UInt32($0), keyframe: true) }
        var total = 0
        for _ in 0 ..< 5 {
            total += policy.select(candidates: candidates, now: start, rttUs: 100_000, latencyMs: 1000).count
        }
        #expect(total == Int(SrtPriorityRetry.maximumBurst))
        let refilled = policy.select(candidates: candidates, now: start + .milliseconds(125),
                                     rttUs: 100_000, latencyMs: 1000)
        #expect(refilled.count == 3)
    }

    @Test
    func sendQuotaLeavesRoomForOrdinaryAndAudio() {
        #expect(SrtPriorityRetry.quota(packetsToSend: 1) == 1)
        #expect(SrtPriorityRetry.quota(packetsToSend: 10) == 2)
        #expect(SrtPriorityRetry.quota(packetsToSend: 40) == 10)
    }

    @Test
    func livePacketClassification() {
        let audio = [UInt8](arrayLiteral: 0x47, 0x41, 0x01, 0x10) + Array(repeating: 0, count: 184)
        let video = [UInt8](arrayLiteral: 0x47, 0x01, 0x00, 0x30) + Array(repeating: 0, count: 184)
        let sound = audio.withUnsafeBytes { classifyLivePayload($0, keyframe: true) }
        let mixed = (audio + video).withUnsafeBytes { classifyLivePayload($0, keyframe: true) }
        let delta = video.withUnsafeBytes { classifyLivePayload($0, keyframe: false) }
        #expect(sound.audio && !sound.keyframe)
        #expect(mixed.audio && mixed.keyframe)
        #expect(!delta.audio && !delta.keyframe)
    }

    @Test
    func senderStartsWithNoKeyframeRetries() {
        let sender = SrtSender(streamId: nil, latency: 1000, experimental: true,
                               secondChance: true, priorityRetries: true)
        #expect(sender.keyframeRetryCount == 0)
        #expect(sender.secondChanceCount == 0)
    }
}
