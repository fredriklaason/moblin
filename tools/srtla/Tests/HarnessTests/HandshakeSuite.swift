import Foundation
@testable import Harness
import Testing

private final class HandshakeRecorder: SrtSenderDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var packets: [Data] = []
    private var connections = 0
    private var disconnections = 0

    func srtSenderConnected() {
        lock.withLock { connections += 1 }
    }

    func srtSenderDisconnected() {
        lock.withLock { disconnections += 1 }
    }

    func srtSenderOutput(packet: Data) {
        lock.withLock { packets.append(packet) }
    }

    var handshakes: [UInt32] {
        lock.withLock {
            packets.filter { $0.count >= 48 && $0[0] == 0x80 && $0[1] == 0 }.map { $0.getUInt32Be(offset: 36) }
        }
    }

    var connected: Int {
        lock.withLock { connections }
    }

    var disconnected: Int {
        lock.withLock { disconnections }
    }
}

private let induction: UInt32 = 1
private let conclusion: UInt32 = 0xFFFF_FFFF

private func handshakeResponse(type: UInt32) -> Data {
    var data = Data()
    for value: UInt32 in [0x8000_0000, 0, 0, 0, 5, 0, 0, 1500, 8192, type, 0x1234, 0x5678, 0, 0, 0, 0] {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }
    return data
}

private func makeSender(retry: Bool) -> (SrtSender, HandshakeRecorder) {
    let sender = SrtSender(streamId: nil, latency: 2000, experimental: false, retryHandshake: retry)
    let recorder = HandshakeRecorder()
    sender.delegate = recorder
    return (sender, recorder)
}

private func input(_ sender: SrtSender, type: UInt32) {
    srtlaClientQueue.sync { sender.input(packet: handshakeResponse(type: type)) }
}

private func wait(_ seconds: Double) async throws {
    try await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
    srtlaClientQueue.sync {}
}

struct HandshakeSuite {
    @Test
    func repeatedInductionDoesNotRestartConclusion() async throws {
        let (sender, recorder) = makeSender(retry: true)
        sender.start()
        input(sender, type: induction)
        input(sender, type: induction)
        input(sender, type: induction)
        #expect(recorder.handshakes == [induction, conclusion])
        try await wait(0.45)
        #expect(recorder.handshakes == [induction, conclusion, conclusion])
        input(sender, type: conclusion)
        #expect(recorder.connected == 1)
        sender.stop()
    }

    @Test
    func prematureConclusionDoesNotCancelInduction() async throws {
        let (sender, recorder) = makeSender(retry: true)
        sender.start()
        input(sender, type: conclusion)
        #expect(recorder.connected == 0)
        try await wait(0.45)
        #expect(recorder.handshakes == [induction, induction])
        input(sender, type: induction)
        input(sender, type: conclusion)
        #expect(recorder.connected == 1)
        sender.stop()
    }

    @Test(arguments: [true, false])
    func lateRepliesCannotRestartSender(retry: Bool) {
        let (sender, recorder) = makeSender(retry: retry)
        sender.start()
        input(sender, type: induction)
        input(sender, type: conclusion)
        input(sender, type: induction)
        input(sender, type: conclusion)
        sender.stop()
        input(sender, type: induction)
        input(sender, type: conclusion)
        #expect(recorder.handshakes == [induction, conclusion])
        #expect(recorder.connected == 1)
        #expect(recorder.disconnected == 1)
    }

    @Test
    func delayedInductionDoesNotExtendConnectionDeadline() async throws {
        let (sender, recorder) = makeSender(retry: true)
        sender.start()
        try await wait(2)
        input(sender, type: induction)
        try await wait(3.35)
        #expect(recorder.disconnected == 1)
        let count = recorder.handshakes.count
        input(sender, type: conclusion)
        try await wait(1.05)
        #expect(recorder.handshakes.count == count)
        #expect(recorder.connected == 0)
        #expect(recorder.disconnected == 1)
    }

    @Test
    func conclusionDelayUsesBoundedInductionTime() {
        #expect(SrtHandshakeRetryPolicy.delay(attempt: 0, inductionRtt: 0.02) == 0.25)
        #expect(SrtHandshakeRetryPolicy.delay(attempt: 0, inductionRtt: 0.19) == 0.38)
        #expect(SrtHandshakeRetryPolicy.delay(attempt: 0, inductionRtt: 0.8) == 0.5)
        #expect(SrtHandshakeRetryPolicy.delay(attempt: 1, inductionRtt: 0.02) == 0.5)
        #expect(SrtHandshakeRetryPolicy.delay(attempt: 2, inductionRtt: 0.02) == 1)
    }

    @Test
    func lostPeerStopsAtConnectionTimeout() async throws {
        let (sender, recorder) = makeSender(retry: true)
        sender.start()
        try await wait(5.4)
        #expect(recorder.disconnected == 1)
        #expect(recorder.handshakes.count == 7)
        #expect(recorder.handshakes.allSatisfy { $0 == induction })
        #expect(recorder.connected == 0)
    }

    @Test
    func retryScheduleIsBounded() {
        let delays = (0 ..< 20).map { SrtHandshakeRetryPolicy.delay(attempt: $0) }
        #expect(delays.prefix(3) == [0.25, 0.5, 1])
        #expect(delays.compactMap { $0 }.count == SrtHandshakeRetryPolicy.maximumAttempts)
        #expect(delays.compactMap { $0 }.allSatisfy { $0 <= 1 })
    }

    @Test
    func defaultSendsSingleInduction() async throws {
        let (sender, recorder) = makeSender(retry: false)
        sender.start()
        try await wait(0.9)
        #expect(recorder.handshakes == [induction])
        #expect(sender.handshakeRetries == 0)
        sender.stop()
    }

    @Test
    func lostInductionIsRetried() async throws {
        let (sender, recorder) = makeSender(retry: true)
        sender.start()
        try await wait(0.9)
        #expect(recorder.handshakes == [induction, induction, induction])
        sender.stop()
    }

    @Test
    func lostConclusionIsRetriedUntilConnected() async throws {
        let (sender, recorder) = makeSender(retry: true)
        sender.start()
        try await wait(0.05)
        input(sender, type: induction)
        try await wait(0.4)
        #expect(recorder.handshakes == [induction, conclusion, conclusion])
        input(sender, type: conclusion)
        input(sender, type: conclusion)
        input(sender, type: induction)
        let count = recorder.handshakes.count
        try await wait(0.8)
        #expect(recorder.handshakes.count == count)
        #expect(recorder.connected == 1)
        sender.stop()
    }

    @Test
    func stopCancelsRetries() async throws {
        let (sender, recorder) = makeSender(retry: true)
        sender.start()
        sender.stop()
        try await wait(0.6)
        #expect(recorder.handshakes == [induction])
        #expect(recorder.disconnected == 1)
    }
}
