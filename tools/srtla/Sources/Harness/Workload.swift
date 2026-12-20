import Foundation

struct Frame: Decodable {
    let us: Int
    let end: Int
}

struct Workload {
    let media: Data
    let paced: Bool
    var times: [Int] = []
    var offsets = [0]

    init(path: String, schedule: String) throws {
        if schedule == "live" { media = Data(); paced = true; return }
        media = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
        paced = schedule != "-"
        if paced {
            let data = try Data(contentsOf: URL(fileURLWithPath: schedule))
            let frames = try JSONDecoder().decode([Frame].self, from: data)
            for frame in frames {
                guard frame.us >= (times.last ?? 0), frame.end > offsets.last!, frame.end <= media.count,
                      frame.end.isMultiple(of: 188)
                else { throw "Invalid TS frame schedule" }
                while offsets.last! < frame.end {
                    times.append(frame.us)
                    offsets.append(min(offsets.last! + 1316, frame.end))
                }
            }
        } else {
            for offset in stride(from: 0, to: media.count, by: 1128) {
                times.append(times.count * 2000)
                offsets.append(min(offset + 1128, media.count))
            }
        }
        guard !times.isEmpty, offsets.last == media.count else { throw "Incomplete TS frame schedule" }
    }

    func payload(_ index: Int) -> Data {
        media[offsets[index] ..< offsets[index + 1]]
    }
}
