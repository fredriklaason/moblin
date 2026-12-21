import Collections
import Foundation

private let srtDataPacketHeaderSize = 16
private let srtHandshakeVersion4: UInt32 = 4
private let srtHandshakeVersion5: UInt32 = 5
private let srtDestinationSocket: UInt32 = 0
private let srtMaximumTransmissionUnitSize: UInt32 = 1500
private let srtMaximumFlowWindowSizeInPackets: UInt32 = 8192
private let srtSocketId: UInt32 = .random(in: 1 ... UInt32.max)
private let srtIpUdpHeaderSize: UInt64 = 28

private class SrtClock {
    private let startTime = ContinuousClock.now

    func timestamp() -> UInt32 {
        timestamp(now: .now)
    }

    func timestamp(now: ContinuousClock.Instant) -> UInt32 {
        UInt32(truncatingIfNeeded: startTime.duration(to: now).microseconds)
    }
}

private func createCommonControlPacketHeader(type: ControlPacketType,
                                             typeSpecificInformation: UInt32,
                                             timestamp: UInt32,
                                             destinationSocketId: UInt32) -> Data
{
    let writer = ByteWriter()
    writer.writeUInt16(0x8000 | type.rawValue)
    writer.writeUInt16(0)
    writer.writeUInt32(typeSpecificInformation)
    writer.writeUInt32(timestamp)
    writer.writeUInt32(destinationSocketId)
    return writer.data
}

private class AckAckPacket {
    var data: Data

    init() {
        data = createCommonControlPacketHeader(type: .ackack,
                                               typeSpecificInformation: 0,
                                               timestamp: 0,
                                               destinationSocketId: 0)
        // SRT 1.4.2 needs this...
        data += Data(count: 4)
    }

    func update(ackNumber: UInt32, timestamp: UInt32) {
        data.withUnsafeMutableBytes { pointer in
            pointer.writeUInt32(ackNumber, offset: 4)
            pointer.writeUInt32(timestamp, offset: 8)
        }
    }

    func update(destinationSocketId: UInt32) {
        data.withUnsafeMutableBytes { pointer in
            pointer.writeUInt32(destinationSocketId, offset: 12)
        }
    }
}

private class KeepAlivePacket {
    var data: Data

    init() {
        data = createCommonControlPacketHeader(type: .keepAlive,
                                               typeSpecificInformation: 0,
                                               timestamp: 0,
                                               destinationSocketId: 0)
    }

    func update(timestamp: UInt32) {
        data.withUnsafeMutableBytes { pointer in
            pointer.writeUInt32(timestamp, offset: 8)
        }
    }

    func update(destinationSocketId: UInt32) {
        data.withUnsafeMutableBytes { pointer in
            pointer.writeUInt32(destinationSocketId, offset: 12)
        }
    }
}

private enum SrtSenderState {
    case connecting
    case connected
    case disconnected
}

private struct CommonControlPacketHeader {
    var controlType: ControlPacketType
    var typeSpecificInformation: UInt32
    // periphery:ignore
    var timestamp: UInt32
    // periphery:ignore
    private var destinationSrtSocketId: UInt32

    init(reader: ByteReader) throws {
        var value = try reader.readUInt16()
        value &= 0x7FFF
        guard let type = ControlPacketType(rawValue: value) else {
            throw "Unsupported packet type \(value)"
        }
        controlType = type
        _ = try reader.readUInt16()
        typeSpecificInformation = try reader.readUInt32()
        timestamp = try reader.readUInt32()
        destinationSrtSocketId = try reader.readUInt32()
    }
}

class SrtDataPacket {
    fileprivate var data: Data
    fileprivate var sequenceNumber: UInt32 = 0
    fileprivate var createdAt: ContinuousClock.Instant = .now
    fileprivate var retransmittedAt: ContinuousClock.Instant?
    fileprivate var secondChanceUsed = false
    fileprivate var secondChancePending = false
    var containsAudio: Bool = false
    var containsKeyframe: Bool = false

    init(payload: UnsafeRawBufferPointer) {
        let packetSize = srtDataPacketHeaderSize + payload.count
        let packetPointer = UnsafeMutableRawPointer.allocate(byteCount: packetSize, alignment: 8)
        data = Data(
            bytesNoCopy: packetPointer,
            count: packetSize,
            deallocator: .custom { pointer, _ in pointer.deallocate() }
        )
        packetPointer.advanced(by: srtDataPacketHeaderSize).copyMemory(
            from: payload.baseAddress!,
            byteCount: payload.count
        )
    }

    fileprivate func setHeader(sequenceNumber: UInt32,
                               now: ContinuousClock.Instant,
                               timestamp: UInt32,
                               destinationSrtSocketId: UInt32)
    {
        self.sequenceNumber = sequenceNumber
        createdAt = now
        data.withUnsafeMutableBytes { (pointer: UnsafeMutableRawBufferPointer) in
            pointer.writeUInt32(sequenceNumber, offset: 0)
            pointer.writeUInt32(0xE000_0001, offset: 4)
            pointer.writeUInt32(timestamp, offset: 8)
            pointer.writeUInt32(destinationSrtSocketId, offset: 12)
        }
    }

    fileprivate func setRetransmissionBit() {
        data[4] |= 0x4
    }
}

protocol SrtSenderDelegate: AnyObject {
    func srtSenderConnected()
    func srtSenderDisconnected()
    func srtSenderOutput(packet: Data)
}

private enum ControlPacketType: UInt16 {
    case handshake = 0
    case keepAlive = 1
    case ack = 2
    case nak = 3
    case shutdown = 5
    case ackack = 6
}

private enum HandshakeType: UInt32 {
    case conclusion = 0xFFFF_FFFF
    case induction = 0x0000_0001
}

enum SrtHandshakeRetryPolicy {
    static let maximumAttempts = 8

    static func delay(attempt: Int, inductionRtt: Double? = nil) -> Double? {
        guard attempt < maximumAttempts else {
            return nil
        }
        if attempt == 0, let inductionRtt {
            return min(0.5, max(0.25, 2 * inductionRtt))
        }
        return min(0.25 * Double(1 << min(attempt, 2)), 1)
    }
}

enum SrtSecondChanceEvidence {
    case stalledAck
    case registration
    case repeatedLoss
}

struct SrtSecondChanceCandidate {
    let sequenceNumber: UInt32
    let createdAt: ContinuousClock.Instant
    let retransmittedAt: ContinuousClock.Instant
}

struct SrtSecondChance {
    static let maximumBurst = 8.0
    static let refillPerSecond = 16.0
    static let maximumPerEvent = 4
    static let maximumScanned = 256
    static let minimumSinceRetryUs: Int64 = 30000
    static let deadlineMarginUs: Int64 = 30000
    private var credit = maximumBurst
    private var lastRefill: ContinuousClock.Instant?
    private(set) var triggers = 0
    private(set) var selected = 0

    static func isEligible(ageUs: Int64, sinceRetryUs: Int64, rttUs: UInt32, latencyMs: UInt16) -> Bool {
        let rtt = Int64(rttUs)
        guard rtt > 0 else {
            return false
        }
        guard sinceRetryUs >= max(minimumSinceRetryUs, rtt + rtt / 2) else {
            return false
        }
        let deadline = Int64(latencyMs) * 1000 - rtt / 2 - deadlineMarginUs
        return ageUs < deadline
    }

    mutating func select(evidence _: SrtSecondChanceEvidence,
                         candidates: some Sequence<SrtSecondChanceCandidate>,
                         now: ContinuousClock.Instant,
                         rttUs: UInt32,
                         latencyMs: UInt16) -> [UInt32]
    {
        refill(now: now)
        guard credit >= 1 else {
            return []
        }
        var result: [UInt32] = []
        for candidate in candidates.prefix(Self.maximumScanned) {
            guard result.count < Self.maximumPerEvent, credit >= 1 else {
                break
            }
            let ageUs = candidate.createdAt.duration(to: now).microseconds
            let sinceRetryUs = candidate.retransmittedAt.duration(to: now).microseconds
            guard Self.isEligible(ageUs: ageUs, sinceRetryUs: sinceRetryUs, rttUs: rttUs, latencyMs: latencyMs)
            else {
                continue
            }
            credit -= 1
            result.append(candidate.sequenceNumber)
        }
        if !result.isEmpty {
            triggers += 1
            selected += result.count
        }
        return result
    }

    private mutating func refill(now: ContinuousClock.Instant) {
        if let lastRefill {
            let elapsed = max(0, lastRefill.duration(to: now).seconds)
            credit = min(Self.maximumBurst, credit + elapsed * Self.refillPerSecond)
        }
        lastRefill = now
    }
}

struct SrtPriorityRetryCandidate {
    let sequenceNumber: UInt32
    let createdAt: ContinuousClock.Instant
    let retransmittedAt: ContinuousClock.Instant
    let isKeyframe: Bool
    let isAudio: Bool
}

struct SrtPriorityRetry {
    static let maximumBurst = 12.0
    static let refillPerSecond = 24.0
    static let maximumPerEvent = 6
    static let maximumNonKeyframePerEvent = 2
    static let maximumScanned = 1024
    static let minimumSinceRetryUs: Int64 = 30000
    static let maximumJitterAllowanceUs: Int64 = 50000
    static let deadlineMarginUs: Int64 = 30000
    static let sendShare = 4
    private var credit = maximumBurst
    private var lastRefill: ContinuousClock.Instant?
    private(set) var triggers = 0
    private(set) var selected = 0
    private(set) var selectedKeyframes = 0

    static func minimumSinceRetryUs(rttUs: UInt32) -> Int64 {
        let rtt = Int64(rttUs)
        return max(minimumSinceRetryUs, rtt + min(rtt / 2, maximumJitterAllowanceUs))
    }

