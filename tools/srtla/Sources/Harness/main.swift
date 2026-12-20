import Foundation
import libsrt

func run() throws {
    let args = CommandLine.arguments
    guard (8 ... 9).contains(args.count), let latency = UInt16(args[3]) else {
        throw "Expected input, output, latency, mode, schedule and two or three relay ports"
    }
    let ports = args.dropFirst(6).compactMap { UInt16($0) }
    guard ports.count == args.count - 6 else { throw "Invalid relay ports" }
    let workload = try Workload(path: args[1], schedule: args[5])
    let live = args[5] == "live" ? Live(input: args[1], output: args[2], latency: latency) : nil
    let stream = Stream(workload: workload, live: live, latency: latency, experimental: args[4] == "experimental")
    let receiver = Receiver()
    defer { receiver.stop() }
    try receiver.start(latency: latency)
    stream.run(ports: ports)
    let output = URL(fileURLWithPath: args[2])
    try Data().write(to: output)
    let received = try FileHandle(forWritingTo: output)
    defer { try? received.close() }
    var delays: [Double] = []
    var last: UInt64?
    var maxGap = 0.0
    var previous = -1
    var delivery = Array(repeating: 0, count: live == nil ? workload.times.last! / 1_000_000 + 1 : Int(ProcessInfo.processInfo.environment["HARNESS_SECONDS"]!)!)
    var source = delivery
    var gaps = delivery.map { _ in 0.0 }
    while true {
        let (sequence, packet) = try receiver.read()
        let now = DispatchTime.now().uptimeNanoseconds
        guard packet.count >= 188 else { throw "Short packet" }
        let (index, stamp, us) = try stream.delivery(sequence: sequence)
        if stamp == 0 { break }
        guard index > previous else { throw "Duplicate or out-of-order delivery" }
        previous = index
        let second = us / 1_000_000
        delivery[second] += 1
        delays.append(Double(now - stamp) / 1e6)
        if let last {
            gaps[second] = max(gaps[second], Double(now - last) / 1e6)
            maxGap = max(maxGap, gaps[second])
        }
        last = now
        let payload = packet.dropFirst(workload.paced ? 0 : 188)
        try received.write(contentsOf: payload)
    }
    try received.synchronize()
    let times = stream.sourceTimes()
    let expected = times.count
    for us in times { source[us / 1_000_000] += 1 }
    let path = live == nil ? args[1] : output.deletingLastPathComponent().appendingPathComponent("encoded.ts").path
    let identical = FileManager.default.contentsEqual(atPath: path, andPath: output.path)
    let stats = stream.stats()
    delays.sort()
    let result: [String: Any] = [
        "sent": expected, "received": delays.count, "identical": identical && delays.count == expected,
        "max_gap_ms": maxGap, "p95_ms": delays.isEmpty ? 0 : delays[delays.count * 95 / 100],
        "sender_retransmits": stats.pktRetransTotal, "naks": stats.pktRecvNakTotal,
        "sender_drops": stats.pktSndDropTotal, "relay_restarts": stream.restartCounts(ports: ports),
        "source_per_second": source, "delivered_per_second": delivery, "gap_ms_per_second": gaps,
    ]
    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result) + Data([10]))
}

do {
    try run()
} catch {
    logger.info("\(error)")
    exit(2)
}
