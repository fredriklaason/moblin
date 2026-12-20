@testable import Harness
import Testing

struct SurvivalSuite {
    @Test
    func backlogAloneDoesNotStopVideo() {
        var policy = SurvivalPolicy(audioFirst: true)
        _ = policy.update(bitrate: 250_000, pressure: 0.8, queue: 0.01, now: 1)
        #expect(policy.update(bitrate: 250_000, pressure: 0.8, queue: 0.01, now: 3) == .half)
    }

    @Test
    func ladderPreservesVideo() {
        var policy = SurvivalPolicy(audioFirst: false)
        _ = policy.update(bitrate: 250_000, pressure: 0.8, queue: 0.2, now: 1)
        #expect(policy.update(bitrate: 250_000, pressure: 0.8, queue: 0.2, now: 3) == .quarter)
    }

    @Test
    func waitsBeforeDroppingVideo() {
        var policy = SurvivalPolicy(audioFirst: true)
        _ = policy.update(bitrate: 250_000, pressure: 0.8, queue: 0.2, now: 1)
        #expect(policy.update(bitrate: 250_000, pressure: 0.8, queue: 0.2, now: 1.4) == .quarter)
    }

    @Test
    func fallsBackToAudio() {
        var policy = SurvivalPolicy(audioFirst: true)
        _ = policy.update(bitrate: 250_000, pressure: 0.8, queue: 0.2, now: 1)
        #expect(policy.update(bitrate: 250_000, pressure: 0.8, queue: 0.2, now: 2) == .audio)
    }

    @Test
    func retriesVideoDuringSustainedCongestion() {
        var policy = SurvivalPolicy(audioFirst: true)
        _ = policy.update(bitrate: 250_000, pressure: 0.8, queue: 0.2, now: 1)
        _ = policy.update(bitrate: 250_000, pressure: 0.8, queue: 0.2, now: 2)
        #expect(policy.update(bitrate: 250_000, pressure: 0.8, queue: 0.2, now: 6) == .quarter)
    }

    @Test
    func recoversInStages() {
        var policy = SurvivalPolicy(audioFirst: true)
        _ = policy.update(bitrate: 250_000, pressure: 0.8, queue: 0.2, now: 1)
        _ = policy.update(bitrate: 250_000, pressure: 0.8, queue: 0.2, now: 2)
        #expect(policy.update(bitrate: 250_000, pressure: 0.03, queue: 0.01, now: 3) == .quarter)
        _ = policy.update(bitrate: 370_000, pressure: 0.03, queue: 0.01, now: 3.2)
        #expect(policy.update(bitrate: 490_000, pressure: 0.03, queue: 0.01, now: 4) == .half)
        _ = policy.update(bitrate: 710_000, pressure: 0.03, queue: 0.01, now: 4.2)
        #expect(policy.update(bitrate: 950_000, pressure: 0.03, queue: 0.01, now: 5) == .full)
    }

    @Test
    func preservesLegacyWireRequest() {
        #expect(VideoTier.full.request(bitrate: 4_500_000) == 4500)
    }

    @Test
    func signalsAudioOnly() {
        #expect(VideoTier.audio.request(bitrate: 250_000) == 0x0300_0000)
    }
}