    static func remainingUs(ageUs: Int64, rttUs: UInt32, latencyMs: UInt16) -> Int64 {
        Int64(latencyMs) * 1000 - Int64(rttUs) / 2 - deadlineMarginUs - ageUs
    }

    static func isEligible(ageUs: Int64, sinceRetryUs: Int64, rttUs: UInt32, latencyMs: UInt16) -> Bool {
        guard rttUs > 0 else {
            return false
        }
        guard sinceRetryUs >= minimumSinceRetryUs(rttUs: rttUs) else {
            return false
        }
        return remainingUs(ageUs: ageUs, rttUs: rttUs, latencyMs: latencyMs) > 0
    }

    static func quota(packetsToSend: Int) -> Int {
        max(1, packetsToSend / sendShare)
    }

    mutating func select(candidates: some Sequence<SrtPriorityRetryCandidate>,
                         now: ContinuousClock.Instant,
                         rttUs: UInt32,
                         latencyMs: UInt16) -> [UInt32]
    {
        refill(now: now)
        guard credit >= 1 else {
            return []
        }
        var ranked: [(rank: Int, remainingUs: Int64, candidate: SrtPriorityRetryCandidate)] = []
        for candidate in candidates.prefix(Self.maximumScanned) {
            let ageUs = candidate.createdAt.duration(to: now).microseconds
            let sinceRetryUs = candidate.retransmittedAt.duration(to: now).microseconds
            guard Self.isEligible(ageUs: ageUs, sinceRetryUs: sinceRetryUs, rttUs: rttUs, latencyMs: latencyMs)
            else {
                continue
            }
            let rank = candidate.isKeyframe ? 0 : candidate.isAudio ? 1 : 2
            ranked.append((rank, Self.remainingUs(ageUs: ageUs, rttUs: rttUs, latencyMs: latencyMs), candidate))
        }
        ranked.sort {
            $0.rank != $1.rank ? $0.rank < $1.rank : $0.remainingUs < $1.remainingUs
        }
        var result: [UInt32] = []
        var nonKeyframes = 0
        var keyframes = 0
        for entry in ranked {
            guard result.count < Self.maximumPerEvent, credit >= 1 else {
                break
            }
            if !entry.candidate.isKeyframe {
                guard nonKeyframes < Self.maximumNonKeyframePerEvent else {
                    break
                }
                nonKeyframes += 1
            } else {
                keyframes += 1
            }
            credit -= 1
            result.append(entry.candidate.sequenceNumber)
        }
        if !result.isEmpty {
            triggers += 1
            selected += result.count
            selectedKeyframes += keyframes
        }
        return result
    }

    private mutating func refill(now: ContinuousClock.Instant) {
        if let lastRefill {
            let elapsed = max(0, lastRefill.duration(to: now).seconds)
            credit = min(Self.maximumBurst, credit + elapsed * Self.refillPerSecond)
        }
        lastRefill = now
    }
}

struct SrtRegistrationRepair {
    private var last: ContinuousClock.Instant?

    mutating func window(now: ContinuousClock.Instant, lastFeedback: ContinuousClock.Instant,
                         rttUs: UInt32, latencyMs: UInt16) -> Range<Int64>?
    {
        let minimum = Int64(rttUs)
        let deadline = Int64(latencyMs) * 1000 - minimum / 2 - 30_000
        guard minimum > 0, minimum < deadline,
              lastFeedback.duration(to: now) >= .milliseconds(180),
              last.map({ $0.duration(to: now) >= .seconds(1) }) ?? true
        else {
            return nil
        }
        last = now
        return minimum ..< deadline
    }
}

struct SrtAckRate {
    private var start: ContinuousClock.Instant?
    private var count = 0
    private(set) var packetsPerSecond = 0.0

    mutating func record(acknowledged: Int, now: ContinuousClock.Instant) {
        guard let start else {
            self.start = now
            return
        }
        count += acknowledged
        let elapsed = start.duration(to: now).seconds
        guard elapsed >= 0.4 else {
            return
        }
        let rate = Double(count) / elapsed
        packetsPerSecond = packetsPerSecond == 0 ? rate : 0.6 * packetsPerSecond + 0.4 * rate
        self.start = now
        count = 0
    }
}

struct SrtReplayCandidate: Equatable {
    let sequenceNumber: UInt32
    let createdAt: ContinuousClock.Instant
}

struct SrtReplayStats: Equatable {
    var planned = 0
    var released = 0
    var expired = 0
    var skipped = 0
    var cancelled = 0
    var withheld = 0
}

struct SrtRttFloor {
    private var floorUs: UInt32 = 0
    private var nextFloorUs: UInt32 = 0
    private var windowStart = ContinuousClock.now

    var valueUs: UInt32 {
        floorUs
    }

    mutating func update(rttUs: UInt32, now: ContinuousClock.Instant) {
        guard rttUs > 0 else {
            return
        }
        floorUs = floorUs == 0 ? rttUs : min(floorUs, rttUs)
        nextFloorUs = nextFloorUs == 0 ? rttUs : min(nextFloorUs, rttUs)
        if windowStart.duration(to: now) >= .seconds(10) {
            floorUs = nextFloorUs
            nextFloorUs = rttUs
            self.windowStart = now
        }
    }
}

enum SrtReplayCapacity {
    static let minimumAckShare = 0.9
    static let maximumQueuedAgeUs: Int64 = 20000
    static let minimumRttInflationUs: Int64 = 40000

    static func hasSpare(offeredPps: Double,
                         ackedPps: Double,
                         queuedAgeUs: Int64?,
                         rttUs: UInt32,
                         rttFloorUs: UInt32) -> Bool
    {
        if let queuedAgeUs, queuedAgeUs >= maximumQueuedAgeUs {
            return false
        }
        guard offeredPps > 0, ackedPps >= minimumAckShare * offeredPps, rttFloorUs > 0, rttUs > 0 else {
            return false
        }
        let inflation = Int64(rttUs) - Int64(rttFloorUs)
        return inflation < max(minimumRttInflationUs, Int64(rttFloorUs) / 2)
    }
}

enum SrtLinkReplayCapacity {
    static func hasSpare(link: SrtlaLinkEstimate) -> Bool {
        guard link.deliveredPps > 0, link.rttUs > 0, link.rttFloorUs > 0, link.inFlight < link.window else {
            return false
        }
        let inflation = Int64(link.rttUs) - Int64(link.rttFloorUs)
        return inflation < max(SrtReplayCapacity.minimumRttInflationUs, Int64(link.rttFloorUs) / 2)
    }

    static func ratePps(link: SrtlaLinkEstimate) -> Double {
        guard link.rttUs > 0 else {
            return 0
        }
        let headroomPps = Double(max(0, link.window - link.inFlight)) * 1_000_000 / Double(link.rttUs)
        return min(link.deliveredPps, headroomPps)
    }
}

struct SrtPacedReplay {
    static let rateShare = 0.25
    static let maximumBurst = 8.0
    static let maximumPlanned = 128
    private var pending: Deque<SrtReplayCandidate> = []
    private var credit = 0.0
    private var lastRelease: ContinuousClock.Instant?
    private(set) var stats = SrtReplayStats()

    var isActive: Bool {
        !pending.isEmpty
    }

    mutating func start(candidates: [SrtReplayCandidate],
                        now: ContinuousClock.Instant,
                        link: SrtlaLinkEstimate? = nil)
    {
        cancel()
        pending = Deque(candidates.prefix(Self.maximumPlanned))
        stats.planned += pending.count
        credit = Self.maximumBurst
        if let link {
            credit = min(credit, Double(max(0, link.window - link.inFlight)))
        }
        lastRelease = now
    }

    mutating func cancel() {
        stats.cancelled += pending.count
        pending.removeAll()
    }

    mutating func release(now: ContinuousClock.Instant,
                          ratePps: Double,
                          rttUs: UInt32,
                          latencyMs: UInt16,
                          retransmitsQueued: Int,
                          queuedAgeUs: Int64?,
                          spareCapacity: Bool = true,
                          eligible: (UInt32) -> Bool) -> [UInt32]
    {
        guard !pending.isEmpty else {
            return []
        }
        let elapsedUs = max(0, lastRelease?.duration(to: now).microseconds ?? 0)
        lastRelease = now
        let earned = Double(elapsedUs) / 1_000_000 * max(0, ratePps) * Self.rateShare
        credit = min(Self.maximumBurst, credit + earned)
        let rtt = Int64(rttUs)
        let deadline = Int64(latencyMs) * 1000 - rtt / 2 - 30000
        while let first = pending.first, first.createdAt.duration(to: now).microseconds >= deadline {
            pending.removeFirst()
            stats.expired += 1
        }
        guard spareCapacity else {
            stats.withheld += pending.count
            pending.removeAll()
            return []
        }
        guard retransmitsQueued == 0, queuedAgeUs.map({ $0 < max(50000, rtt / 2) }) ?? true else {
            return []
        }
        var released: [UInt32] = []
        while credit >= 1, let candidate = pending.popFirst() {
            guard eligible(candidate.sequenceNumber) else {
                stats.skipped += 1
                continue
            }
            released.append(candidate.sequenceNumber)
            credit -= 1
        }
        stats.released += released.count
        return released
    }
}

struct SrtRepairPolicy {
    let latencyMs: UInt16

    func shouldRepair(ageUs: Int64, sinceRetryUs: Int64?, rttUs: UInt32) -> Bool {
        let rtt = Int64(rttUs)
        guard ageUs + rtt / 2 < 1000 * Int64(latencyMs) else {
            return false
        }
        if let sinceRetryUs {
            return sinceRetryUs >= max(80000, 2 * rtt)
        }
        return ageUs >= max(160000, 3 * rtt)
    }
}

