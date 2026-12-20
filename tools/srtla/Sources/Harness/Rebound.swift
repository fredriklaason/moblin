import Foundation

struct ReboundSample {
    var rttMs: Double
    var pendingMs: Int64
    var retransmitted: Int32
    var dropped: Int32
    var sendMbps: Double
    var transportBps: Int64?
    var deliveredBps: Int64? = nil
}

final class ReboundController {
    static let interval = 0.2
    static let minimum: Int64 = 50000
    private static let packetBits = 1316.0 * 8
    private static let baseWindow = 50
    private let target: Int64
    private let latencyMs: Double
    private let surge: Bool
    private let catchUp: Bool
    private(set) var catchUpSteps = 0
    private let accelerated: Bool
    private let deliveryAware: Bool
    private(set) var deliveryCuts = 0
    private var shortfallTicks = 0
    private var offeredHistory: [Double] = []
    private var previousBacklog: Double?
    private(set) var bitrate: Int64
    private(set) var state = "start"
    private(set) var baseRtt = 0.0
    private(set) var queueMs = 0.0
    private var rtts: [Double] = []
    private var smoothRtt = 0.0
    private var jitter = 0.0
    private var retransmitted: Int32?
    private var dropped: Int32?
    private var ceiling: Int64 = 0
    private var holdTicks = 0
    private var cleanTicks = 0
    private var stableTicks = 0
    private var previousPending: Int64?
    private var restoreGoal: Int64 = 0
    private var restoreTicks = 0
    private var restoreEvidence = 0
    private(set) var restoreSteps = 0
    private var collapsePeak: Int64 = 0
    private var drained = false
    private var surging = false
    private var confirmTicks = 0
    private var evidenceTicks = 0
    private var accelerating = false
    private var ticksSinceAcceleration = 0
    private(set) var accelerations = 0
    private(set) var overshoots = 0
    private(set) var lastAcceleration: (from: Int64, to: Int64, evidence: Int)?
    private let capacityProbe: Bool
    private(set) var probeSteps = 0
    private(set) var probeBackoffs = 0
    private var probeTicks = 0
    private var probeEvidence = 0
    private var probeAge = 0
    private var probeFrom: Int64 = 0
    private var probeFailed: Int64 = 0
    private var recentBackoffs = 0

    private var tracksCollapse: Bool {
        surge || accelerated
    }

    init(target: UInt32, latencyMs: Int32, start: Int64 = adaptiveBitrateStart, surge: Bool = false,
         accelerated: Bool = false, catchUp: Bool = false, deliveryAware: Bool = false,
         capacityProbe: Bool = false)
    {
        self.capacityProbe = capacityProbe
        self.deliveryAware = deliveryAware
        self.target = Int64(target)
        self.latencyMs = Double(max(latencyMs, 100))
        self.surge = surge || catchUp
        self.catchUp = catchUp
        self.accelerated = accelerated
        bitrate = min(Int64(target), start)
    }

    static func sampleRtt(_ ms: Double, tick: Int) -> Double {
        tick <= 5 ? 0 : ms
    }

    func recordEmergencyLimit() {
        restoreGoal = max(restoreGoal, bitrate, collapsePeak)
        restoreTicks = 50
        restoreEvidence = 0
        guard capacityProbe else { return }
        probeTicks = 75
        probeEvidence = 0
        probeFrom = 0
        probeFailed = 0
        recentBackoffs = 0
    }

    private func trackRestoration(_ sample: ReboundSample, quiet: Bool, backlog: Double) {
        guard restoreTicks > 0 || probeTicks > 0 else { return }
        let healthy = quiet && backlog < min(110, latencyMs * 0.1)
            && sample.rttMs < baseRtt + max(60, baseRtt * 0.5)
            && (sample.deliveredBps ?? 0) >= bitrate * 7 / 10
        restoreEvidence = healthy && restoreTicks > 0 ? restoreEvidence + 1 : 0
        probeEvidence = healthy && probeTicks > 0 ? probeEvidence + 1 : 0
    }

    private var rttTicks: Int {
        Int((max(smoothRtt, baseRtt) / 1000 / Self.interval).rounded(.up))
    }

    private func ageProbe() {
        probeAge += 1
        if probeFrom > 0, probeAge > max(5, rttTicks * 2 + 2) {
            probeFrom = 0
        }
        guard probeTicks > 0 else { return }
        probeTicks -= 1
        if probeTicks == 0 {
            probeEvidence = 0
            probeFrom = 0
        }
    }

