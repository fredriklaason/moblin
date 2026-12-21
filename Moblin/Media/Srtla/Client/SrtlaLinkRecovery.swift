import Foundation

struct SrtlaSocketGeneration {
    private(set) var current: UInt64 = 0

    mutating func advance() -> UInt64 {
        current &+= 1
        return current
    }

    func isCurrent(_ generation: UInt64) -> Bool {
        generation == current
    }
}

struct SrtlaRegistrationGrant {
    private(set) var armed = false

    mutating func arm() {
        armed = true
    }

    mutating func revoke() {
        armed = false
    }

    mutating func consume() -> Bool {
        defer {
            armed = false
        }
        return armed
    }
}

struct SrtlaLinkReconnectSchedule: Equatable {
    let timeout: Double
    let probeInterval: Double?
}

struct SrtlaLinkReconnectPolicy {
    private let fastAttempts: Int
    private let fastTimeout: Double
    private let slowTimeout: Double
    private let probeInterval: Double
    private(set) var established = false
    private(set) var failures = 0

    init(fastAttempts: Int = 4, fastTimeout: Double = 1, slowTimeout: Double = 5, probeInterval: Double = 1) {
        self.fastAttempts = fastAttempts
        self.fastTimeout = fastTimeout
        self.slowTimeout = slowTimeout
        self.probeInterval = probeInterval
    }

    mutating func registered() {
        established = true
        failures = 0
    }

    mutating func socketRebuilt() -> SrtlaLinkReconnectSchedule {
        guard established else {
            return SrtlaLinkReconnectSchedule(timeout: slowTimeout, probeInterval: nil)
        }
        failures += 1
        if failures < fastAttempts {
            return SrtlaLinkReconnectSchedule(timeout: fastTimeout, probeInterval: nil)
        }
        return SrtlaLinkReconnectSchedule(timeout: slowTimeout, probeInterval: probeInterval)
    }
}