enum SrtRepairDecision {
    case wait
    case repair
    case suppress
}

struct SrtRepairSignals {
    var probes = 0
    var sinceProbeUs: Int64?
    var recentNakLosses = 0
    var queuedAgeUs: Int64?
    var rttFloorUs: UInt32 = 0
}

struct SrtCongestionAwareRepairPolicy {
    let base: SrtRepairPolicy

    func decide(ageUs: Int64,
                sinceRetryUs: Int64?,
                rttUs: UInt32,
                signals: SrtRepairSignals) -> SrtRepairDecision
    {
        guard base.shouldRepair(ageUs: ageUs, sinceRetryUs: sinceRetryUs, rttUs: rttUs) else {
            return .wait
        }
        let rtt = Int64(rttUs)
        if signals.probes >= 2 {
            return .suppress
        }
        if let queuedAgeUs = signals.queuedAgeUs, queuedAgeUs >= max(50000, rtt / 2) {
            return .suppress
        }
        if sinceRetryUs == nil, signals.probes == 0 {
            return .repair
        }
        if let sinceProbeUs = signals.sinceProbeUs, sinceProbeUs < max(40000, rtt) {
            return .wait
        }
        if signals.recentNakLosses >= 8 {
            return .suppress
        }
        let rttFloor = Int64(signals.rttFloorUs)
        if rttFloor > 0, rtt > rttFloor * 3 / 2 + 30000 {
            return .suppress
        }
        return .repair
    }
}

final class SrtRepairMonitor {
    private let policy: SrtCongestionAwareRepairPolicy
    private var head: UInt32?
    private var probes = 0
    private(set) var suppressed = 0
    private var repairSuppressedSequenceNumber: UInt32?
    private var latestRepairProbeTime: ContinuousClock.Instant?
    private var nakLossesWindowStart = ContinuousClock.now
    private var nakLossesInWindow = 0
    private var nakLossesInPreviousWindow = 0
    private var rttFloor = SrtRttFloor()

    init(base: SrtRepairPolicy) {
        policy = SrtCongestionAwareRepairPolicy(base: base)
    }

    func request(sn: UInt32,
                 now: ContinuousClock.Instant,
                 ageUs: Int64,
                 sinceRetryUs: Int64?,
                 rttUs: UInt32,
                 queuedAgeUs: Int64?) -> Bool
    {
        if head != sn {
            head = sn
            probes = 0
        }
        let signals = SrtRepairSignals(probes: probes,
                                       sinceProbeUs: latestRepairProbeTime?.duration(to: now).microseconds,
                                       recentNakLosses: recentNakLosses(now: now),
                                       queuedAgeUs: queuedAgeUs,
                                       rttFloorUs: rttFloor.valueUs)
        switch policy.decide(ageUs: ageUs, sinceRetryUs: sinceRetryUs, rttUs: rttUs, signals: signals) {
        case .repair:
            probes += 1
            latestRepairProbeTime = now
            return true
        case .suppress:
            if repairSuppressedSequenceNumber != sn {
                repairSuppressedSequenceNumber = sn
                suppressed += 1
            }
        case .wait:
            break
        }
        return false
    }

    private func recentNakLosses(now: ContinuousClock.Instant) -> Int {
        let elapsed = nakLossesWindowStart.duration(to: now)
        if elapsed >= .milliseconds(200) {
            return 0
        } else if elapsed >= .milliseconds(100) {
            return nakLossesInWindow
        } else {
            return nakLossesInWindow + nakLossesInPreviousWindow
        }
    }

    func updateNakLosses(count: Int, now: ContinuousClock.Instant) {
        let elapsed = nakLossesWindowStart.duration(to: now)
        if elapsed >= .milliseconds(100) {
            nakLossesInPreviousWindow = elapsed >= .milliseconds(200) ? 0 : nakLossesInWindow
            nakLossesInWindow = 0
            nakLossesWindowStart = now
        }
        nakLossesInWindow += count
    }

    func updateRttFloor(rttUs: UInt32, now: ContinuousClock.Instant) {
        rttFloor.update(rttUs: rttUs, now: now)
    }
}

struct SrtKeyframePacingStats: Equatable {
    var keyframes = 0
    var otherBursts = 0
    var heldTicks = 0
    var heldPackets = 0
    var deadlineReleases = 0
    var maxDelayMs = 0
    var rateKbps = 0
    var adaptive = false
    var adaptiveTicks = 0
    var linkLimitedTicks = 0
    var holdBudgetMs = 0
    var deliveredKbps = 0
    var retryKbps = 0
    var smooth = false
    var smoothReleases = 0
    var drain = false
    var drainReleases = 0
    var conditional = false
    var conditionalOpen = false
    var gateOpenings = 0
    var gateClosings = 0
    var stallClosings = 0
    var lateClosings = 0
    var gatedBursts = 0
    var bypassReleases = 0
    var healthyWindows = 0
    var shortWindows = 0
    var offeredKbps = 0
    var ackedKbps = 0

    var dictionary: [String: Int] {
        var dictionary = [
            "keyframes": keyframes,
            "otherBursts": otherBursts,
            "heldTicks": heldTicks,
            "heldPackets": heldPackets,
            "deadlineReleases": deadlineReleases,
            "maxDelayMs": maxDelayMs,
            "rateKbps": rateKbps,
        ]
        if adaptive {
            dictionary["adaptiveTicks"] = adaptiveTicks
            dictionary["linkLimitedTicks"] = linkLimitedTicks
            dictionary["holdBudgetMs"] = holdBudgetMs
            dictionary["deliveredKbps"] = deliveredKbps
            dictionary["retryKbps"] = retryKbps
        }
        if smooth {
            dictionary["smoothReleases"] = smoothReleases
        }
        if drain {
            dictionary["drainReleases"] = drainReleases
            dictionary["holdBudgetMs"] = holdBudgetMs
        }
        if conditional {
            dictionary["conditionalOpen"] = conditionalOpen ? 1 : 0
            dictionary["gateOpenings"] = gateOpenings
            dictionary["gateClosings"] = gateClosings
            dictionary["stallClosings"] = stallClosings
            dictionary["lateClosings"] = lateClosings
            dictionary["gatedBursts"] = gatedBursts
            dictionary["bypassReleases"] = bypassReleases
            dictionary["healthyWindows"] = healthyWindows
            dictionary["shortWindows"] = shortWindows
            dictionary["offeredKbps"] = offeredKbps
            dictionary["ackedKbps"] = ackedKbps
            dictionary["holdBudgetMs"] = holdBudgetMs
        }
        return dictionary
    }
}

struct SrtAdaptivePacing {
    static let minimumRateBps = 1_000_000.0
    static let starvationMargin = 1.15
    static let applicationLimitedShare = 0.85
    static let linkLimitedMultiplier = 1.2
    static let deadlineMarginUs: Int64 = 30000

    static func targetRateBps(deliveredBps: Int64?,
                              sendBps: Double,
                              offeredBps: Double,
                              retryBps: Double,
                              ceilingBps: Double) -> (rateBps: Double, linkLimited: Bool)
    {
        let floor = min(ceilingBps, max(minimumRateBps, starvationMargin * (offeredBps + retryBps)))
        guard let deliveredBps, deliveredBps > 0, sendBps > 0,
              Double(deliveredBps) < applicationLimitedShare * sendBps
        else {
            return (ceilingBps, false)
        }
        return (min(ceilingBps, max(floor, linkLimitedMultiplier * Double(deliveredBps))), true)
    }

    static func holdBudgetUs(latencyMs: UInt16, pendingMs: Int64, rttMs: Double, maximumUs: Int64) -> Int64 {
        let headroomUs = Int64(latencyMs) * 1000 - max(0, pendingMs) * 1000
            - Int64(max(0, rttMs) * 500) - deadlineMarginUs
        return min(maximumUs, max(0, headroomUs / 2))
    }
}

struct SrtPacingGate {
    static let windowUs: Int64 = 250_000
    static let smoothing = 0.5
    static let sustainableShare = 0.9
    static let shortageShare = 0.75
    static let healthyRetryShare = 0.1
    static let shortageRetryShare = 0.3
    static let openWindows = 4
    static let maximumOpenWindows = 16
    static let closeWindows = 2
    static let flapWindows = 10
    static let settledWindows = 40
    static let minimumStallUs: Int64 = 300_000
    private(set) var isOpen = false
    private var windowStart: ContinuousClock.Instant?
    private var lastEvaluation: ContinuousClock.Instant?
    private var lastProgress: ContinuousClock.Instant?
    private var offeredBytes = 0
    private var ackedBytes = 0
    private var retriedBytes = 0
    private var pendingAckedBytes = 0
    private(set) var offeredBps = 0.0
    private(set) var ackedBps = 0.0
    private var healthyStreak = 0
    private var shortStreak = 0
    private var openStreak = 0
    private var flaps = 0

    var requiredOpenWindows: Int {
        min(Self.maximumOpenWindows, Self.openWindows << min(flaps, 4))
    }

    static func stallUs(rttUs: UInt32, latencyMs: UInt16) -> Int64 {
        min(max(minimumStallUs, 3 * Int64(rttUs)), max(minimumStallUs, Int64(latencyMs) * 500))
    }

    mutating func offered(bytes: Int) {
        offeredBytes += bytes
    }

    mutating func acknowledged(bytes: Int) {
        pendingAckedBytes += bytes
    }

    mutating func retried(bytes: Int) {
        retriedBytes += bytes
    }

