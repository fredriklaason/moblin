import Foundation

enum VideoTier: UInt32 {
    case full, half, quarter, audio

    func request(bitrate: UInt32) -> UInt32 {
        let kbps = max(bitrate / 1000, 1)
        let limit: UInt32 = switch self {
        case .full: kbps
        case .half: min(kbps, 1100)
        case .quarter: min(kbps, 120)
        case .audio: 0
        }
        return rawValue << 24 | limit
    }
}

struct SurvivalPolicy {
    let audioFirst: Bool
    private(set) var tier = VideoTier.full
    private var congestedSince: Double?
    private var clearSince: Double?
    private var lastChange = -10.0

    init(audioFirst: Bool) {
        self.audioFirst = audioFirst
    }

    mutating func update(bitrate: Int64, pressure: Double, queue: Double, now: Double) -> VideoTier {
        let severe = bitrate <= 300_000 && pressure >= 0.45 && queue > 0.085
        congestedSince = severe ? (congestedSince ?? now) : nil
        let clear = pressure < 0.19 || queue < 0.045
        clearSince = clear ? (clearSince ?? now) : nil
        let clearFor = now - (clearSince ?? now)
        let dwell = now - lastChange
        let before = tier
        switch tier {
        case .audio:
            if dwell >= 1, clearFor >= 0.4 || queue < 0.065 || dwell >= 4 {
                tier = .quarter
            }
        case .quarter:
            if audioFirst, dwell >= 0.8, let congestedSince, now - congestedSince >= 0.5 {
                tier = .audio
            } else if dwell >= 1, clearFor >= 0.4 {
                tier = .half
            }
        case .half:
            if dwell >= 0.4, bitrate <= 300_000, queue > 0.065, pressure > 0.25 {
                tier = .quarter
            } else if dwell >= 1, clearFor >= 0.4, bitrate >= 900_000 {
                tier = .full
            }
        case .full:
            if bitrate <= 300_000, pressure > 0.3, queue > 0.065 {
                tier = .quarter
            } else if bitrate < 600_000 {
                tier = .half
            }
        }
        if before != tier {
            lastChange = now
            clearSince = nil
        }
        return tier
    }
}
