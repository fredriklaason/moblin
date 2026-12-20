import Foundation

struct ReboundSample {
    var rttMs: Double
    var pendingMs: Int64
    var retransmitted: Int32
    var dropped: Int32
    var sendMbps: Double
    var transportBps: Int64?
}

final class ReboundController {
    static let interval = 0.2
    static let minimum: Int64 = 50000
    private static let packetBits = 1316.0 * 8
    private static let baseWindow = 50
    private let target: Int64
    private let latencyMs: Double
    private let surge: Bool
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
    private var collapsePeak: Int64 = 0
    private var drained = false
    private var surging = false
    private var confirmTicks = 0

    init(target: UInt32, latencyMs: Int32, start: Int64 = adaptiveBitrateStart, surge: Bool = false) {
        self.target = Int64(target)
        self.latencyMs = Double(max(latencyMs, 100))
        self.surge = surge
        bitrate = min(Int64(target), start)
    }

    static func sampleRtt(_ ms: Double, tick: Int) -> Double {
        tick <= 5 ? 0 : ms
    }

    @discardableResult
    func update(_ sample: ReboundSample) -> Int64 {
        let lossRatio = lossRatio(sample)
        let newDrops = sample.dropped > (dropped ?? sample.dropped)
        dropped = sample.dropped
        guard sample.rttMs > 0 else {
            state = "waiting"
            return bitrate
        }
        let delayLimit = max(60, 4 * jitter, 0.25 * baseRtt)
        let rising = sample.rttMs > smoothRtt + delayLimit
        trackRtt(sample.rttMs)
        let backlog = max(0, Double(sample.pendingMs) - sample.rttMs)
        let quiet = !rising && !newDrops && lossRatio < 0.05 && backlog < latencyMs * 0.15
        stableTicks = quiet ? stableTicks + 1 : 0
        let persistentDelay = queueMs > delayLimit && stableTicks < 5
        let draining = surge && !newDrops && !rising && previousPending.map {
            Double(sample.pendingMs) < Double($0) - max(20, Double($0) * 0.05)
        } ?? false
        previousPending = sample.pendingMs
        if surge, collapsePeak > 0,
           draining || (quiet && backlog < latencyMs * 0.1 && queueMs < delayLimit * 0.5)
        {
            drained = true
        }
        if newDrops || backlog > latencyMs * 0.5 || queueMs > max(delayLimit * 2.5, latencyMs * 0.3) {
            if !holdForDrain(sample, draining: draining) {
                cut(sample, factor: 0.6, reason: "severe")
            }
        } else if persistentDelay || backlog > latencyMs * 0.25 || lossRatio > 0.15 {
            if !holdForDrain(sample, draining: draining) {
                cut(sample, factor: 0.85, reason: "congested")
            }
        } else {
            grow(sample)
        }
        return bitrate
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

    private func cut(_ sample: ReboundSample, factor: Double, reason: String) {
        cleanTicks = 0
        confirmTicks = 0
        state = reason
        guard holdTicks <= 0 else {
            holdTicks -= 1
            return
        }
        if surge {
            if surging {
                collapsePeak = bitrate
            } else if reason == "severe" {
                collapsePeak = max(collapsePeak, bitrate)
            }
            surging = false
            drained = false
        }
        ceiling = max(ceiling, bitrate)
        var next = Int64(Double(bitrate) * factor)
        if let sent = sample.transportBps, sent > 0, reason == "severe" {
            next = min(next, max(Int64(Double(sent) * 0.9), bitrate / 2))
        }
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
        if let step = surgeStep(sample), step > next {
            next = step
            state = "surge"
            surging = true
            confirmTicks = max(1, Int((max(smoothRtt, baseRtt) / 1000 / Self.interval).rounded(.up)) - 1)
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
}