    mutating func evaluate(now: ContinuousClock.Instant,
                           inFlightAgeUs: Int64?,
                           rttUs: UInt32,
                           latencyMs: UInt16,
                           stats: inout SrtKeyframePacingStats)
    {
        if let lastEvaluation, now < lastEvaluation {
            return
        }
        lastEvaluation = now
        if pendingAckedBytes > 0 || inFlightAgeUs == nil {
            lastProgress = now
        }
        ackedBytes += pendingAckedBytes
        pendingAckedBytes = 0
        guard let windowStart else {
            self.windowStart = now
            lastProgress = now
            return
        }
        if isOpen, let inFlightAgeUs {
            if inFlightAgeUs > Int64(latencyMs) * 500 {
                close(stats: &stats)
                stats.lateClosings += 1
            } else if let lastProgress,
                      lastProgress.duration(to: now).microseconds > Self.stallUs(rttUs: rttUs, latencyMs: latencyMs)
            {
                close(stats: &stats)
                stats.stallClosings += 1
            }
        }
        let elapsedUs = windowStart.duration(to: now).microseconds
        guard elapsedUs >= Self.windowUs else {
            return
        }
        self.windowStart = now
        closeWindow(elapsedUs: elapsedUs, stats: &stats)
    }

    private mutating func closeWindow(elapsedUs: Int64, stats: inout SrtKeyframePacingStats) {
        defer {
            offeredBytes = 0
            ackedBytes = 0
            retriedBytes = 0
        }
        guard offeredBytes > 0 else {
            return
        }
        let seconds = Double(elapsedUs) / 1_000_000
        let offered = Double(8 * offeredBytes) / seconds
        let acked = Double(8 * ackedBytes) / seconds
        if offeredBps == 0 {
            offeredBps = offered
            ackedBps = acked
        } else {
            offeredBps += Self.smoothing * (offered - offeredBps)
            ackedBps += Self.smoothing * (acked - ackedBps)
        }
        let retryShare = Double(retriedBytes) / Double(offeredBytes)
        stats.offeredKbps = Int(offeredBps / 1000)
        stats.ackedKbps = Int(ackedBps / 1000)
        if ackedBps < Self.shortageShare * offeredBps || retryShare > Self.shortageRetryShare {
            stats.shortWindows += 1
            healthyStreak = 0
            shortStreak += 1
            if isOpen, shortStreak >= Self.closeWindows {
                close(stats: &stats)
            }
        } else if ackedBps >= Self.sustainableShare * offeredBps, retryShare <= Self.healthyRetryShare {
            stats.healthyWindows += 1
            shortStreak = 0
            healthyStreak += 1
            if !isOpen, healthyStreak >= requiredOpenWindows {
                isOpen = true
                openStreak = 0
                stats.gateOpenings += 1
                stats.conditionalOpen = true
            }
        } else {
            healthyStreak = 0
            shortStreak = 0
        }
        if isOpen {
            openStreak += 1
            if openStreak >= Self.settledWindows {
                flaps = 0
            }
        }
    }

    private mutating func close(stats: inout SrtKeyframePacingStats) {
        guard isOpen else {
            return
        }
        if openStreak < Self.flapWindows {
            flaps += 1
        }
        isOpen = false
        healthyStreak = 0
        shortStreak = 0
        stats.gateClosings += 1
        stats.conditionalOpen = false
    }
}

struct SrtKeyframePacer {
    static let minimumRateBps = 10_000_000.0
    static let offeredRateMultiplier = 1.5
    static let burstBytes = 32000.0
    static let maximumHoldUs: Int64 = 200_000
    static let deadlineDrainMultiplier = 1.0
    let holdBudgetUs: Int64
    private let paceBursts: Bool
    private let deadlineDrain: Bool
    private let rateMultiplier: Double
    private var drainTokens = 0.0
    private let latencyMs: UInt16
    private let adaptive: Bool
    private let smoothDeadlines: Bool
    private var smoothTokens = 0.0
    private var adaptiveRateBps: Double?
    private var adaptiveHoldBudgetUs: Int64?
    private var gate: SrtPacingGate?
    private var conditionalHoldBudgetUs: Int64?
    private var retransmittedBytes = 0
    private var lastAdaptiveUpdate: ContinuousClock.Instant?
    private var tokens = burstBytes
    private var lastRefill: ContinuousClock.Instant?
    private var offeredBps = 0.0
    private var offeredBytes = 0
    private var offeredStart: ContinuousClock.Instant?
    private(set) var queuedKeyframes = 0
    private(set) var queuedBytes = 0
    private(set) var isActive = false
    private var heldThrough: UInt32?
    private(set) var stats = SrtKeyframePacingStats()

    init(latencyMs: UInt16,
         paceBursts: Bool = false,
         adaptive: Bool = false,
         smoothDeadlines: Bool = false,
         holdBudgetMs: Int? = nil,
         deadlineDrain: Bool = false,
         rateMultiplier: Double? = nil,
         conditional: Bool = false)
    {
        gate = conditional ? SrtPacingGate() : nil
        self.rateMultiplier = max(1, rateMultiplier ?? Self.offeredRateMultiplier)
        self.paceBursts = paceBursts
        self.latencyMs = latencyMs
        self.adaptive = adaptive
        self.smoothDeadlines = smoothDeadlines
        self.deadlineDrain = deadlineDrain
        if let holdBudgetMs {
            holdBudgetUs = min(Int64(latencyMs) * 1000 / 2, Int64(min(Int(latencyMs), max(0, holdBudgetMs))) * 1000)
        } else {
            holdBudgetUs = min(Self.maximumHoldUs, Int64(latencyMs) * 1000 / 4)
        }
        stats.adaptive = adaptive
        stats.smooth = smoothDeadlines
        stats.drain = deadlineDrain
        stats.conditional = conditional
        if adaptive || deadlineDrain || conditional {
            stats.holdBudgetMs = Int(holdBudgetUs / 1000)
        }
    }

    var staticRateBps: Double {
        max(Self.minimumRateBps, rateMultiplier * offeredBps)
    }

    var rateBps: Double {
        guard let adaptiveRateBps else {
            return staticRateBps
        }
        return min(staticRateBps, adaptiveRateBps)
    }

    var currentHoldBudgetUs: Int64 {
        min(adaptiveHoldBudgetUs ?? holdBudgetUs, conditionalHoldBudgetUs ?? holdBudgetUs)
    }

    var isGateOpen: Bool {
        gate?.isOpen ?? true
    }

    mutating func acknowledged(bytes: Int) {
        gate?.acknowledged(bytes: bytes)
    }

    mutating func evaluateGate(now: ContinuousClock.Instant, inFlightAgeUs: Int64?, rttUs: UInt32) {
        guard var gate else {
            return
        }
        gate.evaluate(now: now, inFlightAgeUs: inFlightAgeUs, rttUs: rttUs, latencyMs: latencyMs, stats: &stats)
        self.gate = gate
        conditionalHoldBudgetUs = SrtAdaptivePacing.holdBudgetUs(latencyMs: latencyMs,
                                                                 pendingMs: (inFlightAgeUs ?? 0) / 1000,
                                                                 rttMs: Double(rttUs) / 1000,
                                                                 maximumUs: holdBudgetUs)
        stats.holdBudgetMs = Int(currentHoldBudgetUs / 1000)
    }

    func smoothRateBps(headAgeUs: Int64) -> Double {
        let remainingUs = currentHoldBudgetUs - headAgeUs
        guard remainingUs > 0 else {
            return 0
        }
        return max(0, Double(8 * queuedBytes) * 1_000_000 / Double(remainingUs) - rateBps)
    }

    mutating func update(deliveredBps: Int64?,
                         sendMbps: Double,
                         pendingMs: Int64,
                         rttMs: Double,
                         now: ContinuousClock.Instant,
                         enabled: Bool = true)
    {
        guard adaptive else {
            return
        }
        var retryBps = 0.0
        if let lastAdaptiveUpdate, lastAdaptiveUpdate < now {
            retryBps = Double(8 * retransmittedBytes) / lastAdaptiveUpdate.duration(to: now).seconds
        }
        lastAdaptiveUpdate = now
        retransmittedBytes = 0
        guard enabled else {
            adaptiveRateBps = nil
            adaptiveHoldBudgetUs = nil
            stats.adaptiveTicks += 1
            stats.rateKbps = Int(rateBps / 1000)
            stats.holdBudgetMs = Int(currentHoldBudgetUs / 1000)
            stats.deliveredKbps = Int(max(0, deliveredBps ?? 0) / 1000)
            stats.retryKbps = Int(retryBps / 1000)
            return
        }
        let target = SrtAdaptivePacing.targetRateBps(deliveredBps: deliveredBps,
                                                     sendBps: max(0, sendMbps) * 1_000_000,
                                                     offeredBps: offeredBps,
                                                     retryBps: retryBps,
                                                     ceilingBps: staticRateBps)
        adaptiveRateBps = target.rateBps
        adaptiveHoldBudgetUs = SrtAdaptivePacing.holdBudgetUs(latencyMs: latencyMs,
                                                              pendingMs: pendingMs,
                                                              rttMs: rttMs,
                                                              maximumUs: holdBudgetUs)
        stats.adaptiveTicks += 1
        if target.linkLimited {
            stats.linkLimitedTicks += 1
        }
        stats.rateKbps = Int(rateBps / 1000)
        stats.holdBudgetMs = Int(currentHoldBudgetUs / 1000)
        stats.deliveredKbps = Int(max(0, deliveredBps ?? 0) / 1000)
        stats.retryKbps = Int(retryBps / 1000)
    }

