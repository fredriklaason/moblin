import Foundation

struct EmergencyCut {
    static let emergencyBps: Int64 = 2_000_000
    static let floorBps: Int64 = 500_000
    static let outageBps: Int64 = 300_000
    private static let packetBits = 1316.0 * 8
    private static let tickSeconds = 0.2
    private static let rttWindow = 50
    private var rtts: [Double] = []
    private var lastRtt: Double?
    private var lastPending: Int64?
    private var lastRetransmitted: Int32?
    private var lastDropped: Int32?
    private var stuckTicks = 0
    private var risingTicks = 0
    private var cleanTicks = 0
    private var quietTicks = 0
    private var sinceCut = 0
    private var ramping = false
    private var cap: Int64?
    private var cuts = 0
    private var deepCuts = 0
    private var detections = 0
    private var releases = 0
    private var limitedTicks = 0
    private var staleTicks = 0

    init() {}

    var stats: [String: Int] {
        [
            "cuts": cuts,
            "deepCuts": deepCuts,
            "detections": detections,
            "releases": releases,
            "limitedTicks": limitedTicks,
            "staleTicks": staleTicks,
            "capKbps": cap.map { Int($0 / 1000) } ?? 0,
        ]
    }

    mutating func update(requestedBps: Int64, deliveredBps: Int64?, sendMbps: Double, pendingMs: Int64,
                         rttMs: Double, retransmitted: Int32, dropped: Int32, inFlight: Int32) -> Int64
    {
        let requested = max(0, requestedBps)
        let newDrops = lastDropped.map { dropped > $0 } ?? false
        lastDropped = dropped
        let retransmits = lastRetransmitted.map { max(0, Int64(retransmitted) - Int64($0)) } ?? 0
        lastRetransmitted = retransmitted
        let growth = lastPending.map { pendingMs - $0 } ?? 0
        lastPending = pendingMs
        let stale = rttMs > 0 && lastRtt == rttMs
        lastRtt = rttMs
        guard rttMs > 0 else {
            stuckTicks = 0
            risingTicks = 0
            return limit(requested)
        }
        staleTicks = stale ? staleTicks + 1 : 0
        if !stale {
            rtts.append(rttMs)
            if rtts.count > Self.rttWindow {
                rtts.removeFirst()
            }
        }
        let base = rtts.min() ?? rttMs
        let reference = min(max(rttMs, base), 2 * base + 50)
        let overdue = Double(pendingMs) - reference
        stuckTicks = growth >= 120 ? stuckTicks + 1 : 0
        risingTicks = growth >= 60 ? risingTicks + 1 : 0
        let sendBps = sendMbps * 1e6
        let shortfall = deliveredBps.map { sendBps >= 1e6 && Double($0) < sendBps * 0.6 } ?? false
        let packets = sendBps * Self.tickSeconds / Self.packetBits
        let lossy = packets >= 5 && Double(retransmits) / packets > 0.25
        let strong = stale || shortfall || lossy
        let threshold = strong ? max(300, 2.5 * reference) : max(350, 3 * reference)
        let stalled = overdue > threshold && inFlight > 0
            && (stuckTicks >= 2 || risingTicks >= 3 || (risingTicks >= 2 && strong))
        let distressed = stalled || (newDrops && overdue > threshold / 2)
        let recovered = !distressed && !newDrops && !shortfall && growth < 60 && overdue < max(250, 1.5 * reference)
        if distressed {
            detections += 1
            quietTicks = 0
            cleanTicks = 0
            cut(requested: requested, deliveredBps: deliveredBps)
        } else {
            quietTicks += 1
            cleanTicks = recovered ? cleanTicks + 1 : 0
            release(requested: requested)
        }
        return limit(requested)
    }

    private func goal(_ deliveredBps: Int64?) -> Int64 {
        guard let delivered = deliveredBps, delivered >= Self.outageBps else {
            return Self.emergencyBps
        }
        return min(Self.emergencyBps, max(Self.floorBps, delivered * 4 / 5))
    }

    private mutating func cut(requested: Int64, deliveredBps: Int64?) {
        let next = goal(deliveredBps)
        ramping = false
        if cap != nil {
            sinceCut += 1
        }
        guard requested > next, cap.map({ sinceCut >= 2 && next < $0 * 4 / 5 }) ?? true else {
            return
        }
        cap = next
        cuts += 1
        sinceCut = 0
        if next < Self.emergencyBps {
            deepCuts += 1
        }
    }

    private mutating func release(requested: Int64) {
        guard let current = cap else {
            return
        }
        sinceCut += 1
        if !ramping {
            ramping = cleanTicks >= 5 || (quietTicks >= 10 && sinceCut >= 25) || sinceCut >= 75
        }
        guard ramping else {
            return
        }
        let next = max(current * 5 / 4, current + 250_000)
        if next >= requested {
            cap = nil
            ramping = false
            releases += 1
        } else {
            cap = next
        }
    }

    private mutating func limit(_ requested: Int64) -> Int64 {
        guard let cap, requested > cap else {
            return requested
        }
        limitedTicks += 1
        return cap
    }
}
