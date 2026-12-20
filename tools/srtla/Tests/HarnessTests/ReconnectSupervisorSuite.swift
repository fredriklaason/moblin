import Foundation
@testable import Harness
import Network
import Testing

private let start = ContinuousClock.now

private func disconnectedSupervisor(failures: Int) -> (SrtlaReconnectSupervisor, ContinuousClock.Instant) {
    var supervisor = SrtlaReconnectSupervisor()
    supervisor.start()
    var now = start
    for _ in 0 ..< failures - 1 {
        _ = supervisor.disconnected(now: now)
        now += .seconds(5)
        _ = supervisor.timerExpired(attempt: supervisor.attempt, now: now)
        supervisor.connected(now: now)
        now += .seconds(1)
    }
    return (supervisor, now)
}

private func waitingSupervisor() -> SrtlaReconnectSupervisor {
    var supervisor = SrtlaReconnectSupervisor()
    supervisor.start()
    supervisor.connected(now: start)
    _ = supervisor.disconnected(now: start + .seconds(30))
    return supervisor
}

struct EarliestDelayCase: CustomTestStringConvertible, Sendable {
    let failures: Int
    let delay: Double

    var testDescription: String {
        "\(failures) failures -> \(delay) s"
    }
}

struct ProbeResponseCase: CustomTestStringConvertible, Sendable {
    let name: String
    let packet: Data
    let response: Bool

    var testDescription: String {
        name
    }
}

private func srtlaPacket(_ type: SrtlaPacketType) -> Data {
    createSrtlaPacket(type: type, length: 4)
}

private final class FakeTimer: SrtlaReconnectScheduling, @unchecked Sendable {
    var handler: (@Sendable () -> Void)?
    var delays: [Double] = []

    func schedule(after delay: Double, handler: @escaping @Sendable () -> Void) {
        delays.append(delay)
        self.handler = handler
    }

    func cancel() {
        handler = nil
    }

    func fire() {
        let handler = handler
        self.handler = nil
        handler?()
    }
}

private final class FakeProber: SrtlaReconnectProbing, @unchecked Sendable {
    var onResponse: (@Sendable (String) -> Void)?
    var started = 0
    var stopped = 0

    func start(onResponse: @escaping @Sendable (String) -> Void) {
        started += 1
        self.onResponse = onResponse
    }

    func stop() {
        stopped += 1
    }

    func respond() {
        onResponse?("WiFi")
    }
}

private final class Clock: @unchecked Sendable {
    var now = start
}

private final class Counter: @unchecked Sendable {
    var value = 0
}

private struct ReconnectorFixture {
    let queue = DispatchQueue(label: "reconnect-test")
    let timer = FakeTimer()
    let clock = Clock()
    let reconnects = Counter()
    let reconnector: SrtlaReconnector

    init() {
        let clock = clock
        reconnector = SrtlaReconnector(queue: queue, timer: timer, now: { clock.now })
        let reconnects = reconnects
        reconnector.onReconnect = { reconnects.value += 1 }
        queue.sync {
            reconnector.start()
            reconnector.connected()
        }
        clock.now += .seconds(30)
    }

    func flush() {
        queue.sync {}
    }
}

struct ReconnectSupervisorSuite {
    @Test(arguments: [
        EarliestDelayCase(failures: 0, delay: 0),
        EarliestDelayCase(failures: 1, delay: 0),
        EarliestDelayCase(failures: 2, delay: 0.5),
        EarliestDelayCase(failures: 3, delay: 1),
        EarliestDelayCase(failures: 4, delay: 2),
        EarliestDelayCase(failures: 5, delay: 4),
        EarliestDelayCase(failures: 6, delay: 5),
        EarliestDelayCase(failures: 100, delay: 5),
    ])
    func earliestDelayBacksOff(testCase: EarliestDelayCase) {
        #expect(srtlaReconnectEarliestDelay(failures: testCase.failures, maximum: 5) == testCase.delay)
    }