    mutating func enqueued(bytes: Int, keyframe: Bool, now: ContinuousClock.Instant) {
        queuedBytes += bytes
        gate?.offered(bytes: bytes)
        let wasActive = isActive
        if keyframe {
            queuedKeyframes += 1
            if !isActive {
                isActive = true
                stats.keyframes += 1
            }
        } else if paceBursts, !isActive, queuedBytes >= 64_000 {
            isActive = true
            stats.otherBursts += 1
        }
        if isActive, !wasActive, !isGateOpen {
            stats.gatedBursts += 1
        }
        guard let offeredStart else {
            self.offeredStart = now
            offeredBytes = bytes
            return
        }
        offeredBytes += bytes
        let elapsed = offeredStart.duration(to: now).seconds
        guard elapsed >= 0.5 else {
            return
        }
        let rate = Double(8 * offeredBytes) / elapsed
        offeredBps = offeredBps == 0 ? rate : 0.7 * offeredBps + 0.3 * rate
        self.offeredStart = now
        offeredBytes = 0
        stats.rateKbps = Int(rateBps / 1000)
    }

    mutating func dequeued(bytes: Int, keyframe: Bool) {
        queuedBytes = max(0, queuedBytes - bytes)
        if keyframe {
            queuedKeyframes = max(0, queuedKeyframes - 1)
        }
    }

    mutating func refill(now: ContinuousClock.Instant, headAgeUs: Int64? = nil) {
        if let lastRefill {
            guard lastRefill < now else {
                return
            }
            let seconds = lastRefill.duration(to: now).seconds
            tokens = min(Self.burstBytes, tokens + rateBps / 8 * seconds)
            if smoothDeadlines, isActive, let headAgeUs {
                smoothTokens = min(Self.burstBytes,
                                   smoothTokens + smoothRateBps(headAgeUs: headAgeUs) / 8 * seconds)
            }
            if deadlineDrain, isActive, let headAgeUs, headAgeUs >= currentHoldBudgetUs {
                drainTokens = min(Self.burstBytes,
                                  drainTokens + Self.deadlineDrainMultiplier * rateBps / 8 * seconds)
            }
        }
        lastRefill = now
        if isActive, queuedKeyframes == 0, Double(queuedBytes) <= Self.burstBytes {
            isActive = false
            heldThrough = nil
            smoothTokens = 0
            drainTokens = 0
        }
    }

    mutating func retransmitted(bytes: Int) {
        tokens = max(0, tokens - Double(bytes))
        gate?.retried(bytes: bytes)
        if adaptive {
            retransmittedBytes += bytes
        }
    }

    mutating func mayRelease(bytes: Int, ageUs: Int64, sequenceNumber: UInt32, queued: Int) -> Bool {
        guard isActive, isGateOpen else {
            if isActive {
                stats.bypassReleases += 1
            }
            tokens = max(0, tokens - Double(bytes))
            return true
        }
        if tokens >= Double(bytes) {
            tokens -= Double(bytes)
        } else if smoothDeadlines, smoothTokens >= Double(bytes), ageUs < currentHoldBudgetUs {
            smoothTokens -= Double(bytes)
            stats.smoothReleases += 1
        } else if deadlineDrain, ageUs >= currentHoldBudgetUs, ageUs < 2 * currentHoldBudgetUs {
            guard drainTokens >= Double(bytes) else {
                hold(sequenceNumber: sequenceNumber, queued: queued)
                return false
            }
            drainTokens -= Double(bytes)
            stats.drainReleases += 1
        } else if ageUs >= currentHoldBudgetUs {
            tokens = 0
            stats.deadlineReleases += 1
        } else {
            hold(sequenceNumber: sequenceNumber, queued: queued)
            return false
        }
        stats.maxDelayMs = max(stats.maxDelayMs, Int(ageUs / 1000))
        return true
    }

    private mutating func hold(sequenceNumber: UInt32, queued: Int) {
        let tail = sequenceNumber &+ UInt32(max(0, queued - 1))
        stats.heldTicks += 1
        if let heldThrough, Int32(bitPattern: heldThrough &- sequenceNumber) >= 0 {
            stats.heldPackets += max(0, Int(Int32(bitPattern: tail &- heldThrough)))
        } else {
            stats.heldPackets += queued
        }
        heldThrough = tail
    }
}

class SrtSender: @unchecked Sendable {
    weak var delegate: (any SrtSenderDelegate)?
    private var nextSequenceNumber: UInt32 = .random(in: 0 ..< 10000)
    private var peerDestinationSrtSocketId: UInt32 = 0
    private let streamId: String?
    private let experimental: Bool
    private var registrationRepair = SrtRegistrationRepair()
    private var pacedReplay = SrtPacedReplay()
    private var replayLink: SrtlaLinkEstimate?
    private let bandwidthAware: Bool
    private let capacityReplay: Bool
    private var replayRttFloor = SrtRttFloor()
    private var ackRate = SrtAckRate()
    var replayStats: SrtReplayStats { pacedReplay.stats }
    private let repairPolicy: SrtRepairPolicy?
    private let repairMonitor: SrtRepairMonitor?
    private(set) var repairRequests = 0
    var repairSuppressed: Int { repairMonitor?.suppressed ?? 0 }
    private var packetsToSend: Deque<SrtDataPacket> = []
    private var packetsInFlight: Deque<SrtDataPacket> = []
    private var packetsInFlightBySequenceNumber: [UInt32: SrtDataPacket] = [:]
    private var audioSequenceNumbersToRetransmit: OrderedSet<UInt32> = []
    private var videoSequenceNumbersToRetransmit: OrderedSet<UInt32> = []
    private var state: SrtSenderState = .connecting
    private var performanceData: Atomic<SrtPerformanceData> = .init(.zero)
    private var numberOfBytesSent: UInt64 = 0
    private var latestNumberOfBytesSentTime = ContinuousClock.now
    private var pktRetransTotal: Int32 = 0
    private var pktRecvNakTotal: Int32 = 0
    private var pktSndDropTotal: Int32 = 0
    private var rttUs: UInt32 = 0
    private var mbpsSendRate: Double = 0.0
    private var latestOutputPacketsTime = ContinuousClock.now
    private let ackAckPacket = AckAckPacket()
    private let keepAlivePacket = KeepAlivePacket()
    private let latency: UInt16
    private var latestReceivedPacketTime = ContinuousClock.now
    private let packetsInFlightDropThreshold: ContinuousClock.Duration
    private let packetsToSendDropThreshold: ContinuousClock.Duration
    private var clock = SrtClock()
    private let connectTimer = SimpleTimer(queue: srtlaClientQueue)
    private let retryHandshake: Bool
    private let handshakeRetryTimer = SimpleTimer(queue: srtlaClientQueue)
    private var handshakePacket: Data?
    private var challenge: (peer: UInt32, cookie: UInt32)?
    private var inductionSent: ContinuousClock.Instant?
    private(set) var inductionRtt: Double?
    private var handshakeAttempt = 0
    private(set) var handshakeRetries = 0
    private let secondChance: Bool
    private var secondChancePolicy = SrtSecondChance()
    private(set) var secondChanceCount = 0
    private let priorityRetries: Bool
    private var priorityRetryPolicy = SrtPriorityRetry()
    private var prioritySequenceNumbersToRetransmit: OrderedSet<UInt32> = []
    private(set) var keyframeRetryCount = 0
    private var keyframePacer: SrtKeyframePacer?
    private let conditionalPacing: Bool
    var pacingStats: [String: Int] {
        (keyframePacer?.stats ?? SrtKeyframePacingStats()).dictionary
    }

    init(streamId: String?,
         latency: UInt16,
         experimental: Bool,
         repairStalls: Bool = false,
         congestionAwareRepair: Bool = false,
         retryHandshake: Bool = false,
         bandwidthAware: Bool = false,
         capacityReplay: Bool = false,
         secondChance: Bool = false,
         priorityRetries: Bool = false,
         keyframePacing: Bool = false,
         paceBursts: Bool = false,
         adaptivePacing: Bool = false,
         smoothDeadlines: Bool = false,
         pacingHoldBudgetMs: Int? = nil,
         pacingDeadlineDrain: Bool = false,
         pacingRateMultiplier: Double? = nil,
         conditionalPacing: Bool = false)
    {
        self.conditionalPacing = conditionalPacing
        keyframePacer = keyframePacing || conditionalPacing
            ? SrtKeyframePacer(latencyMs: latency,
                               paceBursts: paceBursts || conditionalPacing,
                               adaptive: adaptivePacing,
                               smoothDeadlines: smoothDeadlines,
                               holdBudgetMs: pacingHoldBudgetMs,
                               deadlineDrain: pacingDeadlineDrain,
                               rateMultiplier: pacingRateMultiplier,
                               conditional: conditionalPacing)
            : nil
        self.secondChance = secondChance
        self.priorityRetries = priorityRetries
        self.capacityReplay = capacityReplay
        self.retryHandshake = retryHandshake
        self.bandwidthAware = bandwidthAware || capacityReplay
        let repairPolicy = repairStalls ? SrtRepairPolicy(latencyMs: latency) : nil
        self.repairPolicy = repairPolicy
        if let repairPolicy, congestionAwareRepair {
            repairMonitor = SrtRepairMonitor(base: repairPolicy)
        } else {
            repairMonitor = nil
        }
        self.streamId = streamId
        self.latency = latency
        self.experimental = experimental
        let latencyUs = 1000 * Int64(latency)
        if experimental {
            packetsInFlightDropThreshold = .microseconds(latencyUs * 2 / 3)
            packetsToSendDropThreshold = .microseconds(latencyUs * 4 / 5)
        } else {
            packetsInFlightDropThreshold = .microseconds(latencyUs * 3 / 2)
            packetsToSendDropThreshold = .microseconds(latencyUs * 5 / 4)
        }
    }

