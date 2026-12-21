// SRTLA is a bonding protocol on top of SRT.
// Designed by rationalsa for the BELABOX project.
// https://github.com/BELABOX/srtla

import Foundation
import Network

private let connectionReceiveBatchSize = 25

private enum State {
    case idle
    case socketConnecting
    case shouldSendRegisterRequest
    case waitForRegisterResponse
    case registered
}

private let windowDefault = 20
private let windowMinimum = 1
private let windowMaximum = 60
private let windowStableMinimum = 10
private let windowStableMaximum = 20
private let windowMultiply = 1000
private let windowDecrement = 100
private let windowIncrement = 30

protocol RemoteConnectionDelegate: AnyObject {
    func remoteConnectionOnSocketConnected(connection: RemoteConnection)
    func remoteConnectionOnRegNgp(connection: RemoteConnection)
    func remoteConnectionOnRegErr(connection: RemoteConnection)
    func remoteConnectionOnReg2(groupId: Data)
    func remoteConnectionOnRegistered(connection: RemoteConnection)
    func remoteConnectionPacketHandler(packet: Data)
    func remoteConnectionOnSrtAck(number: UInt32, sn: UInt32) -> Bool
    func remoteConnectionOnSrtNak(sn: UInt32)
    func remoteConnectionOnSrtlaAck(sn: UInt32)
    func remoteConnectionOnMoblinkReconnect(connection: RemoteConnection)
}

struct SrtlaLinkHealth {
    private var lastConfirmation: ContinuousClock.Instant
    private var losses = 0
    private var lastProbe: ContinuousClock.Instant?

    private let earlyFailover: Bool

    init(now: ContinuousClock.Instant, earlyFailover: Bool = false) {
        self.earlyFailover = earlyFailover
        lastConfirmation = now
    }

    mutating func confirm(now: ContinuousClock.Instant) {
        lastConfirmation = now
        losses = 0
    }

    mutating func recordLoss() {
        losses += 1
    }

    mutating func shouldProbe(now: ContinuousClock.Instant) -> Bool {
        if let lastProbe, lastProbe.duration(to: now) < .milliseconds(100) {
            return false
        }
        lastProbe = now
        return true
    }

    func isStalled(now: ContinuousClock.Instant, rtt: Int) -> Bool {
        if earlyFailover {
            return losses >= 3 && lastConfirmation.duration(to: now) >= .milliseconds(max(100, rtt + 50))
        }
        return losses >= 10 && lastConfirmation.duration(to: now) >= .milliseconds(max(100, 2 * rtt))
    }
}

struct SrtlaLinkEstimate: Equatable {
    var deliveredPps = 0.0
    var rttUs: UInt32 = 0
    var rttFloorUs: UInt32 = 0
    var inFlight = 0
    var window = 0
}

struct SrtlaLinkCapacity {
    private var rate = SrtAckRate()
    private var lastDelivery: ContinuousClock.Instant?
    private var rttFloor = SrtRttFloor()
    private var rttUs: UInt32 = 0

    mutating func recordDelivery(now: ContinuousClock.Instant) {
        if !isRecent(now: now) {
            rate = SrtAckRate()
        }
        lastDelivery = now
        rate.record(acknowledged: 1, now: now)
    }

    private func isRecent(now: ContinuousClock.Instant) -> Bool {
        guard let lastDelivery else {
            return false
        }
        return lastDelivery.duration(to: now) <= .microseconds(max(1_000_000, Int64(rttUs) * 3))
    }

    mutating func update(rttUs: UInt32, now: ContinuousClock.Instant) {
        self.rttUs = rttUs
        rttFloor.update(rttUs: rttUs, now: now)
    }

    func estimate(now: ContinuousClock.Instant, inFlight: Int, window: Int) -> SrtlaLinkEstimate {
        SrtlaLinkEstimate(deliveredPps: isRecent(now: now) ? rate.packetsPerSecond : 0,
                          rttUs: rttUs,
                          rttFloorUs: rttFloor.valueUs,
                          inFlight: inFlight,
                          window: window)
    }
}

struct SrtlaDeliveryRate {
    private struct Send {
        let sn: UInt32
        let bytes: Int
        let sentAt: ContinuousClock.Instant
    }

    private struct Delivery {
        let at: ContinuousClock.Instant
        let bytes: Int
    }

    private let windowMs: Int64 = 500
    private var pending: [UInt32: Send] = [:]
    private var sends: [Send] = []
    private var sendsHead = 0
    private var deliveries: [Delivery] = []
    private var deliveriesHead = 0
    private var deliveredBytes = 0
    private var start: ContinuousClock.Instant?
    private(set) var hasDelivered = false

    mutating func recordSend(sn: UInt32, bytes: Int, now: ContinuousClock.Instant, rttMs: Int) {
        if start == nil {
            start = now
        }
        let send = Send(sn: sn, bytes: bytes, sentAt: now)
        pending[sn] = send
        sends.append(send)
        expire(now: now, rttMs: rttMs)
    }

    @discardableResult
    mutating func recordAck(sn: UInt32, now: ContinuousClock.Instant) -> Bool {
        guard let send = pending.removeValue(forKey: sn) else {
            return false
        }
        hasDelivered = true
        deliveries.append(Delivery(at: now, bytes: send.bytes))
        deliveredBytes += send.bytes
        trimDeliveries(now: now)
        return true
    }