    @Test
    func probeIntervalsSettleAtOneSecond() {
        #expect([0, 1, 2, 9].map { srtlaReconnectProbeInterval(round: $0) } == [0.25, 0.5, 1, 1])
    }

    @Test(arguments: [
        ProbeResponseCase(name: "no group", packet: srtlaPacket(.regNgp), response: true),
        ProbeResponseCase(name: "register error", packet: srtlaPacket(.regErr), response: true),
        ProbeResponseCase(name: "register nak", packet: srtlaPacket(.regNak), response: true),
        ProbeResponseCase(name: "register 3", packet: srtlaPacket(.reg3), response: false),
        ProbeResponseCase(name: "keepalive", packet: srtlaPacket(.keepalive), response: false),
        ProbeResponseCase(name: "data", packet: Data([0x12, 0x11, 0, 0]), response: false),
        ProbeResponseCase(name: "short", packet: Data([0x92]), response: false),
    ])
    func recognizesProbeResponses(testCase: ProbeResponseCase) {
        #expect(isSrtlaReconnectProbeResponse(packet: testCase.packet) == testCase.response)
    }

    @Test
    func probeIsRegisterTwoWithFullGroupId() {
        let packet = createSrtlaReconnectProbe()
        #expect(packet.count == 258 && packet[0] == 0x92 && packet[1] == 0x01)
    }

    @Test
    func firstDisconnectProbesAndKeepsDefaultDeadline() {
        var supervisor = SrtlaReconnectSupervisor()
        supervisor.start()
        supervisor.connected(now: start)
        let action = supervisor.disconnected(now: start + .seconds(30))
        #expect(action == .wait(SrtlaReconnectWait(attempt: 2, probe: true, delay: 5)))
    }

    @Test
    func disconnectBeforeStartIsIgnored() {
        var supervisor = SrtlaReconnectSupervisor()
        #expect(supervisor.disconnected(now: start) == .none)
    }

    @Test
    func pathResponseReconnectsImmediatelyAfterStableSession() {
        var supervisor = waitingSupervisor()
        let action = supervisor.pathResponded(attempt: supervisor.attempt, now: start + .seconds(30.3))
        #expect(action == .reconnect(attempt: 2))
    }

    @Test
    func timerReconnectsAtDefaultDeadlineWithoutResponse() {
        var supervisor = waitingSupervisor()
        let action = supervisor.timerExpired(attempt: supervisor.attempt, now: start + .seconds(35))
        #expect(action == .reconnect(attempt: 2))
    }

    @Test
    func earlyTimerKeepsWaitingForRemainder() {
        var supervisor = waitingSupervisor()
        let action = supervisor.timerExpired(attempt: supervisor.attempt, now: start + .seconds(33))
        #expect(action == .wait(SrtlaReconnectWait(attempt: 2, probe: true, delay: 2)))
    }

    @Test
    func overlappingDisconnectDoesNotExtendWait() {
        var supervisor = waitingSupervisor()
        let action = supervisor.disconnected(now: start + .seconds(33))
        #expect(action == .none)
    }

    @Test
    func overlappingDisconnectKeepsOriginalDeadline() {
        var supervisor = waitingSupervisor()
        _ = supervisor.disconnected(now: start + .seconds(33))
        let action = supervisor.timerExpired(attempt: supervisor.attempt, now: start + .seconds(35))
        #expect(action == .reconnect(attempt: 2))
    }

    @Test
    func secondQuickFailureDelaysProbeReconnect() {
        var (supervisor, now) = disconnectedSupervisor(failures: 2)
        _ = supervisor.disconnected(now: now)
        let action = supervisor.pathResponded(attempt: supervisor.attempt, now: now + .milliseconds(125))
        #expect(action == .wait(SrtlaReconnectWait(attempt: supervisor.attempt, probe: false, delay: 0.375)))
    }