    func start() {
        srtlaClientQueue.async { [self] in
            clock = SrtClock()
            latestReceivedPacketTime = .now
            setState(state: .connecting)
            challenge = nil
            handshakeRetries = 0
            inductionRtt = nil
            inductionSent = retryHandshake ? .now : nil
            sendHandshake(packet: createInductionHandshakePacket())
            connectTimer.startSingleShot(timeout: 5) { [weak self] in
                self?.handleConnectTimeout()
            }
        }
    }

    func stop() {
        srtlaClientQueue.async {
            self.setDisconnected()
        }
    }

    func newDataPacket(payload: UnsafeRawBufferPointer) -> SrtDataPacket {
        SrtDataPacket(payload: payload)
    }

    func enqueue(packet: SrtDataPacket, now: ContinuousClock.Instant) {
        guard state == .connected else {
            return
        }
        packet.setHeader(sequenceNumber: getNextSequenceNumber(),
                         now: now,
                         timestamp: clock.timestamp(now: now),
                         destinationSrtSocketId: peerDestinationSrtSocketId)
        packetsToSend.append(packet)
        keyframePacer?.enqueued(bytes: packet.data.count, keyframe: packet.containsKeyframe, now: now)
    }

    func send(now: ContinuousClock.Instant) {
        guard state == .connected else {
            return
        }
        if let repairPolicy, let head = packetsInFlight.first, packetsInFlight.count > 1,
           numberOfPacketsToRetransmit() == 0,
           shouldRepair(head: head, policy: repairPolicy, now: now)
        {
            appendSequenceNumberToRetransmit(head.sequenceNumber)
            repairRequests += 1
        }
        if pacedReplay.isActive {
            releaseReplay(now: now)
        }
        outputPackets(now: now)
        dropOldPackets(now: now)
        checkIfConnected(now: now)
    }

    func input(packet: Data) {
        latestReceivedPacketTime = .now
        do {
            try handleControlPacket(packet: packet, now: latestReceivedPacketTime)
        } catch {
            logger.info("srt-sender: Input error: \(error)")
        }
    }

    func repairAfterRegistration(now: ContinuousClock.Instant,
                                 link: SrtlaLinkEstimate? = nil,
                                 retryOnly: Bool = false)
    {
        if state == .connected {
            trySecondChance(evidence: .registration, now: now)
        }
        guard !retryOnly, state == .connected, !packetsInFlight.isEmpty,
              let ages = registrationRepair.window(now: now, lastFeedback: latestReceivedPacketTime,
                                                   rttUs: rttUs, latencyMs: latency)
        else {
            return
        }
        if bandwidthAware || link != nil {
            replayLink = link
            let candidates = packetsInFlight.lazy
                .prefix { $0.createdAt.duration(to: now).microseconds >= ages.lowerBound }
                .filter { $0.retransmittedAt == nil && ages.contains($0.createdAt.duration(to: now).microseconds) }
                .prefix(SrtPacedReplay.maximumPlanned)
                .map { SrtReplayCandidate(sequenceNumber: $0.sequenceNumber, createdAt: $0.createdAt) }
            pacedReplay.start(candidates: Array(candidates), now: now, link: link)
            releaseReplay(now: now)
            return
        }
        let queued = numberOfPacketsToRetransmit()
        for packet in packetsInFlight {
            let age = packet.createdAt.duration(to: now).microseconds
            if age < ages.lowerBound || numberOfPacketsToRetransmit() >= 128 {
                break
            }
            if packet.retransmittedAt == nil, ages.contains(age) {
                appendSequenceNumberToRetransmit(packet.sequenceNumber)
            }
        }
        repairRequests += numberOfPacketsToRetransmit() - queued
    }

    private func releaseReplay(now: ContinuousClock.Instant) {
        let offeredPps = observedPacketRate()
        let queuedAgeUs = packetsToSend.first?.createdAt.duration(to: now).microseconds
        var spareCapacity = !capacityReplay || SrtReplayCapacity.hasSpare(offeredPps: offeredPps,
                                                                          ackedPps: ackRate.packetsPerSecond,
                                                                          queuedAgeUs: queuedAgeUs,
                                                                          rttUs: rttUs,
                                                                          rttFloorUs: replayRttFloor.valueUs)
        var ratePps = bandwidthAware ? min(offeredPps, ackRate.packetsPerSecond) : offeredPps
        if let replayLink {
            spareCapacity = spareCapacity && SrtLinkReplayCapacity.hasSpare(link: replayLink)
            ratePps = min(ratePps, SrtLinkReplayCapacity.ratePps(link: replayLink))
        }
        let released = pacedReplay.release(now: now,
                                           ratePps: ratePps,
                                           rttUs: rttUs,
                                           latencyMs: latency,
                                           retransmitsQueued: numberOfPacketsToRetransmit(),
                                           queuedAgeUs: queuedAgeUs,
                                           spareCapacity: spareCapacity)
        {
            guard let packet = packetsInFlightBySequenceNumber[$0] else { return false }
            return packet.retransmittedAt == nil
        }
        for sequenceNumber in released {
            appendSequenceNumberToRetransmit(sequenceNumber)
        }
        repairRequests += released.count
    }

    private func trySecondChance(evidence: SrtSecondChanceEvidence, now: ContinuousClock.Instant) {
        guard secondChance, !packetsInFlight.isEmpty else {
            return
        }
        if priorityRetries {
            tryPriorityRetry(now: now)
            return
        }
        let candidates = packetsInFlight.prefix(SrtSecondChance.maximumScanned).lazy
            .filter { [self] in
                !$0.secondChanceUsed && !isQueuedForRetransmission($0.sequenceNumber)
            }
            .compactMap { packet -> SrtSecondChanceCandidate? in
                guard let retransmittedAt = packet.retransmittedAt else {
                    return nil
                }
                return SrtSecondChanceCandidate(sequenceNumber: packet.sequenceNumber,
                                                createdAt: packet.createdAt,
                                                retransmittedAt: retransmittedAt)
            }
        let selected = secondChancePolicy.select(evidence: evidence,
                                                 candidates: candidates,
                                                 now: now,
                                                 rttUs: rttUs,
                                                 latencyMs: latency)
        for sequenceNumber in selected {
            guard let packet = packetsInFlightBySequenceNumber[sequenceNumber] else {
                continue
            }
            packet.secondChanceUsed = true
            appendSequenceNumberToRetransmit(sequenceNumber, extra: true)
        }
    }

    private func tryPriorityRetry(now: ContinuousClock.Instant) {
        let candidates = packetsInFlight.prefix(SrtPriorityRetry.maximumScanned).lazy
            .filter { [self] in
                !$0.secondChanceUsed && !isQueuedForRetransmission($0.sequenceNumber)
            }
            .compactMap { packet -> SrtPriorityRetryCandidate? in
                guard let retransmittedAt = packet.retransmittedAt else {
                    return nil
                }
                return SrtPriorityRetryCandidate(sequenceNumber: packet.sequenceNumber,
                                                 createdAt: packet.createdAt,
                                                 retransmittedAt: retransmittedAt,
                                                 isKeyframe: packet.containsKeyframe,
                                                 isAudio: packet.containsAudio)
            }
        let selected = priorityRetryPolicy.select(candidates: candidates,
                                                  now: now,
                                                  rttUs: rttUs,
                                                  latencyMs: latency)
        for sequenceNumber in selected {
            guard let packet = packetsInFlightBySequenceNumber[sequenceNumber] else {
                continue
            }
            packet.secondChanceUsed = true
            prioritySequenceNumbersToRetransmit.append(sequenceNumber)
        }
    }

    private func sendPriorityRetryIfNeeded(now: ContinuousClock.Instant) -> Bool {
        while !prioritySequenceNumbersToRetransmit.isEmpty {
            let sequenceNumber = prioritySequenceNumbersToRetransmit.removeFirst()
            guard let packet = packetsInFlightBySequenceNumber[sequenceNumber],
                  let retry = packet.retransmittedAt,
                  SrtPriorityRetry.isEligible(ageUs: packet.createdAt.duration(to: now).microseconds,
                                              sinceRetryUs: retry.duration(to: now).microseconds,
                                              rttUs: rttUs, latencyMs: latency)
            else {
                continue
            }
            packet.retransmittedAt = now
            packet.setRetransmissionBit()
            secondChanceCount += 1
            if packet.containsKeyframe {
                keyframeRetryCount += 1
            }
            pktRetransTotal += 1
            keyframePacer?.retransmitted(bytes: packet.data.count)
            outputPacket(packet: packet.data)
            return true
        }
        return false
    }

    private func isQueuedForRetransmission(_ sequenceNumber: UInt32) -> Bool {
        audioSequenceNumbersToRetransmit.contains(sequenceNumber)
            || videoSequenceNumbersToRetransmit.contains(sequenceNumber)
            || prioritySequenceNumbersToRetransmit.contains(sequenceNumber)
    }

    private func observedPacketRate() -> Double {
        guard let first = packetsInFlight.first?.createdAt,
              let last = packetsToSend.last?.createdAt ?? packetsInFlight.last?.createdAt
        else {
            return 0
        }
        let spanUs = first.duration(to: last).microseconds
        guard spanUs > 0 else {
            return 0
        }
        return Double(packetsInFlight.count + packetsToSend.count - 1) * 1_000_000 / Double(spanUs)
    }

    func updatePacing(deliveredBps: Int64?,
                      sendMbps: Double,
                      pendingMs: Int64,
                      rttMs: Double,
                      now: ContinuousClock.Instant = .now,
                      enabled: Bool = true)
    {
        keyframePacer?.update(deliveredBps: deliveredBps,
                              sendMbps: sendMbps,
                              pendingMs: pendingMs,
                              rttMs: rttMs,
                              now: now,
                              enabled: enabled)
    }

