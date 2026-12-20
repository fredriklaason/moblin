import Foundation
import libsrt

func run() throws {
    let args = CommandLine.arguments
    if args.count == 3, args[1] == "reconnect", let port = UInt16(args[2]) {
        runReconnect(port: port)
        return
    }
    guard (8 ... 9).contains(args.count), let latency = UInt16(args[3]) else {
        throw "Expected input, output, latency, mode, schedule and two or three relay ports"
    }
    let ports = args.dropFirst(6).compactMap { UInt16($0) }
    guard ports.count == args.count - 6 else { throw "Invalid relay ports" }
    let workload = try Workload(path: args[1], schedule: args[5])
    let live = args[5] == "live" ? Live(input: args[1], output: args[2], latency: latency) : nil
    let stream = Stream(workload: workload, live: live, latency: latency, mode: args[4])
    let receiver = Receiver()
    defer { receiver.stop() }
    try receiver.start(latency: latency)
    stream.run(ports: ports)
    let output = URL(fileURLWithPath: args[2])
    try Data().write(to: output)
    let received = try FileHandle(forWritingTo: output)
    defer { try? received.close() }
    var arrivals: FileHandle?
    if ProcessInfo.processInfo.environment["HARNESS_RECOVERY"] == "1" {
        let path = output.deletingLastPathComponent().appendingPathComponent("arrivals.csv")
        try Data("frame,uptime_ns\n".utf8).write(to: path)
        arrivals = try FileHandle(forWritingTo: path)
        try arrivals?.seekToEnd()
    }
    defer { try? arrivals?.close() }
    var delays: [Double] = []
    var last: UInt64?
    var maxGap = 0.0
    var previous = -1
    var firstRead: UInt64?
    var arrivalBytes: [Int] = []
    var missing: FileHandle?
    if ProcessInfo.processInfo.environment["HARNESS_PACKETS"] == "1" {
        let path = output.deletingLastPathComponent().appendingPathComponent("missing.csv")
        try Data("first,last\n".utf8).write(to: path)
        missing = try FileHandle(forWritingTo: path)
        try missing?.seekToEnd()
    }
    defer { try? missing?.close() }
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
        if index > previous + 1 {
            try missing?.write(contentsOf: Data("\(previous + 1),\(index - 1)\n".utf8))
        }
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
        if firstRead == nil { firstRead = now }
        let bin = Int((now - firstRead!) / 1_000_000_000)
        while arrivalBytes.count <= bin { arrivalBytes.append(0) }
        arrivalBytes[bin] += payload.count
        try received.write(contentsOf: payload)
        if let arrivals {
            let frame = (us * 30 + 500_000) / 1_000_000
            try arrivals.write(contentsOf: Data("\(frame),\(now)\n".utf8))
        }
    }
    try received.synchronize()
    let times = stream.sourceTimes()
    let expected = times.count
    if expected > previous + 1 {
        try missing?.write(contentsOf: Data("\(previous + 1),\(expected - 1)\n".utf8))
    }
    for us in times { source[us / 1_000_000] += 1 }
    let path = live == nil ? args[1] : output.deletingLastPathComponent().appendingPathComponent("encoded.ts").path
    let identical = FileManager.default.contentsEqual(atPath: path, andPath: output.path)
    let stats = stream.stats()
    delays.sort()
    let result: [String: Any] = [
        "sent": expected, "received": delays.count, "identical": identical && delays.count == expected,
        "max_gap_ms": maxGap, "p95_ms": delays.isEmpty ? 0 : delays[delays.count * 95 / 100],
        "sender_retransmits": stats.pktRetransTotal, "naks": stats.pktRecvNakTotal,
        "paced_replay_stats": stream.replayStats(), "keyframe_stats": stream.keyframeStats(),
        "second_chance_sent": stream.secondChanceCount(),
        "keyframe_retries": stream.keyframeRetryCount(),
        "rejoin_stats": stream.rejoinStats(),
        "controller_stats": live?.controllerStats() ?? [:],
        "pacing_stats": stream.pacingStats(),
        "repair_requests": stream.repairRequests(), "repair_suppressed": stream.repairSuppressed(),
        "sender_drops": stats.pktSndDropTotal, "relay_restarts": stream.restartCounts(ports: ports),
        "arrival_bytes_per_second": arrivalBytes,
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