    mutating func deliveredBps(now: ContinuousClock.Instant, rttMs: Int) -> Int64? {
        expire(now: now, rttMs: rttMs)
        trimDeliveries(now: now)
        guard hasDelivered else {
            guard let age = oldestPendingAgeMs(now: now), age >= max(1000, 3 * Int64(rttMs)) else {
                return nil
            }
            return 0
        }
        guard let start else {
            return 0
        }
        let spanMs = max(100, min(windowMs, start.duration(to: now).milliseconds))
        return Int64(deliveredBytes) * 8 * 1000 / spanMs
    }

    private mutating func oldestPendingAgeMs(now: ContinuousClock.Instant) -> Int64? {
        skipSettledSends()
        guard sendsHead < sends.count else {
            return nil
        }
        return sends[sendsHead].sentAt.duration(to: now).milliseconds
    }

    private mutating func skipSettledSends() {
        while sendsHead < sends.count, pending[sends[sendsHead].sn]?.sentAt != sends[sendsHead].sentAt {
            sendsHead += 1
        }
        if sendsHead > 1024, sendsHead * 2 > sends.count {
            sends.removeFirst(sendsHead)
            sendsHead = 0
        }
    }

    private mutating func expire(now: ContinuousClock.Instant, rttMs: Int) {
        let horizonMs = max(2000, 4 * Int64(rttMs))
        skipSettledSends()
        while sendsHead < sends.count, sends.count - sendsHead > 8192
            || sends[sendsHead].sentAt.duration(to: now).milliseconds > horizonMs
        {
            let send = sends[sendsHead]
            if pending[send.sn]?.sentAt == send.sentAt {
                pending.removeValue(forKey: send.sn)
            }
            sendsHead += 1
            skipSettledSends()
        }
    }

    private mutating func trimDeliveries(now: ContinuousClock.Instant) {
        while deliveriesHead < deliveries.count,
              deliveries[deliveriesHead].at.duration(to: now).milliseconds >= windowMs
        {
            deliveredBytes -= deliveries[deliveriesHead].bytes
            deliveriesHead += 1
        }
        if deliveriesHead > 256, deliveriesHead * 2 > deliveries.count {
            deliveries.removeFirst(deliveriesHead)
            deliveriesHead = 0
        }
    }
}

struct SrtlaRegistrationRefresh {
    private var last: ContinuousClock.Instant?

    mutating func shouldSend(now: ContinuousClock.Instant, received: ContinuousClock.Instant,
                             rtt: Int, pending: Bool) -> Bool {
        let minimum = pending ? 350 : 1500
        guard received.duration(to: now) >= .milliseconds(max(minimum, 2 * rtt)) else {
            return false
        }
        if let last, last.duration(to: now) < .seconds(1) {
            return false
        }
        last = now
        return true
    }
}

struct SrtlaRegistrationStatus {
    private(set) var awaitingReply = false
    private(set) var rejected = false

    mutating func request() {
        awaitingReply = true
    }

    mutating func confirm() {
        awaitingReply = false
        rejected = false
    }

    mutating func reject() -> Bool {
        guard awaitingReply else {
            return false
        }
        awaitingReply = false
        rejected = true
        return true
    }
}

struct SrtlaAdaptiveRegistrationRefresh {
    private var last: ContinuousClock.Instant?
    private var episode: ContinuousClock.Instant?
    private var level = 0
    private let maximumLevel = 5
    private let maximumInterval = 4000
    private let flapWindow = Duration.seconds(10)
    private let rapid: Bool

    init(rapid: Bool = false) {
        self.rapid = rapid
    }

    func silence(rtt: Int, pending: Bool) -> Duration {
        if pending {
            .milliseconds(rapid && rtt >= 125 ? 100 : max(250, 2 * rtt + 50))
        } else {
            .milliseconds(max(1500, 1000 + 2 * rtt))
        }
    }

    func interval(rtt: Int) -> Duration {
        guard level > 0 else {
            return .zero
        }
        let base = max(300, rapid ? rtt + 100 : 2 * rtt)
        return .milliseconds(min(maximumInterval, base << (level - 1)))
    }

    private func cooldown(rtt: Int, received: ContinuousClock.Instant) -> Duration {
        if rapid && episode != received {
            return .milliseconds(max(300, rtt + 100))
        }
        return interval(rtt: rtt)
    }

    mutating func shouldSend(now: ContinuousClock.Instant, received: ContinuousClock.Instant,
                             rtt: Int, pending: Bool) -> Bool
    {
        if rapid, let last, last.duration(to: now) < cooldown(rtt: rtt, received: received) {
            return false
        }
        if episode != received {
            episode = received
            if let last, last.duration(to: now) < flapWindow {
                level = max(level - 1, 0)
            } else {
                level = 0
            }
        }
        guard received.duration(to: now) >= silence(rtt: rtt, pending: pending) else {
            return false
        }
        if let last, level > 0, last.duration(to: now) < interval(rtt: rtt) {
            return false
        }
        last = now
        level = min(level + 1, maximumLevel)
        return true
    }