    func oldestPendingPacketTime() -> ContinuousClock.Instant? {
        packetsInFlight.first?.createdAt ?? packetsToSend.first?.createdAt
    }

    func getPerformanceData() -> SrtPerformanceData? {
        performanceData.value
    }

    private func shouldRepair(head: SrtDataPacket, policy: SrtRepairPolicy, now: ContinuousClock.Instant) -> Bool {
        let ageUs = head.createdAt.duration(to: now).microseconds
        let sinceRetryUs = head.retransmittedAt?.duration(to: now).microseconds
        guard let repairMonitor else {
            return policy.shouldRepair(ageUs: ageUs, sinceRetryUs: sinceRetryUs, rttUs: rttUs)
        }
        return repairMonitor.request(sn: head.sequenceNumber,
                                     now: now,
                                     ageUs: ageUs,
                                     sinceRetryUs: sinceRetryUs,
                                     rttUs: rttUs,
                                     queuedAgeUs: packetsToSend.first?.createdAt.duration(to: now).microseconds)
    }

    private func handleConnectTimeout() {
        setDisconnected()
    }

    private func dropOldPackets(now: ContinuousClock.Instant) {
        while let packet = packetsInFlight.first,
              packet.createdAt.duration(to: now) > packetsInFlightDropThreshold
        {
            packetsInFlight.removeFirst()
            packetsInFlightBySequenceNumber.removeValue(forKey: packet.sequenceNumber)
            pktSndDropTotal += 1
        }
        while let packet = packetsToSend.first,
              packet.createdAt.duration(to: now) > packetsToSendDropThreshold
        {
            packetsToSend.removeFirst()
            keyframePacer?.dequeued(bytes: packet.data.count, keyframe: packet.containsKeyframe)
            pktSndDropTotal += 1
        }
    }

    private func setDisconnected() {
        guard state != .disconnected else {
            return
        }
        connectTimer.stop()
        stopHandshakeRetries()
        setState(state: .disconnected)
        delegate?.srtSenderDisconnected()
    }

    private func checkIfConnected(now: ContinuousClock.Instant) {
        guard latestReceivedPacketTime.duration(to: now) > .seconds(5) else {
            return
        }
        setDisconnected()
    }

    private func outputPackets(now: ContinuousClock.Instant) {
        guard latestOutputPacketsTime.duration(to: now) > .milliseconds(2) else {
            return
        }
        latestOutputPacketsTime = now
        if conditionalPacing {
            keyframePacer?.evaluateGate(now: now,
                                        inFlightAgeUs: packetsInFlight.first?.createdAt.duration(to: now).microseconds,
                                        rttUs: rttUs)
        }
        keyframePacer?.refill(now: now,
                              headAgeUs: packetsToSend.first?.createdAt.duration(to: now).microseconds)
        var numberOfPacketsToSend = numberOfPacketsToRetransmit() + packetsToSend.count
        numberOfPacketsToSend = max(numberOfPacketsToSend / 10, min(numberOfPacketsToSend, 10))
        var numberOfRetransmittedPackets = 0
        var numberOfPriorityRetries = 0
        let priorityRetryQuota = SrtPriorityRetry.quota(packetsToSend: numberOfPacketsToSend)
        for _ in 0 ..< numberOfPacketsToSend {
            if !experimental || (numberOfRetransmittedPackets < (numberOfPacketsToSend + 1) / 2) {
                if retransmitPacketIfNeeded(sequenceNumbers: &audioSequenceNumbersToRetransmit, now: now) {
                    numberOfRetransmittedPackets += 1
                    continue
                }
                if retransmitPacketIfNeeded(sequenceNumbers: &videoSequenceNumbersToRetransmit, now: now) {
                    numberOfRetransmittedPackets += 1
                    continue
                }
                if priorityRetries, numberOfPriorityRetries < priorityRetryQuota, sendPriorityRetryIfNeeded(now: now) {
                    numberOfPriorityRetries += 1
                    numberOfRetransmittedPackets += 1
                    continue
                }
            }
            if keyframePacer != nil {
                guard let packet = packetsToSend.first, releasePaced(packet: packet, now: now) else {
                    break
                }
                packetsToSend.removeFirst()
                sendPacket(packet: packet)
                continue
            }
            guard let packet = packetsToSend.popFirst() else {
                break
            }
            sendPacket(packet: packet)
        }
        updatePerformanceData()
    }

    private func releasePaced(packet: SrtDataPacket, now: ContinuousClock.Instant) -> Bool {
        guard keyframePacer?.mayRelease(bytes: packet.data.count,
                                        ageUs: packet.createdAt.duration(to: now).microseconds,
                                        sequenceNumber: packet.sequenceNumber,
                                        queued: packetsToSend.count) ?? true
        else {
            return false
        }
        keyframePacer?.dequeued(bytes: packet.data.count, keyframe: packet.containsKeyframe)
        return true
    }

    private func retransmitPacketIfNeeded(sequenceNumbers: inout OrderedSet<UInt32>,
                                          now: ContinuousClock.Instant) -> Bool
    {
        while !sequenceNumbers.isEmpty {
            let packetSequenceNumber = sequenceNumbers.removeFirst()
            guard let packet = packetsInFlightBySequenceNumber[packetSequenceNumber] else {
                continue
            }
            let secondChancePending = packet.secondChancePending
            packet.secondChancePending = false
            if let retransmittedAt = packet.retransmittedAt,
               retransmittedAt.duration(to: now) < .microseconds(rttUs)
            {
                continue
            }
            if secondChancePending, let retry = packet.retransmittedAt,
               !SrtSecondChance.isEligible(ageUs: packet.createdAt.duration(to: now).microseconds,
                                            sinceRetryUs: retry.duration(to: now).microseconds,
                                            rttUs: rttUs, latencyMs: latency)
            {
                continue
            }
            packet.retransmittedAt = now
            packet.setRetransmissionBit()
            if secondChancePending {
                secondChanceCount += 1
                if packet.containsKeyframe {
                    keyframeRetryCount += 1
                }
            }
            pktRetransTotal += 1
            keyframePacer?.retransmitted(bytes: packet.data.count)
            outputPacket(packet: packet.data)
            return true
        }
        return false
    }

    private func sendPacket(packet: SrtDataPacket) {
        outputPacket(packet: packet.data)
        packetsInFlight.append(packet)
        packetsInFlightBySequenceNumber[packet.sequenceNumber] = packet
    }

    private func outputPacket(packet: Data) {
        delegate?.srtSenderOutput(packet: packet)
        numberOfBytesSent += UInt64(packet.count) + srtIpUdpHeaderSize
    }

    private func setState(state: SrtSenderState) {
        guard state != self.state else {
            return
        }
        logger.info("srt-sender: Job state change \(self.state) -> \(state)")
        self.state = state
    }

    private func getNextSequenceNumber() -> UInt32 {
        defer {
            nextSequenceNumber &+= 1
        }
        return nextSequenceNumber
    }

    private func createInductionHandshakePacket() -> Data {
        let writer = ByteWriter()
        writer.writeBytes(createCommonControlPacketHeader(type: .handshake,
                                                          typeSpecificInformation: 0,
                                                          timestamp: clock.timestamp(),
                                                          destinationSocketId: srtDestinationSocket))
        writer.writeUInt32(srtHandshakeVersion4)
        writer.writeUInt16(0)
        writer.writeUInt16(2)
        writer.writeUInt32(nextSequenceNumber)
        writer.writeUInt32(srtMaximumTransmissionUnitSize)
        writer.writeUInt32(srtMaximumFlowWindowSizeInPackets)
        writer.writeUInt32(HandshakeType.induction.rawValue)
        writer.writeUInt32(srtSocketId)
        writer.writeUInt32(0)
        writer.writeBytes(Data([1, 0, 0, 127,
                                0, 0, 0, 0,
                                0, 0, 0, 0,
                                0, 0, 0, 0]))
        return writer.data
    }

    private func createConclusionHandshakePacket(peerSocketId: UInt32, synCookie: UInt32) -> Data {
        let writer = ByteWriter()
        writer.writeBytes(createCommonControlPacketHeader(type: .handshake,
                                                          typeSpecificInformation: 0,
                                                          timestamp: clock.timestamp(),
                                                          destinationSocketId: srtDestinationSocket))
        writer.writeUInt32(srtHandshakeVersion5)
        writer.writeUInt16(0)
        writer.writeUInt16(5)
        writer.writeUInt32(nextSequenceNumber)
        writer.writeUInt32(srtMaximumTransmissionUnitSize)
        writer.writeUInt32(srtMaximumFlowWindowSizeInPackets)
        writer.writeUInt32(HandshakeType.conclusion.rawValue)
        writer.writeUInt32(peerSocketId)
        writer.writeUInt32(synCookie)
        writer.writeBytes(Data([1, 0, 0, 127,
                                0, 0, 0, 0,
                                0, 0, 0, 0,
                                0, 0, 0, 0]))
        writer.writeUInt16(1)
        writer.writeUInt16(3)
        writer.writeUInt32(0x0001_0503)
        writer.writeUInt32(0xBF)
        writer.writeUInt16(latency)
        writer.writeUInt16(latency)
        if let streamId {
            writer.writeUInt16(5)
            let streamId = encodeStreamId(streamId: streamId)
            writer.writeUInt16(UInt16(streamId.count / 4))
            writer.writeBytes(streamId)
        }
        return writer.data
    }

    private func encodeStreamId(streamId: String) -> Data {
        var streamId = streamId.utf8Data
        let paddingLength = 4 - (streamId.count % 4)
        if paddingLength < 4 {
            streamId += Data(repeating: 0, count: paddingLength)
        }
        for offset in stride(from: 0, to: streamId.count, by: 4) {
            streamId[offset ..< offset + 4] = Data(streamId[offset ..< offset + 4].reversed())
        }
        return streamId
    }

