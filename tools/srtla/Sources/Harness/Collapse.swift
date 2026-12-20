import Foundation

final class CollapseDetector {
    static let interval = 0.1
    static let minSlope = 0.15
    static let confirmedTicks = 3
    static let unconfirmedTicks = 4
    static let flightGrowth = 2.0
    static let backstopFraction = 0.4
    static let escalationFraction = 0.25
    static let cooldown = 1.2

    private var lastNow: Double?
    private var lastPending = 0.0
    private var lastFlight: Int32 = 0
    private var lastNaks: Int32?
    private var lastDrops: Int32?
    private var rtts: [Double] = []
    private var quietFlights: [Int32] = []
    private var streak = 0
    private var confirmedStreak = 0
    private var nextAllowed = 0.0
    private var episodePending: Double?
    private(set) var baseRtt = 0.0
    private(set) var reason = ""

    func update(stats: SrtPerformanceData, pendingMs: Double, now: Double, latencyMs: Double) -> Bool {
        let naks = delta(stats.pktRecvNakTotal, &lastNaks)
        let drops = delta(stats.pktSndDropTotal, &lastDrops)
        if stats.msRtt > 0 {
            rtts.append(stats.msRtt)
            if rtts.count > 300 { rtts.removeFirst() }
            baseRtt = rtts.min()!
        }
        let dt = lastNow.map { now - $0 } ?? 0
        defer {
            lastNow = now
            lastPending = pendingMs
            lastFlight = stats.pktFlightSize
        }
        reason = ""
        let gate = baseRtt + max(80, 0.1 * latencyMs)
        let excess = max(pendingMs - baseRtt, 0)
        let valid = dt > 0.05 && dt < 0.35
        let slope = valid ? (pendingMs - lastPending) / (dt * 1000) : 0
        let rising = valid && slope >= Self.minSlope && pendingMs > gate
        if pendingMs <= gate {
            episodePending = nil
            quietFlights.append(stats.pktFlightSize)
            if quietFlights.count > 30 { quietFlights.removeFirst() }
        }
        let quietFlight = Double(median(quietFlights) ?? 0)
        let flightConfirms = stats.pktFlightSize > lastFlight
            && Double(stats.pktFlightSize) >= Self.flightGrowth * max(quietFlight, 10)
        let nakConfirms = naks >= max(5, Int(stats.pktFlightSize / 10))
        let rttConfirms = stats.msRtt > 0 && stats.msRtt - baseRtt > max(50, 0.15 * latencyMs)
        let confirmed = flightConfirms || nakConfirms || rttConfirms
        streak = rising ? streak + 1 : 0
        confirmedStreak = rising && confirmed ? confirmedStreak + 1 : 0
        if drops > 0, pendingMs > gate {
            reason = "drops"
        } else if confirmedStreak >= Self.confirmedTicks {
            reason = flightConfirms ? "flight" : nakConfirms ? "naks" : "rtt"
        } else if streak >= Self.unconfirmedTicks {
            reason = "stuck"
        } else if excess > Self.backstopFraction * latencyMs, valid, slope > 0 {
            reason = "backstop"
        }
        guard !reason.isEmpty, now >= nextAllowed else {
            reason = ""
            return false
        }
        if let episodePending, pendingMs < episodePending + Self.escalationFraction * latencyMs {
            reason = ""
            return false
        }
        nextAllowed = now + max(Self.cooldown, 2 * stats.msRtt / 1000)
        episodePending = pendingMs
        streak = 0
        confirmedStreak = 0
        return true
    }

    private func delta(_ total: Int32, _ last: inout Int32?) -> Int {
        defer { last = total }
        guard let previous = last else { return 0 }
        return Int(max(total - previous, 0))
    }

    private func median(_ values: [Int32]) -> Int32? {
        guard !values.isEmpty else { return nil }
        return values.sorted()[values.count / 2]
    }
}
