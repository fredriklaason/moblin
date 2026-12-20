import Foundation

final class BlendController {
    private let target: Int64
    private let latency: Double
    private var bonus: Int64 = 0
    private var clearSince: Double?
    private var lastDrops: Int32 = 0
    private var lastNow: Double?

    init(target: UInt32, latencyMs: Int32) {
        self.target = Int64(target)
        latency = Double(latencyMs)
    }

    func update(stats: SrtPerformanceData, pendingMs: Double, now: Double, fight: Int64, roam: Int64) -> Int64 {
        let rtt = stats.msRtt
        let fresh = lastNow.map { now - $0 <= 0.3 } ?? true
        let clean = fresh && rtt > 0 && rtt < latency * 0.14 && pendingMs < rtt + latency * 0.10
            && lastDrops == stats.pktSndDropTotal
        lastDrops = stats.pktSndDropTotal
        lastNow = now
        if clean, roam > fight {
            let since = clearSince ?? now
            clearSince = since
            if now - since >= 0.3 {
                bonus = min(bonus + 100_000, roam - fight, max(400_000, fight / 2))
            }
        } else {
            clearSince = nil
            bonus = pendingMs > latency * 0.3 || !fresh ? 0 : max(0, bonus - 200_000)
        }
        return min(target, fight + bonus)
    }
}