    @Test
    func respondedWaitReconnectsAtEarliest() {
        var (supervisor, now) = disconnectedSupervisor(failures: 2)
        _ = supervisor.disconnected(now: now)
        _ = supervisor.pathResponded(attempt: supervisor.attempt, now: now + .milliseconds(100))
        let action = supervisor.timerExpired(attempt: supervisor.attempt, now: now + .milliseconds(500))
        #expect(action == .reconnect(attempt: supervisor.attempt))
    }

    @Test
    func duplicateResponseIsIgnored() {
        var (supervisor, now) = disconnectedSupervisor(failures: 2)
        _ = supervisor.disconnected(now: now)
        _ = supervisor.pathResponded(attempt: supervisor.attempt, now: now + .milliseconds(100))
        let action = supervisor.pathResponded(attempt: supervisor.attempt, now: now + .milliseconds(200))
        #expect(action == .none)
    }

    @Test
    func repeatedExpiryFallsBackToDefaultReconnectWithoutProbing() {
        var (supervisor, now) = disconnectedSupervisor(failures: 6)
        let action = supervisor.disconnected(now: now)
        #expect(action == .wait(SrtlaReconnectWait(attempt: supervisor.attempt, probe: false, delay: 5)))
    }

    @Test
    func repeatedConnectFailuresCountAsQuickFailures() {
        var supervisor = SrtlaReconnectSupervisor()
        supervisor.start()
        for second in 0 ..< 3 {
            _ = supervisor.disconnected(now: start + .seconds(second * 5))
            _ = supervisor.timerExpired(attempt: supervisor.attempt, now: start + .seconds(second * 5 + 5))
        }
        #expect(supervisor.failures == 3)
    }

    @Test
    func stableSessionResetsBackoff() {
        var (supervisor, now) = disconnectedSupervisor(failures: 5)
        _ = supervisor.disconnected(now: now)
        _ = supervisor.timerExpired(attempt: supervisor.attempt, now: now + .seconds(5))
        supervisor.connected(now: now + .seconds(5))
        _ = supervisor.disconnected(now: now + .seconds(16))
        #expect(supervisor.failures == 1)
    }

    @Test
    func staleResponseFromPreviousOutageIsIgnored() {
        var (supervisor, now) = disconnectedSupervisor(failures: 2)
        let stale = supervisor.attempt - 1
        _ = supervisor.disconnected(now: now)
        let action = supervisor.pathResponded(attempt: stale, now: now + .seconds(1))
        #expect(action == .none)
    }

    @Test
    func staleTimerFromPreviousOutageIsIgnored() {
        var (supervisor, now) = disconnectedSupervisor(failures: 2)
        let previous = supervisor.attempt - 1
        _ = supervisor.disconnected(now: now)
        let action = supervisor.timerExpired(attempt: previous, now: now + .seconds(20))
        #expect(action == .none)
    }

    @Test
    func responseAfterReconnectIsIgnored() {
        var supervisor = waitingSupervisor()
        let attempt = supervisor.attempt
        _ = supervisor.timerExpired(attempt: attempt, now: start + .seconds(35))
        let action = supervisor.pathResponded(attempt: attempt, now: start + .seconds(35.1))
        #expect(action == .none)
    }

    @Test
    func responseAfterExplicitStopIsIgnored() {
        var supervisor = waitingSupervisor()
        let attempt = supervisor.attempt
        supervisor.stop()
        let action = supervisor.pathResponded(attempt: attempt, now: start + .seconds(31))
        #expect(action == .none)
    }

    @Test
    func timerAfterExplicitStopIsIgnored() {
        var supervisor = waitingSupervisor()
        let attempt = supervisor.attempt
        supervisor.stop()
        let action = supervisor.timerExpired(attempt: attempt, now: start + .seconds(40))
        #expect(action == .none)
    }

    @Test
    func disconnectAfterExplicitStopIsIgnored() {
        var supervisor = waitingSupervisor()
        supervisor.stop()
        #expect(supervisor.disconnected(now: start + .seconds(31)) == .none)
    }