    private func capacityStep(_ sample: ReboundSample) -> Int64? {
        guard capacityProbe, probeTicks > 0, recentBackoffs < 3, stableTicks >= 3,
              probeEvidence >= max(3, rttTicks) << recentBackoffs,
              restoreGoal == 0 || bitrate >= restoreGoal * 9 / 10,
              let delivered = sample.deliveredBps, delivered >= bitrate * 9 / 10
        else {
            return nil
        }
        let gain: Int64 = recentBackoffs == 0 ? 150 : 115
        var step = min(target, bitrate * gain / 100, delivered * (gain + 5) / 100)
        if probeFailed > bitrate {
            step = min(step, max(bitrate + 50000, (bitrate + probeFailed) / 2))
        }
        return step
    }

    private func backOffProbe(_ next: Int64) -> Int64 {
        guard capacityProbe, probeFrom > 0, probeFrom < bitrate else {
            return next
        }
        probeBackoffs += 1
        recentBackoffs += 1
        probeFailed = bitrate
        probeEvidence = 0
        let limit = probeFrom
        probeFrom = 0
        return min(next, limit)
    }

    @discardableResult
    func update(_ sample: ReboundSample) -> Int64 {
        let lossRatio = lossRatio(sample)
        let newDrops = sample.dropped > (dropped ?? sample.dropped)
        dropped = sample.dropped
        ageProbe()
        if restoreTicks > 0 {
            restoreTicks -= 1
            if restoreTicks == 0 {
                restoreGoal = 0
                restoreEvidence = 0
            }
        }
        guard sample.rttMs > 0 else {
            restoreEvidence = 0
            probeEvidence = 0
            state = "waiting"
            return bitrate
        }
        let delayLimit = max(60, 4 * jitter, 0.25 * baseRtt)
        let rising = sample.rttMs > smoothRtt + delayLimit
        trackRtt(sample.rttMs)
        let backlog = max(0, Double(sample.pendingMs) - sample.rttMs)
        let quiet = !rising && !newDrops && lossRatio < 0.05 && backlog < latencyMs * 0.15
        trackRestoration(sample, quiet: quiet, backlog: backlog)
        let shortfall = deliveryShortfall(sample, congested: rising || newDrops || lossRatio >= 0.02,
                                          backlog: backlog)
        stableTicks = quiet ? stableTicks + 1 : 0
        let persistentDelay = queueMs > delayLimit && stableTicks < 5
        let draining = tracksCollapse && !newDrops && !rising && previousPending.map {
            Double(sample.pendingMs) < Double($0) - max(20, Double($0) * 0.05)
        } ?? false
        previousPending = sample.pendingMs
        trackEvidence(sample, quiet: quiet, backlog: backlog, delayLimit: delayLimit)
        if tracksCollapse, collapsePeak > 0,
           draining || (quiet && backlog < latencyMs * 0.1 && queueMs < delayLimit * 0.5)
        {
            drained = true
        }
        if newDrops || backlog > latencyMs * 0.5 || queueMs > max(delayLimit * 2.5, latencyMs * 0.3) {
            if !holdForDrain(sample, draining: draining) {
                cut(sample, factor: 0.6, reason: "severe", delivered: shortfall)
            }
        } else if persistentDelay || backlog > latencyMs * 0.25 || lossRatio > 0.15 {
            if !holdForDrain(sample, draining: draining) {
                cut(sample, factor: 0.85, reason: "congested", delivered: shortfall)
            }
        } else if let shortfall, !draining {
            cut(sample, factor: 0.85, reason: "delivery", delivered: shortfall)
        } else {
            grow(sample)
        }
        return bitrate
    }

    private func deliveryShortfall(_ sample: ReboundSample, congested: Bool, backlog: Double) -> Double? {
        guard deliveryAware else { return nil }
        let growth = backlog - (previousBacklog ?? backlog)
        previousBacklog = backlog
        let current = sample.sendMbps * 1e6
        let offered = ([current, Double(bitrate) * 1.1] + laggedOffered(rttMs: sample.rttMs)).min()!
        offeredHistory.append(current)
        if offeredHistory.count > 30 {
            offeredHistory.removeFirst()
        }
        guard let delivered = sample.deliveredBps.map(Double.init) else {
            shortfallTicks = 0
            return nil
        }
        let evidence = congested || growth > max(20, latencyMs * 0.03)
            || (backlog > latencyMs * 0.15 && growth >= 0)
        let short = delivered < offered * 0.8 && offered - delivered >= 150_000
        shortfallTicks = evidence && short ? shortfallTicks + 1 : 0
        return shortfallTicks >= 2 ? delivered : nil
    }

