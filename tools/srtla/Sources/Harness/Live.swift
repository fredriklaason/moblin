import Foundation

final class Live: AdaptiveBitrateDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "srtla.abr")
    private lazy var timer = SimpleTimer(queue: queue)
    private let target: UInt32
    private let latency: Int32
    private let mode: String
    private let frames: Int
    private let input: String
    private let folder: URL
    private let rate: Atomic<UInt32>
    private var bytes: Int64 = 0
    private var transport: Int64
    private var algorithm: AdaptiveBitrate?
    private var adaptive: AdaptiveController?
    private var ticks = 0

    init(input: String, output: String, latency: UInt16) {
        let env = ProcessInfo.processInfo.environment
        self.input = input
        folder = URL(fileURLWithPath: output).deletingLastPathComponent()
        mode = env["HARNESS_ABR"]!
        target = UInt32(env["HARNESS_KBPS"]!)! * 1000
        frames = Int(env["HARNESS_SECONDS"]!)! * 30
        self.latency = Int32(latency)
        transport = Int64(target)
        rate = Atomic(min(target, UInt32(adaptiveBitrateStart)))
        if mode == "fight" {
            algorithm = AdaptiveBitrateSrtFight(targetBitrate: target, delegate: self)
        } else if mode == "belabox" {
            algorithm = AdaptiveBitrateSrtBelabox(targetBitrate: target, delegate: self)
        } else if mode == "adaptive" {
            adaptive = AdaptiveController(target: target, latencyMs: self.latency)
        } else {
            rate.mutate { $0 = target }
        }
    }

    func adaptiveBitrateSetVideoStreamBitrate(bitrate: UInt32) {
        rate.mutate { $0 = min(bitrate, target) }
    }

    func start(client: SrtlaClient, stream: Stream) {
        if let adaptive {
            do {
                try startAdaptive(adaptive, stream: stream)
            } catch {
                stream.srtlaError(message: "Cannot start adaptive log: \(error)")
                return
            }
        } else {
            startController(client: client, stream: stream)
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try self.encode(stream)
            } catch {
                stream.srtlaError(message: "Encoder failed \(error)")
            }
        }
    }

    private func startController(client: SrtlaClient, stream: Stream) {
        let interval = mode == "fight" ? 0.2 : 0.02
        timer.startPeriodic(interval: interval) {
            self.ticks += 1
            if self.ticks % Int(1 / interval) == 0 {
                let total = client.getTotalByteCount()
                self.transport = Int64(Double(self.transport) * 0.7 + Double(8 * (total - self.bytes)) * 0.3)
                self.bytes = total
            }
            let stats = stream.stats()
            self.algorithm?.update(stats: StreamStats(
                rttMs: stats.msRtt, packetsInFlight: Double(stats.pktFlightSize),
                transportBitrate: self.transport, latency: self.latency,
                mbpsSendRate: stats.mbpsSendRate, relaxed: false
            ))
        }
    }

    private func startAdaptive(_ adaptive: AdaptiveController, stream: Stream) throws {
        let header = "ms,bitrate_kbps,age_ms,send_kbps,rtt_ms,base_rtt_ms,in_flight,excess_ms,"
            + "state\n"
        let path = folder.appendingPathComponent("adaptive.csv")
        try Data(header.utf8).write(to: path)
        let log = try FileHandle(forWritingTo: path)
        try log.seekToEnd()
        let start = ContinuousClock.now
        timer.startPeriodic(interval: AdaptiveController.interval) {
            let now = start.duration(to: .now).seconds
            let stats = stream.stats()
            let age = stream.pendingMs()
            adaptive.update(stats: stats, pendingMs: Double(age), now: now)
            self.rate.mutate { $0 = UInt32(adaptive.bitrate) }
            let line = [
                String(Int(now * 1000)), String(adaptive.bitrate / 1000), String(age),
                String(Int(stats.mbpsSendRate * 1000)), String(stats.msRtt), String(adaptive.baseRtt),
                String(stats.pktFlightSize), String(Int(adaptive.excess)), adaptive.state,
            ].joined(separator: ",") + "\n"
            do {
                try log.write(contentsOf: Data(line.utf8))
            } catch {
                stream.srtlaError(message: "Cannot write adaptive log: \(error)")
            }
        }
    }

    private func encode(_ stream: Stream) throws {
        let helper = Process()
        let request = Pipe()
        let reply = Pipe()
        helper.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HARNESS_ENCODER"]!)
        helper.arguments = [input, String(frames), String(target / 1000)]
        helper.standardInput = request
        helper.standardOutput = reply
        let sent = folder.appendingPathComponent("encoded.ts")
        try Data().write(to: sent)
        let file = try FileHandle(forWritingTo: sent)
        let csv = folder.appendingPathComponent("bitrate.csv")
        try Data("frame,target_kbps,ts_bytes,rtt_ms,in_flight,late_ms\n".utf8).write(to: csv)
        let log = try FileHandle(forWritingTo: csv)
        try log.seekToEnd()
        try helper.run()
        let clock = ContinuousClock()
        var start = clock.now
        for i in 0 ..< frames {
            let us = i * 1_000_000 / 30
            let deadline = start + .microseconds(us)
            let delay = clock.now.duration(to: deadline).microseconds
            if delay > 0 { Thread.sleep(forTimeInterval: Double(delay) / 1e6) }
            let kbps = max(rate.value / 1000, 1)
            try request.fileHandleForWriting.write(contentsOf: kbps.bigEndian.data)
            let size = try reply.fileHandleForReading.exact(4).getUInt32Be()
            guard size > 0, size < 8_000_000, size % 188 == 0 else { throw "Invalid encoded frame" }
            let frame = try reply.fileHandleForReading.exact(Int(size))
            if i == 0 { start = clock.now }
            let late = (start + .microseconds(us)).duration(to: clock.now).milliseconds
            let stats = stream.stats()
            let line = "\(i),\(kbps),\(size),\(stats.msRtt),\(stats.pktFlightSize),\(late)\n"
            try log.write(contentsOf: Data(line.utf8))
            try file.write(contentsOf: frame)
            srtlaClientQueue.async { stream.frame(frame, us: us) }
        }
        try file.close()
        try log.close()
        helper.waitUntilExit()
        guard helper.terminationStatus == 0 else { throw "Encoder exited abnormally" }
        srtlaClientQueue.async { stream.endFrames() }
    }
}
