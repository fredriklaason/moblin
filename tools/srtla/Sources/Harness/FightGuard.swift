import Foundation

struct FightGuard {
    private var referenceMs = 0.0
    private var previousRetries: Int32 = 0
    private var previousDrops: Int32 = 0
    private(set) var revokedAt = 0

    var active: Bool { referenceMs > 0 && revokedAt == 0 }

    mutating func update(tick: Int, calibratedMs: Double, stats: SrtPerformanceData, pendingMs: Int64) {
        defer {
            previousRetries = stats.pktRetransTotal
            previousDrops = stats.pktSndDropTotal
        }
        if calibratedMs > stats.msRtt, referenceMs == 0 {
            referenceMs = calibratedMs
        }
        guard active else { return }
        let behind = Double(pendingMs) > referenceMs + 120
        let growing = stats.pktFlightSize >= 75 && stats.pktRetransTotal > previousRetries
        let stalled = Double(pendingMs) > max(400, 2 * referenceMs)
        if stalled || stats.pktSndDropTotal > previousDrops || (behind && growing) {
            revokedAt = tick
        }
    }
}
