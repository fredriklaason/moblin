import Foundation

final class AdaptiveController: @unchecked Sendable {
    static let interval = 0.1
    private let collapse: CollapseDetector?
    private let recovery: Bool
    private let roaming: Bool
    private var clearTicks = 0
    private var survival: SurvivalPolicy?
    private(set) var tier = VideoTier.full
    var trigger: String { collapse?.reason ?? "" }
    private let target: Int64
    private let latencyMs: Double
    private(set) var bitrate: Int64
    private var lastDrops: Int32 = 0
    private var rtts: [Double] = []
    private var excessSmooth = 0.0
    private var queueSmooth = 0.0
    private var emergencyTicks = 0
    private var nextEmergency = 0.0
    private var nextDecrease = 0.0
    private var nextIncrease = 0.5
    private(set) var state = "start"
    private(set) var baseRtt = 0.0
    private(set) var excess = 0.0

    init(target: UInt32, latencyMs: Int32, mode: String = "adaptive") {
        roaming = mode == "roam"
        recovery = mode == "recovery" || roaming
        collapse = mode == "adaptive" ? nil : CollapseDetector()
        if mode == "ladder" || mode == "survival" {
            survival = SurvivalPolicy(audioFirst: mode == "survival")
        }
        self.target = Int64(target)
        self.latencyMs = Double(latencyMs)
        bitrate = min(Int64(target), adaptiveBitrateStart)
    }

    func update(stats: SrtPerformanceData, pendingMs: Double, now: Double) {
        let drops = stats.pktSndDropTotal - lastDrops
        lastDrops = stats.pktSndDropTotal
        let rtt = stats.msRtt
        guard rtt > 0 else { return }
        rtts.append(rtt)
        if rtts.count > 300 { rtts.removeFirst() }
        baseRtt = rtts.min()!
        if roaming, rtts.count >= 20 {
            baseRtt = min(rtts.suffix(20).min()!, baseRtt + latencyMs * 0.1)
        }
        excess = max(pendingMs - baseRtt, 0)
        let queue = rtt - baseRtt
        excessSmooth = 0.7 * excessSmooth + 0.3 * excess
        queueSmooth = 0.7 * queueSmooth + 0.3 * queue
        emergencyTicks = excess > latencyMs * 0.38 ? emergencyTicks + 1 : 0
        state = "hold"
        let early = collapse?.update(stats: stats, pendingMs: pendingMs, now: now, latencyMs: latencyMs) == true
        let clear = excess < 0.13 * latencyMs && queue < 0.055 * latencyMs && drops == 0 && !early
        clearTicks = clear ? clearTicks + 1 : 0
        if recovery, clearTicks >= 3, now >= nextIncrease {
            bitrate += max(300_000, bitrate / 5)
            state = "recover"
            nextIncrease = now + (bitrate < 2_500_000 ? 0.3 : 0.5)
        } else if early || drops > 0 || emergencyTicks >= 2 || queue > latencyMs * 0.28 {
            if now >= nextEmergency {
                bitrate /= 2
                nextEmergency = now + max(0.3, rtt / 1000)
                nextDecrease = nextEmergency
                nextIncrease = now + (recovery ? 0.5 : 1.2)
                state = early ? "collapse" : "emergency"
            }
        } else if excessSmooth > 0.14 * latencyMs || queueSmooth > 0.05 * latencyMs {
            if now >= nextDecrease {
                bitrate = bitrate * 3 / 4
                nextDecrease = now + 0.4
                nextIncrease = now + (recovery ? 0.4 : 0.8)
                state = "congested"
            }
        } else if !recovery, excessSmooth < 0.1 * latencyMs, queueSmooth < 0.04 * latencyMs, now >= nextIncrease {
            bitrate += max(120_000, bitrate / 5)
            state = "probe"
            nextIncrease = now + 0.5
        }
        bitrate = max(min(bitrate, target), 250_000)
        tier = survival?.update(bitrate: bitrate, pressure: excessSmooth / latencyMs,
                                queue: queueSmooth / latencyMs, now: now) ?? .full
        if tier == .audio || tier == .quarter {
            bitrate = min(bitrate, 490_000)
        }
    }
}