    func nextCheck(now: ContinuousClock.Instant, received: ContinuousClock.Instant,
                   rtt: Int, pending: Bool) -> Duration
    {
        var deadline = received + silence(rtt: rtt, pending: pending)
        if let last, rapid || (level > 0 && episode == received) {
            deadline = max(deadline, last + cooldown(rtt: rtt, received: received))
        }
        var delay = now.duration(to: deadline)
        if !pending {
            delay = min(delay, .milliseconds(rapid ? 150 : 500))
        }
        return max(delay, .milliseconds(rapid ? 40 : 250))
    }
}

enum SrtlaLinkCondition: Equatable {
    case healthy
    case jittery
    case congested
    case dead
}

struct SrtlaAdaptiveLinkHealth {
    private var lastConfirmation: ContinuousClock.Instant
    private var lastProbe: ContinuousClock.Instant?
    private var smoothedRttMs = 0.0
    private var rttVarianceMs = 0.0
    private var rttFloorMs: Double?
    private var hasRtt = false
    private var lossRate = 0.0
    private let lossGain = 1.0 / 16

    init(now: ContinuousClock.Instant) {
        lastConfirmation = now
    }

    mutating func recordDelivery(now: ContinuousClock.Instant) {
        lastConfirmation = now
        lossRate *= 1 - lossGain
    }

    mutating func confirm(now: ContinuousClock.Instant) {
        lastConfirmation = now
    }

    mutating func recordLoss() {
        lossRate = lossRate * (1 - lossGain) + lossGain
    }

    mutating func recordRtt(ms: Int, now: ContinuousClock.Instant) {
        let sample = Double(max(ms, 0))
        lastConfirmation = now
        if hasRtt {
            rttVarianceMs = 0.75 * rttVarianceMs + 0.25 * abs(smoothedRttMs - sample)
            smoothedRttMs = 0.875 * smoothedRttMs + 0.125 * sample
        } else {
            smoothedRttMs = sample
            rttVarianceMs = sample / 2
            hasRtt = true
        }
        rttFloorMs = min(rttFloorMs ?? sample, sample)
    }

    var rttMs: Int {
        Int(smoothedRttMs)
    }

    var jitterMs: Int {
        Int(rttVarianceMs)
    }

    func silenceLimit() -> Duration {
        .milliseconds(Int(max(300, smoothedRttMs + 4 * rttVarianceMs + 100)))
    }

    func condition(now: ContinuousClock.Instant, inFlight: Int, window: Int) -> SrtlaLinkCondition {
        if inFlight > 0, lastConfirmation.duration(to: now) >= silenceLimit() {
            return .dead
        }
        let floor = rttFloorMs ?? smoothedRttMs
        let queued = hasRtt && smoothedRttMs > max(2 * floor, floor + 50)
        let full = window > 0 && inFlight >= window
        if lossRate >= 0.1 || (lossRate >= 0.02 && (queued || full)) || (full && queued) {
            return .congested
        }
        if hasRtt, rttVarianceMs >= max(40, smoothedRttMs / 2) || smoothedRttMs >= 500 {
            return .jittery
        }
        return .healthy
    }

    func adjustedScore(_ score: Int, condition: SrtlaLinkCondition) -> Int {
        guard score > 0 else {
            return score
        }
        switch condition {
        case .healthy:
            return score
        case .jittery:
            return max(1, score * 2 / 3)
        case .congested:
            return max(1, score / 3)
        case .dead:
            return 0
        }
    }

    mutating func shouldProbe(now: ContinuousClock.Instant) -> Bool {
        if let lastProbe, lastProbe.duration(to: now) < .milliseconds(100) {
            return false
        }
        lastProbe = now
        return true
    }
}

enum SrtlaRejoinTrigger {
    case stall
    case reregistration
}

struct SrtlaRejoinGate {
    private let probeFloor = 12
    private let stallPackets = 12
    private let baseEvidence = 3
    private let maximumFlaps = 3
    private let flapWindow = Duration.seconds(10)
    private let settleTime = Duration.seconds(3)
    private(set) var hasDelivered = false
    private var pendingSince: ContinuousClock.Instant?
    private var sentSinceDelivery = 0
    private var recoveringSince: ContinuousClock.Instant?
    private var lastTrigger: ContinuousClock.Instant?
    private(set) var flaps = 0
    private(set) var evidence = 0
    private var probes: [UInt32: ContinuousClock.Instant] = [:]
    private(set) var stats: [String: Int] = [:]

    var isRecovering: Bool {
        recoveringSince != nil
    }

    var budget: Int {
        probeFloor << min(max(evidence - flaps, 0), 4)
    }

    var outstandingProbes: Int {
        probes.count
    }

    private func stallLimit(rtt: Int) -> Duration {
        .milliseconds(max(400, 2 * rtt + 150))
    }

    private func probeExpiry(rtt: Int) -> Duration {
        .milliseconds(max(500, 2 * rtt + 250))
    }

    private mutating func count(_ key: String) {
        stats[key, default: 0] += 1
    }

    mutating func recordSend(sn: UInt32, now: ContinuousClock.Instant) {
        if pendingSince == nil {
            pendingSince = now
        }
        sentSinceDelivery += 1
        if recoveringSince != nil {
            probes[sn] = now
            count("probes")
        }
    }

