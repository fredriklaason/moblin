import Foundation
import Network

func classifyLivePayload(_ bytes: UnsafeRawBufferPointer, keyframe: Bool) -> (audio: Bool, keyframe: Bool) {
    var audio = false
    var video = false
    for offset in stride(from: 0, to: bytes.count, by: 188) {
        guard offset + 188 <= bytes.count, bytes[offset] == 0x47, bytes[offset + 3] & 0x10 != 0 else {
            continue
        }
        let pid = Int(bytes[offset + 1] & 0x1F) << 8 | Int(bytes[offset + 2])
        audio = audio || pid == 0x101
        video = video || pid == 0x100
    }
    return (audio, keyframe && video)
}

struct KeyframeRecovery {
    let latencyMs: Int64
    let settled: Bool
    let hybrid: Bool
    var mediaRecovery = false
    private var lastDrops: Int32 = 0
    private var damaged = false
    private(set) var damageRequests = 0
    private(set) var immediateRequests = 0
    private(set) var deferredRequests = 0
    private var lastProgress: ContinuousClock.Instant?
    private var lastRequest: ContinuousClock.Instant?
    private var previousAck: UInt32?
    private var armedAt: ContinuousClock.Instant?
    private var settledSince: ContinuousClock.Instant?
    private var peakPendingMs: Int64 = 0

    init(latencyMs: Int64, settled: Bool = false, hybrid: Bool = false) {
        self.latencyMs = latencyMs
        self.settled = settled
        self.hybrid = hybrid
    }

    mutating func feedback(ack: UInt32, pendingMs: Int64, rttMs: Int64, now: ContinuousClock.Instant, drops: Int32 = 0) -> Bool {
        guard previousAck.map({ isSrtSnAcked(sn: $0, ackSn: ack) }) ?? true else {
            return false
        }
        let stalled = lastProgress.map { $0.duration(to: now) >= .milliseconds(300) } ?? false
        previousAck = ack
        lastProgress = now
        let stallPendingMs = max(300, latencyMs * 3 / 5)
        let atRisk = stalled && pendingMs >= stallPendingMs && pendingMs >= rttMs + 150
        if mediaRecovery {
            if drops > lastDrops || pendingMs >= latencyMs && pendingMs > rttMs + 100 {
                damaged = true
            }
            lastDrops = drops
            if damaged, !stalled, pendingMs + rttMs / 2 + 50 < latencyMs,
               lastRequest.map({ $0.duration(to: now) >= .seconds(1) }) ?? true
            {
                damageRequests += 1
                lastRequest = now
                damaged = false
                return true
            }
        }
        if hybrid {
            return hybridFeedback(atRisk: atRisk, stalled: stalled, stallPendingMs: stallPendingMs,
                                  pendingMs: pendingMs, rttMs: rttMs, now: now)
        }
        if !settled {
            guard atRisk, lastRequest.map({ $0.duration(to: now) >= .seconds(1) }) ?? true else {
                return false
            }
            lastRequest = now
            damaged = false
            return true
        }
        if atRisk, armedAt == nil {
            armedAt = now
            peakPendingMs = 0
        }
        if stalled, armedAt != nil {
            settledSince = now
        }
        guard let armedAt, let settledSince else {
            return false
        }
        peakPendingMs = max(peakPendingMs, pendingMs)
        let window = Duration.milliseconds(min(max(250, rttMs), 600))
        let steady = settledSince.duration(to: now) >= window
        let drained = pendingMs < stallPendingMs || pendingMs <= peakPendingMs / 2
        let deadline = armedAt.duration(to: now) >= .milliseconds(max(1500, min(latencyMs * 2, 3000)))
        let spaced = lastRequest.map { $0.duration(to: now) >= .seconds(2) } ?? true
        guard steady, drained || deadline, spaced else {
            return false
        }
        lastRequest = now
        self.armedAt = nil
        self.settledSince = nil
        return true
    }

    private mutating func hybridFeedback(atRisk: Bool, stalled: Bool, stallPendingMs: Int64, pendingMs: Int64,
                                         rttMs: Int64, now: ContinuousClock.Instant) -> Bool
    {
        let spaced = lastRequest.map { $0.duration(to: now) >= .seconds(2) } ?? true
        let headroom = pendingMs + rttMs + 100 <= latencyMs
        if atRisk, armedAt == nil {
            guard spaced else {
                return false
            }
            if headroom {
                lastRequest = now
                immediateRequests += 1
                return true
            }
            armedAt = now
            peakPendingMs = pendingMs
            return false
        }
        guard let armedAt else {
            return false
        }
        peakPendingMs = max(peakPendingMs, pendingMs)
        let drained = pendingMs < stallPendingMs || pendingMs <= peakPendingMs / 2
        let deadline = armedAt.duration(to: now) >= .milliseconds(max(150, min(rttMs, latencyMs / 3, 400)))
        guard !stalled, spaced, drained && headroom || deadline else {
            return false
        }
        lastRequest = now
        self.armedAt = nil
        deferredRequests += 1
        return true
    }
}

