import Foundation

func srtlaReceiverMoved(pinned: [String], resolved: [String]) -> Bool {
    !pinned.isEmpty && !resolved.isEmpty && Set(pinned).isDisjoint(with: resolved)
}

func srtlaRehomedGroupId(_ groupId: Data) -> Data {
    guard groupId.count == 256 else {
        return Data.random(length: 256)
    }
    return Data(groupId.prefix(128)) + Data.random(length: 128)
}

func srtlaPreferredReceiverAddress(pinned: [String], resolved: [String]) -> String? {
    resolved.first(where: { pinned.contains($0) }) ?? resolved.first
}

struct SrtlaDnsRehomePolicy {
    private let deadWindow: Duration
    private let minimumInterval: Duration
    private var allFailedSince: ContinuousClock.Instant?
    private var lastLookup: ContinuousClock.Instant?
    private(set) var rehomes = 0

    init(deadWindow: Duration = .seconds(10), minimumInterval: Duration = .seconds(60)) {
        self.deadWindow = deadWindow
        self.minimumInterval = minimumInterval
    }

    mutating func update(anyPathAlive: Bool, now: ContinuousClock.Instant) {
        if anyPathAlive {
            allFailedSince = nil
        } else if allFailedSince == nil {
            allFailedSince = now
        }
    }

    mutating func claimLookup(now: ContinuousClock.Instant) -> Bool {
        guard let allFailedSince, allFailedSince.duration(to: now) > deadWindow else {
            return false
        }
        if let lastLookup, lastLookup.duration(to: now) < minimumInterval {
            return false
        }
        lastLookup = now
        return true
    }

    mutating func lookupCompleted(pinned: [String],
                                  resolved: [String],
                                  now: ContinuousClock.Instant) -> Bool
    {
        guard srtlaReceiverMoved(pinned: pinned, resolved: resolved) else {
            return false
        }
        rehomes += 1
        allFailedSince = now
        return true
    }
}