    @Test
    func restartAfterStopClearsBackoff() {
        var (supervisor, now) = disconnectedSupervisor(failures: 5)
        supervisor.stop()
        supervisor.start()
        _ = supervisor.disconnected(now: now)
        #expect(supervisor.failures == 1)
    }

    @Test
    func startWhileReconnectingKeepsBackoff() {
        var (supervisor, now) = disconnectedSupervisor(failures: 3)
        supervisor.start()
        _ = supervisor.disconnected(now: now)
        #expect(supervisor.failures == 3)
    }

    @Test
    func externalStartWhileWaitingInvalidatesPendingTimer() {
        var supervisor = waitingSupervisor()
        let attempt = supervisor.attempt
        supervisor.start()
        let action = supervisor.timerExpired(attempt: attempt, now: start + .seconds(40))
        #expect(action == .none)
    }

    @Test
    func externalStartWhileWaitingKeepsBackoff() {
        var (supervisor, now) = disconnectedSupervisor(failures: 3)
        _ = supervisor.disconnected(now: now)
        supervisor.start()
        _ = supervisor.disconnected(now: now + .seconds(1))
        #expect(supervisor.failures == 4)
    }

    @Test
    func partialRejectionThenConfirmationKeepsGroup() {
        var expiry = SrtlaGroupExpiry<Int>()
        expiry.establish(now: start)
        _ = expiry.reject(path: 1, now: start + .seconds(3), registered: [1, 2])
        expiry.confirm()
        let expired = expiry.reject(path: 2, now: start + .seconds(4), registered: [1, 2])
        #expect(!expired)
    }

    @Test
    func reconnectorReconnectsOnceOnProbeResponse() {
        let fixture = ReconnectorFixture()
        let prober = FakeProber()
        _ = fixture.queue.sync { fixture.reconnector.disconnected(prober: prober) }
        prober.respond()
        prober.respond()
        fixture.flush()
        #expect(fixture.reconnects.value == 1)
    }

    @Test
    func reconnectorStopsProberAndTimerOnReconnect() {
        let fixture = ReconnectorFixture()
        let prober = FakeProber()
        _ = fixture.queue.sync { fixture.reconnector.disconnected(prober: prober) }
        prober.respond()
        fixture.flush()
        #expect(prober.stopped == 1 && fixture.timer.handler == nil)
    }

    @Test
    func reconnectorFallsBackToTimerWithoutResponse() {
        let fixture = ReconnectorFixture()
        _ = fixture.queue.sync { fixture.reconnector.disconnected(prober: FakeProber()) }
        fixture.clock.now += .seconds(5)
        fixture.queue.sync { fixture.timer.fire() }
        #expect(fixture.reconnects.value == 1)
    }

    @Test
    func reconnectorIgnoresOverlappingDisconnect() {
        let fixture = ReconnectorFixture()
        let second = FakeProber()
        _ = fixture.queue.sync { fixture.reconnector.disconnected(prober: FakeProber()) }
        let handled = fixture.queue.sync { fixture.reconnector.disconnected(prober: second) }
        #expect(!handled && second.started == 0)
    }

    @Test
    func reconnectorExplicitStopRacingQueuedResponse() {
        let fixture = ReconnectorFixture()
        let prober = FakeProber()
        _ = fixture.queue.sync { fixture.reconnector.disconnected(prober: prober) }
        fixture.queue.sync {
            prober.respond()
            fixture.reconnector.stop()
        }
        fixture.flush()
        #expect(fixture.reconnects.value == 0 && prober.stopped == 1)
    }

    @Test
    func reconnectorExplicitStopCancelsTimer() {
        let fixture = ReconnectorFixture()
        _ = fixture.queue.sync { fixture.reconnector.disconnected(prober: FakeProber()) }
        let handler = fixture.timer.handler
        fixture.queue.sync { fixture.reconnector.stop() }
        fixture.clock.now += .seconds(5)
        fixture.queue.sync { handler?() }
        #expect(fixture.reconnects.value == 0 && fixture.timer.handler == nil)
    }

