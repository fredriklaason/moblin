import Foundation

struct HybridPacing {
    static let interval = 0.2
    static let packetBits = 1316.0 * 8
    static let entryStrikes = 3
    static let calmTicksToExit = 15
    static let minimumActiveTicks = 10
    static let rttWindow = 50

    private(set) var active = false
    private var strikes = 0
    private var calmTicks = 0
    private var activeTicks = 0
    private var previousBacklog: Double?
    private var previousRetransmitted: Int32?
    private var previousDropped: Int32?
    private var sendHistory: [Double] = []
    private var rtts: [Double] = []
    private var ticks = 0
    private var entries = 0

    init() {}

    var stats: [String: Int] {
        ["hybridTicks": ticks, "hybridEntries": entries]
    }

    mutating func update(deliveredBps: Int64?, sendMbps: Double, pendingMs: Int64, rttMs: Double,
                         retransmitted: Int32, dropped: Int32) -> Bool
    {
        let sendBps = max(0, sendMbps * 1e6)
        let backlog = max(0, Double(pendingMs) - max(0, rttMs))
        let growing = previousBacklog.map { backlog > $0 + 40 } ?? false
        let newDrops = counterDelta(dropped, previous: previousDropped) > 0
        let retransmitRatio = ratio(counterDelta(retransmitted, previous: previousRetransmitted), sendBps: sendBps)
        let starved = isStarved(deliveredBps: deliveredBps, rttMs: rttMs)
        let inflated = isRttInflated(rttMs)
        previousBacklog = backlog
        previousDropped = dropped
        previousRetransmitted = retransmitted
        sendHistory.append(sendBps)
        if sendHistory.count > 30 {
            sendHistory.removeFirst()
        }
        if rttMs > 0 {
            rtts.append(rttMs)
            if rtts.count > Self.rttWindow {
                rtts.removeFirst()
            }
        }
        let queued = backlog > 150
        let lossy = retransmitRatio > 0.05
        let congested = newDrops
            || (queued && (starved || inflated || lossy))
            || (backlog > 400 && growing)
        if active {
            activeTicks += 1
            let calm = !newDrops && !starved && !inflated && !lossy && backlog < 60
            calmTicks = calm ? calmTicks + 1 : 0
            if calmTicks >= Self.calmTicksToExit, activeTicks >= Self.minimumActiveTicks {
                active = false
                strikes = 0
                calmTicks = 0
            }
        } else {
            if congested {
                strikes += newDrops ? Self.entryStrikes : 1
            } else {
                strikes = max(0, strikes - 1)
            }
            if strikes >= Self.entryStrikes {
                active = true
                entries += 1
                activeTicks = 0
                calmTicks = 0
            }
        }
        if active {
            ticks += 1
        }
        return active
    }

    private func counterDelta(_ value: Int32, previous: Int32?) -> Int32 {
        guard let previous, value >= previous else {
            return 0
        }
        return value - previous
    }

    private func ratio(_ delta: Int32, sendBps: Double) -> Double {
        let sent = sendBps * Self.interval / Self.packetBits
        guard sent >= 5 else {
            return 0
        }
        return Double(delta) / sent
    }

    private func isStarved(deliveredBps: Int64?, rttMs: Double) -> Bool {
        guard let deliveredBps else {
            return false
        }
        let lag = Int((max(0, rttMs) / 1000 / Self.interval).rounded())
        let window = sendHistory.dropLast(lag).suffix(5)
        guard window.count >= 3 else {
            return false
        }
        let offered = window.reduce(0, +) / Double(window.count)
        guard offered >= 300_000 else {
            return false
        }
        return Double(deliveredBps) < offered * 0.8
    }

    private func isRttInflated(_ rttMs: Double) -> Bool {
        guard rtts.count >= 5, let base = rtts.min(), rttMs > 0 else {
            return false
        }
        return rttMs > base + max(80, base * 0.6)
    }
}