    private func handleControlPacket(packet: Data, now: ContinuousClock.Instant) throws {
        let reader = ByteReader(data: packet)
        let commonHeader = try CommonControlPacketHeader(reader: reader)
        switch commonHeader.controlType {
        case .handshake:
            try handleHandshakePacket(reader: reader)
        case .keepAlive:
            handleKeepAlivePacket()
        case .ack:
            try handleAckPacket(commonHeader: commonHeader, reader: reader, now: now)
        case .nak:
            try handleNakPacket(reader: reader, now: now)
        case .shutdown:
            try handleShutdownPacket()
        case .ackack:
            try handleAckAckPacket()
        }
        outputPackets(now: now)
    }

    private func handleHandshakePacket(reader: ByteReader) throws {
        guard state == .connecting else {
            return
        }
        _ = try reader.readUInt32()
        _ = try reader.readUInt16()
        _ = try reader.readUInt16()
        _ = try reader.readUInt32()
        _ = try reader.readUInt32()
        _ = try reader.readUInt32()
        guard let handshakeType = try HandshakeType(rawValue: reader.readUInt32()) else {
            throw "Unsupported handshake type"
        }
        let peerSocketId = try reader.readUInt32()
        let synCookie = try reader.readUInt32()
        _ = try reader.readBytes(16)
        switch handshakeType {
        case .induction:
            handleHandshakeInduction(peerSocketId: peerSocketId, synCookie: synCookie)
        case .conclusion:
            handleHandshakeConclusion(peerSocketId: peerSocketId)
        }
    }

    private func handleHandshakeInduction(peerSocketId: UInt32, synCookie: UInt32) {
        if retryHandshake {
            if let challenge, challenge == (peerSocketId, synCookie) {
                return
            }
            if challenge == nil, handshakeAttempt == 0, let inductionSent {
                inductionRtt = inductionSent.duration(to: .now).seconds
            }
            challenge = (peerSocketId, synCookie)
        }
        sendHandshake(packet: createConclusionHandshakePacket(
            peerSocketId: peerSocketId,
            synCookie: synCookie
        ))
    }

    private func sendHandshake(packet: Data) {
        outputPacket(packet: packet)
        guard retryHandshake else {
            return
        }
        handshakePacket = packet
        handshakeAttempt = 0
        scheduleHandshakeRetry()
    }

    private func scheduleHandshakeRetry() {
        guard let delay = SrtHandshakeRetryPolicy
            .delay(attempt: handshakeAttempt, inductionRtt: inductionRtt)
        else {
            handshakeRetryTimer.stop()
            return
        }
        handshakeRetryTimer.startSingleShot(timeout: delay) { [weak self] in
            self?.handleHandshakeRetryTimeout()
        }
    }

    private func handleHandshakeRetryTimeout() {
        guard state == .connecting, let handshakePacket else {
            return
        }
        handshakeAttempt += 1
        handshakeRetries += 1
        outputPacket(packet: handshakePacket)
        scheduleHandshakeRetry()
    }

    private func stopHandshakeRetries() {
        handshakeRetryTimer.stop()
        handshakePacket = nil
    }

    private func handleHandshakeConclusion(peerSocketId: UInt32) {
        if retryHandshake, challenge == nil {
            return
        }
        peerDestinationSrtSocketId = peerSocketId
        ackAckPacket.update(destinationSocketId: peerSocketId)
        keepAlivePacket.update(destinationSocketId: peerSocketId)
        connectTimer.stop()
        stopHandshakeRetries()
        setState(state: .connected)
        delegate?.srtSenderConnected()
    }

    private func handleKeepAlivePacket() {
        keepAlivePacket.update(timestamp: clock.timestamp())
        outputPacket(packet: keepAlivePacket.data)
    }

    private func handleAckPacket(commonHeader: CommonControlPacketHeader,
                                 reader: ByteReader,
                                 now: ContinuousClock.Instant) throws
    {
        let lastAcknowledgedPacketSequenceNumber = try reader.readUInt32()
        let before = packetsInFlight.count
        removeAckedPackets(lastAcknowledgedPacketSequenceNumber)
        if secondChance, before > 0, before == packetsInFlight.count,
           packetsInFlight.first?.retransmittedAt != nil
        {
            trySecondChance(evidence: .stalledAck, now: now)
        }
        if bandwidthAware {
            ackRate.record(acknowledged: before - packetsInFlight.count, now: now)
        }
        if commonHeader.typeSpecificInformation != 0 {
            rttUs = try reader.readUInt32()
            repairMonitor?.updateRttFloor(rttUs: rttUs, now: now)
            if capacityReplay, ackRate.packetsPerSecond > 0 {
                replayRttFloor.update(rttUs: rttUs, now: now)
            }
            updateSendRate(now: now)
            updatePerformanceData()
            ackAckPacket.update(ackNumber: commonHeader.typeSpecificInformation, timestamp: clock.timestamp())
            outputPacket(packet: ackAckPacket.data)
        }
    }

    private func updatePerformanceData() {
        performanceData.mutate {
            $0.pktRetransTotal = pktRetransTotal
            $0.pktRecvNakTotal = pktRecvNakTotal
            $0.pktSndDropTotal = pktSndDropTotal
            $0.pktFlightSize = Int32(packetsInFlight.count)
            $0.msRtt = Double(rttUs) / 1000
            $0.mbpsSendRate = mbpsSendRate
        }
    }

    private func updateSendRate(now: ContinuousClock.Instant) {
        let duration = latestNumberOfBytesSentTime.duration(to: now)
        guard duration > .milliseconds(200) else {
            return
        }
        latestNumberOfBytesSentTime = now
        let latestMbpsSendRate = Double(8 * numberOfBytesSent) / duration.seconds / 1_000_000
        numberOfBytesSent = 0
        mbpsSendRate = 0.7 * mbpsSendRate + 0.3 * latestMbpsSendRate
    }

    private func removeAckedPackets(_ lastAcknowledgedPacketSequenceNumber: UInt32) {
        if let lastAcknowledgedPacketIndex = packetsInFlight.firstIndex(where: { !isSrtSnAcked(
            sn: $0.sequenceNumber,
            ackSn: lastAcknowledgedPacketSequenceNumber
        ) }) {
            if conditionalPacing {
                keyframePacer?.acknowledged(bytes: packetsInFlight.prefix(lastAcknowledgedPacketIndex)
                    .reduce(0) { $0 + $1.data.count })
            }
            for index in 0 ..< lastAcknowledgedPacketIndex {
                packetsInFlightBySequenceNumber.removeValue(forKey: packetsInFlight[index].sequenceNumber)
            }
            packetsInFlight.removeFirst(lastAcknowledgedPacketIndex)
        } else {
            if conditionalPacing {
                keyframePacer?.acknowledged(bytes: packetsInFlight.reduce(0) { $0 + $1.data.count })
            }
            packetsInFlightBySequenceNumber.removeAll(keepingCapacity: true)
            packetsInFlight.removeAll(keepingCapacity: true)
        }
    }

    private func handleNakPacket(reader: ByteReader, now: ContinuousClock.Instant) throws {
        if pacedReplay.isActive {
            pacedReplay.cancel()
        }
        var repeatedLoss = false
        defer {
            if repeatedLoss {
                trySecondChance(evidence: .repeatedLoss, now: now)
            }
        }
        while let sequenceNumber = try? reader.readUInt32() {
            if isSrtSnRange(sn: sequenceNumber) {
                let firstSequenceNumber = sequenceNumber & 0x7FFF_FFFF
                let upToNakSequenceNumber = try reader.readUInt32()
                guard upToNakSequenceNumber &- firstSequenceNumber < srtMaximumFlowWindowSizeInPackets else {
                    continue
                }
                repairMonitor?.updateNakLosses(count: Int(upToNakSequenceNumber &- firstSequenceNumber) + 1, now: now)
                for sequenceNumber in firstSequenceNumber ... upToNakSequenceNumber {
                    guard numberOfPacketsToRetransmit() < 1000 else {
                        return
                    }
                    if secondChance, packetsInFlightBySequenceNumber[sequenceNumber]?.retransmittedAt != nil {
                        repeatedLoss = true
                    }
                    appendSequenceNumberToRetransmit(sequenceNumber)
                }
            } else {
                repairMonitor?.updateNakLosses(count: 1, now: now)
                guard numberOfPacketsToRetransmit() < 1000
                else {
                    return
                }
                if secondChance, packetsInFlightBySequenceNumber[sequenceNumber]?.retransmittedAt != nil {
                    repeatedLoss = true
                }
                appendSequenceNumberToRetransmit(sequenceNumber)
            }
        }
        pktRecvNakTotal += 1
    }

    private func appendSequenceNumberToRetransmit(_ sequenceNumber: UInt32, extra: Bool = false) {
        guard let packet = packetsInFlightBySequenceNumber[sequenceNumber] else {
            return
        }
        packet.secondChancePending = extra
        if !experimental || packet.containsAudio {
            audioSequenceNumbersToRetransmit.append(sequenceNumber)
        } else {
            videoSequenceNumbersToRetransmit.append(sequenceNumber)
        }
    }

    private func handleShutdownPacket() throws {
        throw "Got shutdown packet"
    }

    private func handleAckAckPacket() throws {
        throw "Got ack ack packet"
    }

    private func numberOfPacketsToRetransmit() -> Int {
        audioSequenceNumbersToRetransmit.count + videoSequenceNumbersToRetransmit.count
            + prioritySequenceNumbersToRetransmit.count
    }
}