final class Stream: SrtlaDelegate, SrtSenderDelegate, @unchecked Sendable {
    private let keyframePacing = ProcessInfo.processInfo.environment["HARNESS_KEYFRAME_PACING"] == "1"
    private let secondChance = ProcessInfo.processInfo.environment["HARNESS_SECOND_CHANCE"] == "1"
    private let replay = ProcessInfo.processInfo.environment["HARNESS_RESUME_REPAIR"] == "1"
    private let sender: SrtSender
    private var recovery: KeyframeRecovery?
    private let mode: String
    private let implementation: SettingsStreamSrtlaImplementation
    private let workload: Workload
    private let live: Live?
    private var times: [Int]
    private var ended = false
    private var relays: [UUID: NWEndpoint] = [:]
    private var restarts: [UInt16: Int] = [:]
    private var initialSequence: Int?
    private var enqueued: [UInt64] = []
    private var drainAt = 0
    private var start = DispatchTime.now()
    private var next = 0
    private let timer = SimpleTimer(queue: srtlaClientQueue)
    private lazy var client = SrtlaClient(
        delegate: self, passThrough: false, mpegtsPacketsPerPacket: 7, packetPadding: false,
        networkInterfaceNames: [], connectionPriorities: .init(), srtImplementation: .moblin,
        srtlaImplementation: implementation,
        preferResponsiveLinks: ["failover", "retry", "repair", "guarded"].contains(mode),
        preferAlternateRetransmissions: ["retry", "repair", "guarded"].contains(mode),
        refreshRegistration: ProcessInfo.processInfo.environment["HARNESS_REFRESH"] == "1",
        recoverGroup: ProcessInfo.processInfo.environment["HARNESS_GROUP"] == "1",
        adaptiveRegistration: ProcessInfo.processInfo.environment["HARNESS_ADAPTIVE_REG"] == "1",
        rapidRegistration: ProcessInfo.processInfo.environment["HARNESS_RAPID_REG"] == "1",
        estimateLinkCapacity: live?.trackDelivery == true || ProcessInfo.processInfo.environment["HARNESS_LINK_REPLAY"] == "1",
        preferConfirmedRetransmissions: ["on": true, "off": false][
            ProcessInfo.processInfo.environment["HARNESS_CONFIRMED_RETRIES"] ?? "auto"
        ] ?? (secondChance && !replay ? false : nil),
        earlyFailover: ProcessInfo.processInfo.environment["HARNESS_EARLY_FAILOVER"] == "1",
        lowDelayRetries: ProcessInfo.processInfo.environment["HARNESS_LOW_DELAY_RETRIES"] == "1",
        adaptiveHealth: ProcessInfo.processInfo.environment["HARNESS_ADAPTIVE_HEALTH"] == "1",
        gradualRejoin: ProcessInfo.processInfo.environment["HARNESS_GRADUAL_REJOIN"] == "1"
    )

