import Foundation

final class HybridController {
    private let target: Int64
    private let latency: Double
    private var lastDrops: Int32 = 0
    private var lastRate: Int64
    private var nextProbe = 0.0
    private var clearSince: Double?
    private var previousAge = 0.0
    private var lastCut = -1.0

    init(target: UInt32, latencyMs: Int32) {
        self.target = Int64(target)
        latency = Double(latencyMs)
        lastRate = min(Int64(target), adaptiveBitrateStart)
    }

    func update(stats: SrtPerformanceData, pendingMs: Double, now: Double, fight: Int64, roam: Int64) -> Int64 {
        let age = max(0, pendingMs - stats.msRtt)
        let loss = stats.pktSndDropTotal > lastDrops
        defer {
            lastDrops = stats.pktSndDropTotal
            previousAge = age
        }
        let overloaded = age > latency * 0.28 && age > previousAge + 45
        if overloaded || loss {
            clearSince = nil
            if now - lastCut >= 0.4 {
                lastRate = max(150_000, min(lastRate / 2, fight))
                lastCut = now
            }
            nextProbe = now + 0.4
        } else if age < latency * 0.12, stats.msRtt > 0, stats.msRtt < latency * 0.22 {
            if clearSince == nil { clearSince = now }
        } else {
            clearSince = nil
        }
        let clear = clearSince.map { now - $0 >= 0.2 } ?? false
        let goal = clear ? max(fight, roam) : fight
        if goal <= lastRate {
            lastRate = goal
        } else if now >= nextProbe, age < latency * 0.22 {
            let step = clear ? max(300_000, lastRate / 5) : 100_000
            lastRate = min(goal, lastRate + step)
            nextProbe = now + 0.19
        }
        lastRate = min(lastRate, target)
        return lastRate
    }
}