    private func laggedOffered(rttMs: Double) -> [Double] {
        guard let previous = offeredHistory.last else {
            return []
        }
        let lag = Int((rttMs / 1000 / Self.interval).rounded())
        let window = offeredHistory.dropLast(lag).suffix(3)
        guard !window.isEmpty else {
            return [previous]
        }
        return [previous, window.reduce(0, +) / Double(window.count)]
    }

    private func lossRatio(_ sample: ReboundSample) -> Double {
        defer { retransmitted = sample.retransmitted }
        guard let previous = retransmitted else { return 0 }
        let sent = sample.sendMbps * 1e6 * Self.interval / Self.packetBits
        guard sent >= 5 else { return 0 }
        return Double(max(0, sample.retransmitted - previous)) / sent
    }

    private func trackRtt(_ rtt: Double) {
        rtts.append(rtt)
        if rtts.count > Self.baseWindow { rtts.removeFirst() }
        baseRtt = rtts.min()!
        if smoothRtt == 0 { smoothRtt = rtt }
        jitter = jitter * 0.8 + abs(rtt - smoothRtt) * 0.2
        smoothRtt = smoothRtt * 0.7 + rtt * 0.3
        queueMs = max(0, smoothRtt - baseRtt)
    }

    private func sentBps(_ sample: ReboundSample) -> Double {
        max(sample.sendMbps * 1e6, Double(sample.transportBps ?? 0))
    }

    private func holdForDrain(_ sample: ReboundSample, draining: Bool) -> Bool {
        guard draining, Double(bitrate) <= sentBps(sample) * 0.8 else {
            return false
        }
        cleanTicks = 0
        state = "drain"
        return true
    }

    private func cut(_ sample: ReboundSample, factor: Double, reason: String, delivered: Double? = nil) {
        cleanTicks = 0
        confirmTicks = 0
        state = reason
        guard holdTicks <= 0 else {
            holdTicks -= 1
            return
        }
        shortfallTicks = 0
        if accelerating, ticksSinceAcceleration <= Self.overshootWindow {
            overshoots = min(overshoots + 1, 2)
        }
        if tracksCollapse {
            if surging || accelerating {
                collapsePeak = bitrate
            } else if reason == "severe" || delivered != nil {
                collapsePeak = max(collapsePeak, bitrate)
            }
            surging = false
            accelerating = false
            drained = false
        }
        ceiling = max(ceiling, bitrate)
        var next = Int64(Double(bitrate) * factor)
        if let sent = sample.transportBps, sent > 0, reason == "severe" {
            next = min(next, max(Int64(Double(sent) * 0.9), bitrate / 2))
        }
        if let delivered {
            let paced = max(Int64(delivered * 0.9), bitrate / 2)
            if paced < next || reason == "delivery" {
                next = min(next, paced)
                state = "delivery"
                deliveryCuts += 1
            }
        }
        next = backOffProbe(next)
        bitrate = max(Self.minimum, next)
        holdTicks = max(2, Int((max(smoothRtt, baseRtt) * 2 / 1000 / Self.interval).rounded(.up)))
    }