    init(workload: Workload, live: Live?, latency: UInt16, mode: String) {
        if ProcessInfo.processInfo.environment["HARNESS_HYBRID_KEYFRAMES"] == "1" {
            recovery = KeyframeRecovery(latencyMs: Int64(latency), hybrid: true)
        } else if ProcessInfo.processInfo.environment["HARNESS_SETTLED_KEYFRAMES"] == "1" {
            recovery = KeyframeRecovery(latencyMs: Int64(latency), settled: true)
        } else if ProcessInfo.processInfo.environment["HARNESS_RECOVERY_KEYFRAMES"] == "1" {
            recovery = KeyframeRecovery(latencyMs: Int64(latency))
            recovery?.mediaRecovery = ProcessInfo.processInfo.environment["HARNESS_MEDIA_RECOVERY"] == "1"
        }
        self.workload = workload
        self.live = live
        times = workload.times
        self.mode = mode
        implementation = mode == "experimental" ? .experimental : .classic
        sender = SrtSender(streamId: nil, latency: latency, experimental: false,
                           repairStalls: ["repair", "guarded"].contains(mode),
                           congestionAwareRepair: mode == "guarded",
                           retryHandshake: ProcessInfo.processInfo.environment["HARNESS_HANDSHAKE"] == "1",
                           bandwidthAware: ProcessInfo.processInfo.environment["HARNESS_PACED_REPLAY"] == "1",
                           capacityReplay: ProcessInfo.processInfo.environment["HARNESS_CAPACITY_REPLAY"] == "1",
                           secondChance: secondChance,
                           priorityRetries: ProcessInfo.processInfo.environment["HARNESS_PRIORITY_RETRIES"] == "1",
                           keyframePacing: keyframePacing,
                           paceBursts: ProcessInfo.processInfo.environment["HARNESS_PACE_BURSTS"] == "1",
                           adaptivePacing: ProcessInfo.processInfo.environment["HARNESS_ADAPTIVE_PACING"] == "1",
                           smoothDeadlines: ProcessInfo.processInfo.environment["HARNESS_SMOOTH_DEADLINES"] == "1",
                           pacingHoldBudgetMs: ProcessInfo.processInfo.environment["HARNESS_PACING_HOLD_MS"].flatMap(Int.init),
                           pacingDeadlineDrain: ProcessInfo.processInfo.environment["HARNESS_DEADLINE_DRAIN"] == "1",
                           pacingRateMultiplier: ProcessInfo.processInfo.environment["HARNESS_PACING_RATE"].flatMap(Double.init),
                           conditionalPacing: ProcessInfo.processInfo.environment["HARNESS_CONDITIONAL_PACING"] == "1")
        sender.delegate = self
    }