    @Test
    func reconnectorStaleProberCallbackAfterNewOutageIsIgnored() {
        let fixture = ReconnectorFixture()
        let old = FakeProber()
        _ = fixture.queue.sync { fixture.reconnector.disconnected(prober: old) }
        fixture.clock.now += .seconds(5)
        fixture.queue.sync { fixture.timer.fire() }
        fixture.queue.sync { fixture.reconnector.start() }
        fixture.clock.now += .seconds(1)
        _ = fixture.queue.sync { fixture.reconnector.disconnected(prober: FakeProber()) }
        old.respond()
        fixture.flush()
        #expect(fixture.reconnects.value == 1)
    }

    @Test
    func reconnectorExternalRestartCancelsPendingReconnect() {
        let fixture = ReconnectorFixture()
        let prober = FakeProber()
        _ = fixture.queue.sync { fixture.reconnector.disconnected(prober: prober) }
        let handler = fixture.timer.handler
        fixture.queue.sync { fixture.reconnector.start() }
        prober.respond()
        fixture.clock.now += .seconds(5)
        fixture.queue.sync { handler?() }
        #expect(fixture.reconnects.value == 0 && prober.stopped == 1)
    }

    @Test
    func reconnectorDoesNotProbeAfterRepeatedExpiry() {
        let fixture = ReconnectorFixture()
        for _ in 0 ..< 5 {
            _ = fixture.queue.sync { fixture.reconnector.disconnected(prober: FakeProber()) }
            fixture.clock.now += .seconds(5)
            fixture.queue.sync { fixture.timer.fire() }
            fixture.queue.sync { fixture.reconnector.connected() }
            fixture.clock.now += .seconds(1)
        }
        let prober = FakeProber()
        _ = fixture.queue.sync { fixture.reconnector.disconnected(prober: prober) }
        #expect(prober.started == 0 && fixture.timer.delays.last == 5)
    }

    @Test
    func pathProberDetectsReceiverOverLoopback() async throws {
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, length) }
        }
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
        }
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let prober = SrtlaPathProber(host: "127.0.0.1",
                                     port: UInt16(bigEndian: address.sin_port),
                                     queue: DispatchQueue(label: "probe-test"))
        let answered = AsyncStream<String> { continuation in
            prober.start { continuation.yield($0) }
        }
        var buffer = [UInt8](repeating: 0, count: 2048)
        var peer = sockaddr_storage()
        var peerLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let count = withUnsafeMutablePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(socket, &buffer, buffer.count, 0, $0, &peerLength)
            }
        }
        try #require(count == 258 && buffer[0] == 0x92 && buffer[1] == 0x01)
        let reply: [UInt8] = [0x92, 0x11]
        _ = withUnsafePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(socket, reply, reply.count, 0, $0, peerLength)
            }
        }
        var iterator = answered.makeAsyncIterator()
        let name = await iterator.next()
        prober.stop()
        #expect(name == "Loopback")
    }
}

private final class TestSession: Sendable {}

@MainActor
struct ActiveSrtlaSessionSuite {
    @Test
    func queuedDisconnectFromReplacedSessionIsDiscarded() async {
        let session = ActiveSrtlaSession<TestSession>()
        let previous = TestSession()
        let current = TestSession()
        session.client = previous
        var observed: [String] = []
        session.deliver(from: previous) { observed.append("old") }
        session.client = current
        await withCheckedContinuation { done in
            session.deliver(from: current) {
                observed.append("current")
                done.resume()
            }
        }
        #expect(observed == ["current"])
    }

    @Test
    func queuedConnectionAfterStopIsDiscarded() async {
        let session = ActiveSrtlaSession<TestSession>()
        let client = TestSession()
        session.client = client
        var connected = false
        session.deliver(from: client) { connected = true }
        session.client = nil
        await withCheckedContinuation { done in
            DispatchQueue.main.async { done.resume() }
        }
        #expect(!connected)
    }
}