    private func grow(_ sample: ReboundSample) {
        cleanTicks += 1
        if holdTicks > 0, stableTicks < 3 {
            holdTicks -= 1
            state = "hold"
            return
        }
        guard cleanTicks >= 2 else {
            state = "settle"
            return
        }
        holdTicks = 0
        if confirmTicks > 0 {
            confirmTicks -= 1
            state = "confirm"
            return
        }
        let probing = ceiling > 0 && bitrate >= ceiling * 85 / 100 && cleanTicks <= 6
        let recovering = ceiling > 0 && stableTicks >= 3 && !probing
        state = probing ? "probe" : "rebound"
        let gain = probing ? 1.04 : (recovering ? 1.2 : 1.15)
        var next = max(bitrate + (recovering ? 150_000 : 50000), Int64(Double(bitrate) * gain))
        if let sent = sample.transportBps, sent > 0 {
            next = min(next, max(sent * 2, sent + 500_000))
        }
        let ordinary = next
        if let step = surgeStep(sample), step > next {
            next = step
            state = "surge"
            surging = true
            confirmTicks = max(1, Int((max(smoothRtt, baseRtt) / 1000 / Self.interval).rounded(.up)) - 1)
        } else if let step = acceleratedStep(sample), step > next {
            lastAcceleration = (from: bitrate, to: min(target, step), evidence: evidenceTicks)
            next = step
            state = "accelerate"
            accelerating = true
            accelerations += 1
            ticksSinceAcceleration = 0
            evidenceTicks = 0
            confirmTicks = max(2, Int((max(smoothRtt, baseRtt) * 2 / 1000 / Self.interval).rounded(.up)))
        }
        if catchUp, recovering, stableTicks >= 4, next == ordinary, bitrate < ceiling,
           sample.sendMbps * 1e6 >= Double(bitrate) * 0.75,
           Double(sample.pendingMs) - sample.rttMs < min(100, latencyMs * 0.08)
        {
            let step = min(ceiling, target, bitrate * 7 / 5, Int64(sample.sendMbps * 1_600_000))
            if step > next {
                catchUpSteps += 1
                next = step
                state = "catchup"
                confirmTicks = max(1, Int((smoothRtt / 1000 / Self.interval).rounded(.up)))
            }
        }
        var restored = false
        if restoreEvidence >= 3, let delivered = sample.deliveredBps {
            let probe = min(restoreGoal, bitrate * 8 / 5, delivered * 17 / 10)
            if probe > next {
                next = probe
                restoreEvidence = 0
                restoreSteps += 1
                restored = true
                state = "restore"
                confirmTicks = max(1, Int((sample.rttMs / 1000 / Self.interval).rounded(.up)))
            }
        }
        if !restored, let step = capacityStep(sample), step > next {
            probeFrom = bitrate
            probeAge = 0
            probeTicks = max(probeTicks, 50)
            probeEvidence = 0
            probeSteps += 1
            next = step
            state = "capacity"
            confirmTicks = max(1, rttTicks)
        }
        bitrate = min(target, max(bitrate, next))
    }

    private func surgeStep(_ sample: ReboundSample) -> Int64? {
        guard surge, collapsePeak > 0, drained, stableTicks >= 2 else {
            return nil
        }
        let goal = min(target, collapsePeak * 85 / 100)
        guard bitrate < goal else {
            collapsePeak = 0
            surging = false
            return nil
        }
        let sent = sentBps(sample)
        guard sent >= Double(bitrate) * 0.5 else {
            return nil
        }
        let step = max(Int64(Double(bitrate) * 1.5), bitrate + (goal - bitrate) / 2, bitrate + 250_000)
        return min(goal, Int64(max(sent * 2, sent + 500_000)), step)
    }

    private static let overshootWindow = 25

    private func estimatedSendBps(_ sample: ReboundSample) -> Double {
        let send = sample.sendMbps * 1e6
        guard let transport = sample.transportBps, transport > 0 else {
            return send
        }
        return min(send, Double(transport))
    }

    private func trackEvidence(_ sample: ReboundSample, quiet: Bool, backlog: Double, delayLimit: Double) {
        guard accelerated else { return }
        ticksSinceAcceleration += 1
        let healthy = quiet && backlog < latencyMs * 0.1 && queueMs < delayLimit * 0.5
            && estimatedSendBps(sample) >= Double(bitrate) * 0.9
        evidenceTicks = collapsePeak > 0 && healthy ? evidenceTicks + 1 : 0
    }

    private var requiredEvidence: Int {
        let rttTicks = Int((max(smoothRtt, baseRtt) * 2 / 1000 / Self.interval).rounded(.up))
        return max(5, rttTicks) << overshoots
    }

    private func acceleratedStep(_ sample: ReboundSample) -> Int64? {
        guard accelerated, collapsePeak > 0, drained, stableTicks >= 3 else {
            return nil
        }
        let goal = min(target, collapsePeak * (overshoots > 0 ? 70 : 80) / 100)
        guard bitrate < goal else {
            collapsePeak = 0
            accelerating = false
            return nil
        }
        guard evidenceTicks >= requiredEvidence else {
            return nil
        }
        let delivered = estimatedSendBps(sample)
        guard delivered >= Double(bitrate) * 0.9 else {
            return nil
        }
        let step = max(Int64(Double(bitrate) * 1.35), bitrate + (goal - bitrate) / 3, bitrate + 200_000)
        return min(goal, Int64(delivered * 1.5), step)
    }
}