    mutating func recordLoss(sn: UInt32) {
        probes.removeValue(forKey: sn)
    }

    mutating func recordAck(sns: [UInt32], now: ContinuousClock.Instant) {
        guard !sns.isEmpty else {
            return
        }
        hasDelivered = true
        pendingSince = nil
        sentSinceDelivery = 0
        guard let since = recoveringSince else {
            return
        }
        var fresh = false
        for sn in sns where probes.removeValue(forKey: sn) != nil {
            fresh = true
        }
        guard fresh else {
            return
        }
        evidence += 1
        count("evidence")
        if evidence >= baseEvidence + flaps || since.duration(to: now) >= settleTime {
            complete()
        }
    }

    mutating func resetFlight() {
        pendingSince = nil
        sentSinceDelivery = 0
        probes.removeAll()
    }

    mutating func noteRefresh(now: ContinuousClock.Instant) {
        guard recoveringSince == nil, sentSinceDelivery >= stallPackets else {
            return
        }
        trigger(.reregistration, now: now)
    }

    mutating func trigger(_ kind: SrtlaRejoinTrigger, now: ContinuousClock.Instant) {
        guard hasDelivered else {
            return
        }
        if let lastTrigger, lastTrigger.duration(to: now) < flapWindow {
            flaps = min(flaps + 1, maximumFlaps)
            count("flaps")
        } else {
            flaps = 0
        }
        lastTrigger = now
        recoveringSince = now
        evidence = 0
        probes.removeAll()
        count("activations")
        count(kind == .stall ? "stallActivations" : "reregistrationActivations")
    }

    mutating func isDeferred(now: ContinuousClock.Instant, rtt: Int) -> Bool {
        if recoveringSince == nil, hasDelivered, sentSinceDelivery >= stallPackets, let pendingSince,
           pendingSince.duration(to: now) >= stallLimit(rtt: rtt)
        {
            trigger(.stall, now: now)
        }
        guard let since = recoveringSince else {
            return false
        }
        if evidence > 0, since.duration(to: now) >= settleTime {
            complete()
            return false
        }
        if probes.count >= budget {
            let expiry = probeExpiry(rtt: rtt)
            probes = probes.filter { $0.value.duration(to: now) < expiry }
        }
        guard probes.count >= budget else {
            return false
        }
        count("deferredSelections")
        return true
    }

    private mutating func complete() {
        recoveringSince = nil
        probes.removeAll()
        count("completions")
    }
}

class RemoteConnection: @unchecked Sendable {
    var rejoin: SrtlaRejoinGate?
    var refreshRegistration = false
    var adaptiveRegistration = false
    var rapidRegistration = false
    var estimateCapacity = false
    var reconnectPolicy: SrtlaLinkReconnectPolicy?
    private var reconnectSchedule: SrtlaLinkReconnectSchedule?
    private var socketGeneration = SrtlaSocketGeneration()
    private var registrationGrant = SrtlaRegistrationGrant()
    private var capacity = SrtlaLinkCapacity()
    private var delivery = SrtlaDeliveryRate()
    private var registrationStatus = SrtlaRegistrationStatus()
    private var adaptiveRefresh = SrtlaAdaptiveRegistrationRefresh()
    private var refreshTimer: SimpleTimer?
    private var refresh = SrtlaRegistrationRefresh()
    var health: SrtlaLinkHealth?
    var adaptiveHealth: SrtlaAdaptiveLinkHealth?
    var type: NWInterface.InterfaceType?
    private var connection: NWConnection? {
        didSet {
            oldValue?.stateUpdateHandler = nil
            oldValue?.forceCancel()
        }
    }

    private var connectTimer = SimpleTimer(queue: srtlaClientQueue)
    private var keepaliveTimer = SimpleTimer(queue: srtlaClientQueue)
    private var latestReceivedTime = ContinuousClock.now
    private var packetsInFlight: Set<UInt32> = []
    private var windowSize: Int = 0
    private var hasFullGroupId: Bool = false
    private var groupId = Data()
    private var priority: Float
    private var state = State.idle {
        didSet {
            logger.debug("srtla: \(typeString): State \(oldValue) -> \(state)")
        }
    }

    private var keepAliveSendBaseTime = ContinuousClock.now
    var rtt: Int = 0
    let interface: NWInterface?
    private var dataPacketsToSend: [Data] = []
    private var totalDataSentByteCount: UInt64 = 0

    private var nullPacket: Data = {
        var packet = Data(count: MpegTsPacket.size)
        packet
            .setUInt32Be(value: (UInt32(MpegTsPacket.syncByte) << 24) | (UInt32(0x1FFF) << 8) |
                (UInt32(0x1) << 4))
        return packet
    }()

    private(set) var destinationHost: NWEndpoint.Host?
    private(set) var destinationPort: NWEndpoint.Port?
    private let mpegtsPacketsPerPacket: Int
    private let packetPadding: Bool
    var typeString: String {
        switch type {
        case .wifi:
            "WiFi"
        case .wiredEthernet:
            networkInterfaces.names[interface?.name ?? ""] ?? interface?.name ?? "Ethernet"
        case .cellular:
            "Cellular"
        default:
            relayName ?? "Any"
        }
    }

    let relayId: UUID?
    private let relayName: String?