    func run(ports: [UInt16]) {
        let timeout: Double = ProcessInfo.processInfo.environment["HARNESS_RECOVERY"] == "1" ? 6 : 5
        if replay || secondChance {
            client.onRegistrationRefresh = { [weak self] link in
                guard let self else { return }
                sender.repairAfterRegistration(now: .now, link: link, retryOnly: !replay)
            }
        }
        client.start(uri: "srtla://127.0.0.1:\(ports[0])", timeout: timeout, dnsLookupStrategy: .system)
        for port in ports {
            let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .init(rawValue: port)!)
            let id = UUID()
            relays[id] = endpoint
            client.addMoblink(endpoint: endpoint, id: id, name: "Link \(port)")
        }
    }

    private var handshakeStart = ContinuousClock.now

    func srtlaReady(client _: SrtlaClient, port _: UInt16) {
        handshakeStart = .now
        sender.start()
    }
    func srtlaReceivedPacket(client _: SrtlaClient, packet: Data) {
        if recovery != nil, !ended, packet.count >= 20, !isSrtDataPacket(packet: packet),
           getSrtControlPacketType(packet: packet) == SrtPacketType.ack.rawValue
        {
            let now = ContinuousClock.now
            let pending = sender.oldestPendingPacketTime()?.duration(to: now).milliseconds ?? 0
            let ack = packet.getUInt32Be(offset: 16)
            let performance = stats()
            if recovery?.feedback(ack: ack, pendingMs: pending, rttMs: Int64(performance.msRtt),
                                  now: now, drops: performance.pktSndDropTotal) == true {
                live?.requestRecoveryKeyframe()
            }
        }
        sender.input(packet: packet)
    }

    func replayStats() -> [String: Int] {
        srtlaClientQueue.sync {
            let s = sender.replayStats
            return ["planned": s.planned, "released": s.released, "expired": s.expired,
                    "skipped": s.skipped, "cancelled": s.cancelled, "withheld": s.withheld]
        }
    }
    func srtSenderOutput(packet: Data) {
        if initialSequence == nil, !isSrtDataPacket(packet: packet), getSrtControlPacketType(packet: packet) == 0 {
            initialSequence = Int(packet.getUInt32Be(offset: 24))
        }
        client.handleLocalPacket(packet: packet)
    }

    func delivery(sequence: Int) throws -> (Int, UInt64, Int) {
        try srtlaClientQueue.sync {
            guard let initialSequence else { throw "Missing SRT handshake" }
            let index = sequence - initialSequence
            guard index >= 0 else { throw "Invalid sequence number" }
            if index >= times.count, ended { return (index, 0, 0) }
            guard index < enqueued.count else { throw "Unsent sequence number" }
            return (index, enqueued[index], times[index])
        }
    }

    func restartCounts(ports: [UInt16]) -> [Int] {
        srtlaClientQueue.sync { ports.map { restarts[$0, default: 0] } }
    }
    func moblinkStreamerDestinationAddress(address _: String, port _: UInt16) {}
    func moblinkStreamerRestartTunnel(relayId: UUID) {
        guard let endpoint = relays[relayId], case let .hostPort(_, port) = endpoint else { return }
        restarts[port.rawValue, default: 0] += 1
        logger.info("Restarting relay \(port)")
        client.removeMoblink(endpoint: endpoint)
        client.addMoblink(endpoint: endpoint, id: relayId, name: "Link \(port)")
    }
    func srtSenderDisconnected() { srtlaError(message: "SRT disconnected") }
    func srtlaError(client _: SrtlaClient, message: String) {
        srtlaError(message: message)
    }

    func srtlaError(message: String) {
        logger.info(message)
        exit(2)
    }

    func srtSenderConnected() {
        start = .now()
        live?.start(
            client: client,
            stream: self,
            handshakeMs: Double(handshakeStart.duration(to: .now).milliseconds),
            handshakeRetries: sender.handshakeRetries,
            inductionMs: sender.inductionRtt.map { $0 * 1000 }
        )
        timer.startPeriodic(interval: 0.004) { self.tick() }
    }

    func sourceTimes() -> [Int] { srtlaClientQueue.sync { times } }

    func frame(_ bytes: Data, us: Int, keyframe: Bool) {
        let now = ContinuousClock.now
        bytes.withUnsafeBytes { buffer in
            for offset in stride(from: 0, to: buffer.count, by: 1316) {
                let part = UnsafeRawBufferPointer(rebasing: buffer[offset ..< min(offset + 1316, buffer.count)])
                times.append(us)
                enqueued.append(DispatchTime.now().uptimeNanoseconds)
                let packet = sender.newDataPacket(payload: part)
                if secondChance || keyframePacing {
                    let content = classifyLivePayload(part, keyframe: keyframe)
                    packet.containsKeyframe = content.keyframe
                    packet.containsAudio = content.audio
                }
                sender.enqueue(packet: packet, now: now)
            }
        }
        sender.send(now: now)
    }

    func endFrames() { ended = true }

    private func tick() {
        let now = ContinuousClock.now
        let ns = DispatchTime.now().uptimeNanoseconds
        let elapsed = Int((ns - start.uptimeNanoseconds) / 1000)
        while next < workload.times.count, workload.times[next] <= elapsed {
            var data = Data()
            if !workload.paced {
                data = Data(count: 188)
                data.setUInt32Be(value: 0x471F_FF10)
                data.setUInt32Be(value: UInt32(next), offset: 4)
                data.setInt64Be(value: Int64(ns), offset: 8)
            }
            data.append(workload.payload(next))
            enqueued.append(ns)
            data.withUnsafeBytes { sender.enqueue(packet: sender.newDataPacket(payload: $0), now: now) }
            next += 1
        }
        if live == nil, next == workload.times.count { ended = true }
        if ended, elapsed >= drainAt {
            drainAt = elapsed + 4000
            var data = Data(count: 188)
            data.setUInt32Be(value: 0x471F_FF10)
            data.withUnsafeBytes { sender.enqueue(packet: sender.newDataPacket(payload: $0), now: now) }
        }
        sender.send(now: now)
    }

    func repairRequests() -> Int {
        srtlaClientQueue.sync { sender.repairRequests }
    }

    func repairSuppressed() -> Int {
        srtlaClientQueue.sync { sender.repairSuppressed }
    }

    func rejoinStats() -> [String: Int] {
        client.rejoinStats()
    }

    func keyframeRetryCount() -> Int {
        srtlaClientQueue.sync { sender.keyframeRetryCount }
    }

    func updatePacing(deliveredBps: Int64?, sendMbps: Double, pendingMs: Int64, rttMs: Double,
                      enabled: Bool) -> [String: Int] {
        srtlaClientQueue.sync {
            sender.updatePacing(deliveredBps: deliveredBps, sendMbps: sendMbps, pendingMs: pendingMs,
                                rttMs: rttMs, enabled: enabled)
            return sender.pacingStats
        }
    }

    func pacingStats() -> [String: Int] {
        srtlaClientQueue.sync { sender.pacingStats }
    }

    func secondChanceCount() -> Int {
        srtlaClientQueue.sync { sender.secondChanceCount }
    }

    func keyframeStats() -> [String: Int] {
        srtlaClientQueue.sync {
            ["immediate": recovery?.immediateRequests ?? 0, "deferred": recovery?.deferredRequests ?? 0,
             "damage": recovery?.damageRequests ?? 0]
        }
    }

    func pendingMs() -> Int64 {
        srtlaClientQueue.sync {
            sender.oldestPendingPacketTime()?.duration(to: .now).milliseconds ?? 0
        }
    }

    func stats() -> SrtPerformanceData { sender.getPerformanceData()! }
}
