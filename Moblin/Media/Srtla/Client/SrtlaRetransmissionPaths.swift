import Foundation

private let lostPathCacheSize = 4096
private let alternateMinimumScoreDivisor = 4

func isSrtRetransmittedDataPacket(packet: Data) -> Bool {
    packet.count >= 8 && isSrtDataPacket(packet: packet) && (packet[packet.startIndex + 4] & 0x04) != 0
}

struct SrtlaLostPathCache {
    private var sequenceNumbers: [UInt32]
    private var paths: [ObjectIdentifier?]

    init() {
        sequenceNumbers = .init(repeating: 0, count: lostPathCacheSize)
        paths = .init(repeating: nil, count: lostPathCacheSize)
    }

    mutating func recordLoss(sn: UInt32, path: ObjectIdentifier) {
        let index = Int(sn % UInt32(lostPathCacheSize))
        sequenceNumbers[index] = sn
        paths[index] = path
    }

    func lostPath(sn: UInt32) -> ObjectIdentifier? {
        let index = Int(sn % UInt32(lostPathCacheSize))
        guard sequenceNumbers[index] == sn else {
            return nil
        }
        return paths[index]
    }
}

struct SrtlaRetransmissionCandidate {
    let score: Int
    let stalled: Bool
    let avoided: Bool
}

func selectSrtlaRetransmissionPath<Link>(
    links: [Link],
    candidate: (Link) -> SrtlaRetransmissionCandidate
) -> Link? {
    var best: Link?
    var bestScore = -1
    var alternate: Link?
    var alternateScore = -1
    var fallback: Link?
    var fallbackScore = -1
    for link in links {
        let path = candidate(link)
        if path.stalled {
            if path.score > fallbackScore {
                fallback = link
                fallbackScore = path.score
            }
            continue
        }
        if path.score > bestScore {
            best = link
            bestScore = path.score
        }
        if !path.avoided, path.score > alternateScore {
            alternate = link
            alternateScore = path.score
        }
    }
    guard let best else {
        return fallback
    }
    if let alternate, alternateScore * alternateMinimumScoreDivisor >= bestScore {
        return alternate
    }
    return best
}