    weak var delegate: (any RemoteConnectionDelegate)?
    private var networkInterfaces: SrtlaNetworkInterfaces

    init(
        type: NWInterface.InterfaceType?,
        mpegtsPacketsPerPacket: Int,
        packetPadding: Bool,
        interface: NWInterface?,
        networkInterfaces: SrtlaNetworkInterfaces,
        priority: Float,
        relayId: UUID? = nil,
        relayName: String? = nil
    ) {
        self.type = type
        self.mpegtsPacketsPerPacket = mpegtsPacketsPerPacket
        self.packetPadding = packetPadding
        self.interface = interface
        self.networkInterfaces = networkInterfaces
        self.priority = priority
        self.relayId = relayId
        self.relayName = relayName
    }

    deinit {
        logger.debug("srtla: \(typeString): deinit remote connection")
    }

    func setPriority(priority: Float) {
        self.priority = priority
    }

    func start(host: NWEndpoint.Host, port: NWEndpoint.Port) {
        destinationHost = host
        destinationPort = port
        startInternal()
    }

    private func startInternal() {
        guard state == .idle, let destinationHost, let destinationPort else {
            return
        }
        logger.info("srtla: \(typeString): Start with destination \(destinationHost):\(destinationPort)")
        let params = NWParameters(dtls: .none)
        params.prohibitExpensivePaths = false
        params.requiredInterface = interface
        let generation = socketGeneration.advance()
        let connection = NWConnection(host: destinationHost, port: destinationPort, using: params)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, self.socketGeneration.isCurrent(generation) else {
                return
            }
            self.handleStateUpdate(to: state)
        }
        connection.start(queue: srtlaClientQueue)
        receivePackets(connection: connection, generation: generation)
        state = .socketConnecting
    }

    func stop(reason: String) {
        let sent = sizeFormatter.string(fromByteCount: Int64(totalDataSentByteCount))
        logger.debug("srtla: \(typeString): Stop with reason: \(reason) (\(sent) sent)")
        _ = socketGeneration.advance()
        registrationGrant.revoke()
        reconnectSchedule = nil
        connection?.forceCancel()
        connection = nil
        cancelAllTimers()
        state = .idle
    }

    var isRegistered: Bool {
        state == .registered
    }

    var awaitingRegistration: Bool {
        registrationStatus.awaitingReply
    }

    func score() -> Int {
        let score = baseScore()
        guard let adaptiveHealth else {
            return score
        }
        return adaptiveHealth.adjustedScore(score, condition: linkCondition(now: .now))
    }

    func linkCondition(now: ContinuousClock.Instant) -> SrtlaLinkCondition {
        guard let adaptiveHealth else {
            return .healthy
        }
        return adaptiveHealth.condition(now: now,
                                        inFlight: packetsInFlight.count,
                                        window: windowSize / windowMultiply)
    }

    func isDead(now: ContinuousClock.Instant) -> Bool {
        adaptiveHealth != nil && linkCondition(now: now) == .dead
    }

    private func baseScore() -> Int {
        guard isRegistered, !adaptiveRegistration || !registrationStatus.rejected else {
            return -1
        }
        if type == nil {
            return 1
        } else if priority == 0 {
            return -1
        } else {
            let score = windowSize / (packetsInFlight.count + 1)
            if windowSize > windowStableMaximum * windowMultiply {
                return Int(Float(score) * priority)
            } else if windowSize > windowStableMinimum * windowMultiply {
                var factor = Float(windowSize - windowStableMinimum * windowMultiply)
                factor /= Float((windowStableMaximum - windowStableMinimum) * windowMultiply)
                let scaledPriority = 1 + (priority - 1) * factor
                return Int(Float(score) * scaledPriority)
            } else {
                return score
            }
        }
    }

    func isEnabled() -> Bool {
        priority > 0
    }

    func sendSrtPacket(packet: Data) {
        sendPacket(packet: packet)
    }

    func flushDataPackets() {
        if !dataPacketsToSend.isEmpty {
            sendDataPackets()
        }
    }

    func probeStalledLink() {
        if (adaptiveHealth?.shouldProbe(now: .now) ?? health?.shouldProbe(now: .now)) == true {
            sendSrtlaKeepalive()
        }
    }

    func probe() {
        groupId = Data.random(length: 256)
        sendSrtlaReg2()
    }

    func register(groupId: Data) {
        self.groupId = groupId
        hasFullGroupId = true
        if state == .shouldSendRegisterRequest {
            startRegistration()
        }
    }

    func sendSrtlaReg1(retry: Bool = false) {
        logger.debug("srtla: \(typeString): Sending reg 1 (create group)")
        if !retry {
            groupId = Data.random(length: 256)
        }
        var packet = createSrtlaPacket(type: .reg1, length: srtControlTypeSize + groupId.count)
        packet[srtControlTypeSize...] = groupId
        sendPacket(packet: packet)
    }

    func handleSrtAckSn(sn ackSn: UInt32) {
        packetsInFlight = packetsInFlight.filter { sn in !isSrtSnAcked(sn: sn, ackSn: ackSn) }
    }

    func handleSrtNakSn(sn: UInt32) -> Bool {
        if packetsInFlight.remove(sn) == nil {
            return false
        }
        health?.recordLoss()
        adaptiveHealth?.recordLoss()
        rejoin?.recordLoss(sn: sn)
        windowSize = max(windowSize - windowDecrement, windowMinimum * windowMultiply)
        return true
    }

    func rejoinDeferred(now: ContinuousClock.Instant) -> Bool {
        rejoin?.isDeferred(now: now, rtt: rtt) ?? false
    }

    func rejoinStats() -> [String: Int] {
        guard let rejoin else {
            return [:]
        }
        var stats = rejoin.stats
        stats["active"] = rejoin.isRecovering ? 1 : 0
        return stats
    }

    func isInFlight(sn: UInt32) -> Bool {
        packetsInFlight.contains(sn)
    }

    func handleSrtlaAckSn(sn: UInt32) {
        if packetsInFlight.remove(sn) != nil, packetsInFlight.count * windowMultiply > windowSize {
            windowSize += windowIncrement - 1
        }
        windowSize = min(windowSize + 1, windowMaximum * windowMultiply)
        if estimateCapacity {
            delivery.recordAck(sn: sn, now: .now)
        }
    }

    func deliveredBps(now: ContinuousClock.Instant) -> Int64? {
        guard estimateCapacity else {
            return nil
        }
        return delivery.deliveredBps(now: now, rttMs: rtt)
    }

    func capacityEstimate(now: ContinuousClock.Instant) -> SrtlaLinkEstimate? {
        guard estimateCapacity else {
            return nil
        }
        return capacity.estimate(now: now, inFlight: packetsInFlight.count, window: windowSize / windowMultiply)
    }

    func logStatistics() {
        guard state == .registered else {
            return
        }
        if type != nil {
            logger
                .debug(
                    """
                    srtla: \(typeString): Score: \(score()), In flight: \
                    \(packetsInFlight.count), Window size: \(windowSize), \
                    Priority: \(priority)
                    """
                )
        }
    }

    func getDataSentDelta() -> UInt64? {
        defer {
            totalDataSentByteCount = 0
        }
        guard state == .registered else {
            return nil
        }
        return totalDataSentByteCount
    }

    private func cancelAllTimers() {
        refreshTimer?.stop()
        refreshTimer = nil
        keepaliveTimer.stop()
        connectTimer.stop()
    }

    private func isMoblink() -> Bool {
        relayId != nil
    }

    private func handleStateUpdate(to state: NWConnection.State) {
        logger.debug("srtla: \(typeString): State change to \(state)")
        switch state {
        case .ready:
            cancelAllTimers()
            connectTimer.startSingleShot(timeout: reconnectSchedule?.timeout ?? 5) {
                self.reconnect(reason: "Connection timeout")
            }
            latestReceivedTime = .now
            registrationStatus.confirm()
            packetsInFlight.removeAll()
            rejoin?.resetFlight()
            totalDataSentByteCount = 0
            windowSize = windowDefault * windowMultiply
            if estimateCapacity {
                capacity = SrtlaLinkCapacity()
                delivery = SrtlaDeliveryRate()
            }
            if adaptiveHealth != nil {
                adaptiveHealth = SrtlaAdaptiveLinkHealth(now: .now)
            }
            if type == nil {
                self.state = .registered
                connectTimer.stop()
            } else if self.state == .shouldSendRegisterRequest || hasFullGroupId {
                startRegistration()
            } else {
                self.state = .shouldSendRegisterRequest
            }
            delegate?.remoteConnectionOnSocketConnected(connection: self)
        case .failed:
            reconnect(reason: "Connection failed")
        default:
            break
        }
    }

    private func reconnect(reason: String) {
        if isMoblink() {
            delegate?.remoteConnectionOnMoblinkReconnect(connection: self)
        } else {
            stop(reason: reason)
            reconnectSchedule = reconnectPolicy?.socketRebuilt()
            startInternal()
        }
    }

    private func receivePackets(connection: NWConnection, generation: UInt64) {
        connection.batch {
            for index in 0 ..< connectionReceiveBatchSize {
                connection.receiveMessage { [weak self] packet, _, _, error in
                    guard let self, self.socketGeneration.isCurrent(generation) else {
                        return
                    }
                    if let packet, !packet.isEmpty {
                        self.handlePacketFromClient(packet: packet)
                    }
                    guard index == connectionReceiveBatchSize - 1 else {
                        return
                    }
                    if let error {
                        logger.info("srtla: \(self.typeString): Receive \(error)")
                        return
                    }
                    self.receivePackets(connection: connection, generation: generation)
                }
            }
        }
    }

    private func sendPacket(packet: Data) {
        if isSrtDataPacket(packet: packet) {
            let sn = getSrtSequenceNumber(packet: packet)
            packetsInFlight.insert(sn)
            rejoin?.recordSend(sn: sn, now: .now)
            if estimateCapacity, !isSrtRetransmittedDataPacket(packet: packet) {
                delivery.recordSend(sn: sn, bytes: packet.count, now: .now, rttMs: rtt)
            }
            var numberOfMpegTsPackets = (packet.count - 16) / MpegTsPacket.size
            if packetPadding, numberOfMpegTsPackets < mpegtsPacketsPerPacket {
                var paddedPacket = packet
                while numberOfMpegTsPackets < mpegtsPacketsPerPacket {
                    paddedPacket.append(nullPacket)
                    numberOfMpegTsPackets += 1
                }
                sendDataPacketInternal(packet: paddedPacket)
                totalDataSentByteCount += UInt64(paddedPacket.count)
            } else {
                sendDataPacketInternal(packet: packet)
                totalDataSentByteCount += UInt64(packet.count)
            }
        } else {
            sendControlPacketInternal(packet: packet)
        }
    }

    private func sendControlPacketInternal(packet: Data) {
        connection?.send(content: packet, completion: .idempotent)
    }

    private func sendDataPacketInternal(packet: Data) {
        dataPacketsToSend.append(packet)
        if dataPacketsToSend.count > 15 {
            sendDataPackets()
        }
    }

    private func sendDataPackets() {
        connection?.batch {
            for packet in dataPacketsToSend {
                connection?.send(content: packet, completion: .idempotent)
            }
        }
        dataPacketsToSend.removeAll()
    }

    private func startRegistration() {
        sendSrtlaReg2()
        state = .waitForRegisterResponse
        if health != nil || adaptiveHealth != nil || adaptiveRegistration {
            resendSrtlaReg2(interval: 0.5)
        } else if let probeInterval = reconnectSchedule?.probeInterval {
            resendSrtlaReg2(interval: probeInterval)
        }
    }

    private func resendSrtlaReg2(interval: Double) {
        keepaliveTimer.startPeriodic(interval: interval) { [weak self] in
            guard let self, self.state == .waitForRegisterResponse else {
                return
            }
            self.sendSrtlaReg2()
        }
    }

    private func sendSrtlaReg2() {
        if hasFullGroupId {
            registrationStatus.request()
            registrationGrant.arm()
            if state == .registered {
                rejoin?.noteRefresh(now: .now)
            }
        }
        logger.debug("srtla: \(typeString): Sending reg 2 (register connection)")
        var packet = createSrtlaPacket(type: .reg2, length: srtControlTypeSize + groupId.count)
        packet[srtControlTypeSize...] = groupId
        sendPacket(packet: packet)
    }

    private func sendSrtlaKeepalive() {
        var packet = createSrtlaPacket(type: .keepalive, length: srtControlTypeSize + 8)
        packet.setInt64Be(value: getKeepAliveTime(), offset: srtControlTypeSize)
        sendPacket(packet: packet)
    }

    private func getKeepAliveTime() -> Int64 {
        keepAliveSendBaseTime.duration(to: .now).milliseconds
    }

    private func handleSrtAck(packet: Data) -> Bool {
        guard packet.count >= 20 else {
            return true
        }
        let number = packet.getUInt32Be(offset: 4)
        let sn = packet.getUInt32Be(offset: 16)
        return delegate?.remoteConnectionOnSrtAck(number: number, sn: sn) ?? true
    }

    private func handleSrtNak(packet: Data) {
        processSrtNak(packet: packet) { sn in
            self.delegate?.remoteConnectionOnSrtNak(sn: sn)
        }
    }

    private func handleSrtlaKeepalive(packet: Data) {
        guard packet.count >= 10 else {
            return
        }
        health?.confirm(now: .now)
        let sendTime = packet.getInt64Be(offset: srtControlTypeSize)
        rtt = Int((getKeepAliveTime() - sendTime).clamped(to: 0 ... 10000))
        if estimateCapacity {
            capacity.update(rttUs: UInt32(rtt) * 1000, now: .now)
        }
        adaptiveHealth?.recordRtt(ms: rtt, now: .now)
    }

    private func handleSrtlaAck(packet: Data) {
        guard packet.count >= 8, (packet.count % 4) == 0 else {
            return
        }
        registrationStatus.confirm()
        health?.confirm(now: .now)
        var delivered: [UInt32] = []
        for offset in stride(from: 4, to: packet.count, by: 4) {
            let sn = packet.getUInt32Be(offset: offset)
            if rejoin != nil, packetsInFlight.contains(sn) {
                delivered.append(sn)
            }
            if (estimateCapacity || adaptiveHealth != nil), packetsInFlight.contains(sn) {
                if estimateCapacity {
                    capacity.recordDelivery(now: .now)
                }
                adaptiveHealth?.recordDelivery(now: .now)
            }
            delegate?.remoteConnectionOnSrtlaAck(sn: sn)
        }
        rejoin?.recordAck(sns: delivered, now: .now)
    }

    private func handleSrtlaReg2(packet: Data) {
        logger.debug("srtla: \(typeString): Got reg 2 (group created)")
        guard packet.count == 258 else {
            logger.info("srtla: \(typeString): Wrong reg 2 packet length \(packet.count)")
            return
        }
        guard groupId.count == 256 else {
            return
        }
        let groupIdRange = 0 ..< groupId.count / 2
        guard packet.advanced(by: srtControlTypeSize)[groupIdRange] == groupId[groupIdRange] else {
            logger.info("srtla: \(typeString): Wrong group id in reg 2")
            return
        }
        delegate?.remoteConnectionOnReg2(groupId: packet.advanced(by: srtControlTypeSize))
    }

    private func handleSrtlaReg3() {
        logger.debug("srtla: \(typeString): Got reg 3 (connection registered)")
        guard registrationGrant.consume() else {
            logger.debug("srtla: \(typeString): Ignoring unsolicited reg 3")
            return
        }
        registrationStatus.confirm()
        if state == .registered {
            delegate?.remoteConnectionOnRegistered(connection: self)
            return
        }
        guard state == .waitForRegisterResponse else {
            return
        }
        state = .registered
        reconnectPolicy?.registered()
        reconnectSchedule = nil
        rejoin?.trigger(.reregistration, now: .now)
        health?.confirm(now: .now)
        adaptiveHealth?.confirm(now: .now)
        delegate?.remoteConnectionOnRegistered(connection: self)
        connectTimer.stop()
        if adaptiveRegistration {
            adaptiveRefresh = SrtlaAdaptiveRegistrationRefresh(rapid: rapidRegistration)
            refreshTimer = SimpleTimer(queue: srtlaClientQueue)
            scheduleAdaptiveRefresh()
        } else if refreshRegistration {
            refresh = SrtlaRegistrationRefresh()
            refreshTimer = SimpleTimer(queue: srtlaClientQueue)
            refreshTimer?.startPeriodic(interval: 0.25) { [weak self] in
                guard let self, self.state == .registered, self.hasFullGroupId else {
                    return
                }
                if self.refresh.shouldSend(now: .now, received: self.latestReceivedTime,
                                           rtt: self.rtt, pending: !self.packetsInFlight.isEmpty) {
                    self.sendSrtlaReg2()
                }
            }
        }
        keepaliveTimer.startPeriodic(interval: 1) {
            let now = ContinuousClock.now
            self.sendSrtlaKeepalive()
            if self.latestReceivedTime < now - .seconds(5) {
                self.reconnect(reason: "No packet received in 5 seconds")
            }
        }
    }

    private func scheduleAdaptiveRefresh() {
        let delay = adaptiveRefresh.nextCheck(now: .now, received: latestReceivedTime,
                                              rtt: rtt, pending: !packetsInFlight.isEmpty)
        refreshTimer?.startSingleShot(timeout: Double(delay.milliseconds) / 1000) { [weak self] in
            guard let self, self.state == .registered else {
                return
            }
            if self.hasFullGroupId,
               self.adaptiveRefresh.shouldSend(now: .now, received: self.latestReceivedTime,
                                               rtt: self.rtt,
                                               pending: !self.packetsInFlight.isEmpty)
            {
                self.sendSrtlaReg2()
            }
            self.scheduleAdaptiveRefresh()
        }
    }

    private func handleSrtlaRegErr() {
        logger.debug("srtla: \(typeString): Register error")
        delegate?.remoteConnectionOnRegErr(connection: self)
    }

    private func handleSrtlaRegNgp() {
        logger.debug("srtla: \(typeString): Register no group")
        delegate?.remoteConnectionOnRegNgp(connection: self)
    }

    private func handleSrtlaRegNak() {
        logger.debug("srtla: \(typeString): Register nak")
    }

    private func handleSrtlaControlPacket(type: SrtlaPacketType, packet: Data) {
        switch type {
        case .keepalive:
            handleSrtlaKeepalive(packet: packet)
        case .ack:
            handleSrtlaAck(packet: packet)
        case .reg1:
            logger.info("srtla: \(typeString): Received register 1 packet")
        case .reg2:
            handleSrtlaReg2(packet: packet)
        case .reg3:
            handleSrtlaReg3()
        case .regErr:
            registrationGrant.revoke()
            _ = registrationStatus.reject()
            handleSrtlaRegErr()
        case .regNgp:
            registrationGrant.revoke()
            if !hasFullGroupId || registrationStatus.reject() {
                handleSrtlaRegNgp()
            }
        case .regNak:
            _ = registrationStatus.reject()
            handleSrtlaRegNak()
        }
    }

    private func handleSrtControlPacket(type: SrtPacketType, packet: Data) -> Bool {
        guard packet.count >= 16 else {
            return true
        }
        switch type {
        case .ack:
            return handleSrtAck(packet: packet)
        case .nak:
            handleSrtNak(packet: packet)
            return true
        default:
            return true
        }
    }

    private func handleControlPacket(packet: Data) {
        let type = getSrtControlPacketType(packet: packet)
        if let type = SrtlaPacketType(rawValue: type) {
            if !adaptiveRegistration || (type != .regNgp && type != .regErr && type != .regNak) {
                latestReceivedTime = .now
            }
            handleSrtlaControlPacket(type: type, packet: packet)
        } else {
            latestReceivedTime = .now
            if let type = SrtPacketType(rawValue: type) {
                guard handleSrtControlPacket(type: type, packet: packet) else {
                    return
                }
            }
            delegate?.remoteConnectionPacketHandler(packet: packet)
        }
    }

    private func handleDataPacket(packet: Data) {
        delegate?.remoteConnectionPacketHandler(packet: packet)
    }

    private func handlePacketFromClient(packet: Data) {
        guard packet.count >= srtControlTypeSize else {
            logger.info("srtla: \(typeString): Packet too short (\(packet.count) bytes.")
            return
        }
        if isSrtDataPacket(packet: packet) {
            latestReceivedTime = .now
            handleDataPacket(packet: packet)
        } else {
            handleControlPacket(packet: packet)
        }
    }
}
