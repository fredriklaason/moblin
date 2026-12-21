import Foundation

struct EncoderLimit {
    let frames: Range<Int>
    let kbps: UInt32

    init?(_ specification: String) {
        let parts = specification.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 3, let first = Int(parts[0]), let stop = Int(parts[1]),
              first >= 0, first < stop, let rate = UInt32(parts[2]), (500 ... 15000).contains(rate)
        else {
            return nil
        }
        frames = first ..< stop
        kbps = rate
    }

    func apply(_ word: UInt32, frame: Int) -> UInt32 {
        guard frames.contains(frame), word >> 24 == VideoTier.full.rawValue else {
            return word
        }
        return min(word, kbps)
    }
}

enum HandshakeRtt {
    static func sample(reported: Double, handshakeMs: Double, tick: Int, retries: Int = 0,
                       inductionMs: Double? = nil, firstOnly: Bool = false) -> Double
    {
        let estimate = retries == 0 ? handshakeMs / 2 : (inductionMs ?? 0)
        guard tick <= (firstOnly ? 1 : 5), estimate >= 150 else {
            return reported
        }
        return max(reported, min(250, estimate))
    }
}

final class Live: AdaptiveBitrateDelegate, @unchecked Sendable {
    private static let keyframeRequest: UInt32 = 0x8000_0000
    private static let keyframeReport: UInt32 = 0x4000_0000
    private let queue = DispatchQueue(label: "srtla.abr")
    private lazy var timer = SimpleTimer(queue: queue)
    private let target: UInt32
    private let latency: Int32
    private let deliveryAware: Bool
    private let adaptivePacing: Bool
    private var hybridPacing: HybridPacing?
    private let restorePeak: Bool
    private var emergency: EmergencyCut?
    private var controllerLog: FileHandle?
    let trackDelivery: Bool
    private let limit: EncoderLimit?
    private let mode: String
    private let frames: Int
    private let input: String
    private let folder: URL
    private let requestWord: Atomic<UInt32>
    private let recoveryKeyframe = Atomic(false)
    private var bytes: Int64 = 0
    private var transport: Int64
    private var algorithm: AdaptiveBitrate?
    private var adaptive: AdaptiveController?
    private var blend: BlendController?
    private var hybrid: HybridController?
    private var rebound: ReboundController?
    private var fightGuard = FightGuard()
    private var uncalibrated: AdaptiveBitrateSrtFight?
    private var ticks = 0
    private var accelerations = 0
    private var overshoots = 0
    private var handshakeMs = 0.0
    private var handshakeRetries = 0
    private var inductionMs: Double?

    init(input: String, output: String, latency: UInt16) {
        let env = ProcessInfo.processInfo.environment
        self.input = input
        folder = URL(fileURLWithPath: output).deletingLastPathComponent()
        deliveryAware = env["HARNESS_DELIVERY_AWARE"] == "1"
        adaptivePacing = env["HARNESS_ADAPTIVE_PACING"] == "1"
        restorePeak = env["HARNESS_RESTORE_PEAK"] == "1"
        hybridPacing = env["HARNESS_HYBRID_PACING"] == "1" ? HybridPacing() : nil
        if env["HARNESS_EMERGENCY_CUT"] == "1" {
            emergency = EmergencyCut(fastRelease: env["HARNESS_FAST_RELEASE"] == "1")
        }
        trackDelivery = deliveryAware || adaptivePacing || env["HARNESS_EMERGENCY_CUT"] == "1"
            || env["HARNESS_DELIVERY_LOG"] == "1"
        limit = EncoderLimit(env["HARNESS_ENCODER_LIMIT"] ?? "")
        mode = env["HARNESS_ABR"]!
        target = UInt32(env["HARNESS_KBPS"]!)! * 1000
        frames = Int(env["HARNESS_SECONDS"]!)! * 30
        self.latency = Int32(latency)
        transport = Int64(target)
        requestWord = Atomic(VideoTier.full.request(bitrate: min(target, UInt32(adaptiveBitrateStart))))
        if mode == "hybrid" || mode == "blend" {
            algorithm = AdaptiveBitrateSrtFight(targetBitrate: target, delegate: self)
            adaptive = AdaptiveController(target: target, latencyMs: self.latency, mode: "roam")
            if mode == "blend" {
                blend = BlendController(target: target, latencyMs: self.latency)
            } else {
                hybrid = HybridController(target: target, latencyMs: self.latency)
            }
        } else if ["fight", "calibrated", "guarded-fight", "seeded"].contains(mode) {
            algorithm = AdaptiveBitrateSrtFight(targetBitrate: target, delegate: self)
            if mode == "guarded-fight" {
                uncalibrated = AdaptiveBitrateSrtFight(targetBitrate: target, delegate: self)
            }
        } else if mode == "rebound" {
            rebound = ReboundController(target: target, latencyMs: self.latency)
        } else if mode == "surge" {
            rebound = ReboundController(target: target, latencyMs: self.latency, surge: true, deliveryAware: deliveryAware,
                                         capacityProbe: env["HARNESS_CAPACITY_PROBE"] == "1")
        } else if mode == "catchup" {
            rebound = ReboundController(target: target, latencyMs: self.latency, catchUp: true)
        } else if mode == "accelerated" {
            rebound = ReboundController(target: target, latencyMs: self.latency, accelerated: true)
        } else if mode == "belabox" {
            algorithm = AdaptiveBitrateSrtBelabox(targetBitrate: target, delegate: self)
        } else if ["adaptive", "early", "recovery", "roam", "ladder", "survival"].contains(mode) {
            adaptive = AdaptiveController(target: target, latencyMs: self.latency, mode: mode)
        } else {
            requestWord.mutate { $0 = VideoTier.full.request(bitrate: target) }
        }
    }

    func adaptiveBitrateSetVideoStreamBitrate(bitrate: UInt32) {
        guard adaptive == nil, uncalibrated == nil else { return }
        requestWord.mutate { $0 = VideoTier.full.request(bitrate: min(bitrate, target)) }
    }

    func requestRecoveryKeyframe() {
        recoveryKeyframe.mutate { $0 = true }
    }

    func start(client: SrtlaClient, stream: Stream, handshakeMs: Double, handshakeRetries: Int,
               inductionMs: Double?) {
        self.inductionMs = inductionMs
        self.handshakeRetries = handshakeRetries
        self.handshakeMs = handshakeMs
        if trackDelivery {
            let path = folder.appendingPathComponent("controller.csv")
            let header = "uptime_ns,delivered_bps,send_mbps,pending_ms,rtt_ms,in_flight,retries,drops,"
                + "state,requested_bps,applied_bps,delivery_cuts,emergency_cuts,"
                + "fast_steps,restore_steps,pacing_kbps,hold_budget_ms,deadline_releases,"
                + "adaptive_active,smooth_releases,probe_steps,probe_backoffs\n"
            do {
                try Data(header.utf8).write(to: path)
                controllerLog = try FileHandle(forWritingTo: path)
                try controllerLog?.seekToEnd()
            } catch {
                stream.srtlaError(message: "Cannot start controller log: \(error)")
                return
            }
        }
        if let adaptive {
            do {
                try startAdaptive(adaptive, client: client, stream: stream)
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
        let interval = ["fight", "calibrated", "guarded-fight", "seeded", "rebound", "surge", "accelerated", "catchup"]
            .contains(mode) ? 0.2 : 0.02
        timer.startPeriodic(interval: interval) {
            self.ticks += 1
            self.updateController(client: client, stream: stream, stats: stream.stats(), interval: interval,
                                  pendingMs: self.rebound == nil && self.uncalibrated == nil ? 0 : stream.pendingMs())
        }
    }

    private func updateController(client: SrtlaClient, stream: Stream, stats: SrtPerformanceData, interval: Double,
                                  pendingMs: Int64 = 0) {
        if ticks % Int(1 / interval) == 0 {
            let total = client.getTotalByteCount()
            transport = Int64(Double(transport) * 0.7 + Double(8 * (total - bytes)) * 0.3)
            bytes = total
        }
        if let rebound {
            let delivered = trackDelivery ? client.deliveredBps() : nil
            let active = hybridPacing?.update(deliveredBps: delivered, sendMbps: stats.mbpsSendRate,
                                               pendingMs: pendingMs, rttMs: stats.msRtt,
                                               retransmitted: stats.pktRetransTotal,
                                               dropped: stats.pktSndDropTotal) ?? adaptivePacing
            let pacing = adaptivePacing ? stream.updatePacing(deliveredBps: delivered, sendMbps: stats.mbpsSendRate,
                                                              pendingMs: pendingMs, rttMs: stats.msRtt, enabled: active) : nil
            let requested = rebound.update(ReboundSample(
                rttMs: ReboundController.sampleRtt(stats.msRtt, tick: ticks), pendingMs: pendingMs, retransmitted: stats.pktRetransTotal,
                dropped: stats.pktSndDropTotal, sendMbps: stats.mbpsSendRate,
                transportBps: ticks > Int(1 / interval) ? transport : nil, deliveredBps: delivered
            ))
            let bitrate = emergency?.update(requestedBps: requested, deliveredBps: delivered,
                                            sendMbps: stats.mbpsSendRate, pendingMs: pendingMs,
                                            rttMs: stats.msRtt, retransmitted: stats.pktRetransTotal,
                                            dropped: stats.pktSndDropTotal, inFlight: stats.pktFlightSize) ?? requested
            if restorePeak, bitrate < requested {
                rebound.recordEmergencyLimit()
            }
            if let controllerLog {
                let actions = emergency?.stats
                var row: [String] = [String(DispatchTime.now().uptimeNanoseconds), delivered.map { String($0) } ?? "",
                           String(stats.mbpsSendRate), String(pendingMs), String(stats.msRtt),
                           String(stats.pktFlightSize), String(stats.pktRetransTotal), String(stats.pktSndDropTotal),
                           rebound.state, String(requested), String(bitrate), String(rebound.deliveryCuts),
                           String(actions?["cuts"] ?? 0), String(actions?["fastSteps"] ?? 0), String(rebound.restoreSteps)]
                for key in ["rateKbps", "holdBudgetMs", "deadlineReleases"] {
                    row.append(pacing?[key].map { String($0) } ?? "")
                }
                row += [active ? "1" : "0", pacing?["smoothReleases"].map { String($0) } ?? "",
                        String(rebound.probeSteps), String(rebound.probeBackoffs)]
                controllerLog.write(Data((row.joined(separator: ",") + "\n").utf8))
            }
            requestWord.mutate { $0 = VideoTier.full.request(bitrate: UInt32(min(Int64(target), bitrate))) }
            if rebound.state == "catchup" {
                logger.info("ABR catchup step \(rebound.catchUpSteps) to \(bitrate / 1000) kbps at tick \(ticks)")
            }
            logAcceleration(rebound)
            return
        }
        let rtt: Double = switch mode {
        case "calibrated", "guarded-fight", "seeded":
            HandshakeRtt.sample(reported: stats.msRtt, handshakeMs: handshakeMs, tick: ticks,
                                retries: handshakeRetries, inductionMs: inductionMs, firstOnly: mode == "seeded")
        default:
            stats.msRtt
        }
        if ticks == 1, ["fight", "calibrated", "guarded-fight", "seeded"].contains(mode) {
            logger.info("Fight startup: handshake=\(handshakeMs) retries=\(handshakeRetries) "
                + "reported=\(stats.msRtt) applied=\(rtt)")
        }
        func sample(_ value: Double) -> StreamStats {
            StreamStats(rttMs: value, packetsInFlight: Double(stats.pktFlightSize),
                        transportBitrate: transport, latency: latency, mbpsSendRate: stats.mbpsSendRate, relaxed: false)
        }
        algorithm?.update(stats: sample(rtt))
        if let uncalibrated, let algorithm {
            uncalibrated.update(stats: sample(stats.msRtt))
            let wasActive = fightGuard.active
            fightGuard.update(tick: ticks, calibratedMs: rtt, stats: stats, pendingMs: pendingMs)
            if wasActive != fightGuard.active || fightGuard.revokedAt == ticks {
                logger.info("Fight guard revoked tick=\(fightGuard.revokedAt)")
            }
            let selected = fightGuard.active ? algorithm : uncalibrated
            let bitrate = min(target, selected.getCurrentBitrate())
            requestWord.mutate { $0 = VideoTier.full.request(bitrate: bitrate) }
        }
    }

    func controllerStats() -> [String: Int] {
        queue.sync {
            var result = emergency?.stats ?? [:]
            if uncalibrated != nil {
                result["guardRevokedTick"] = fightGuard.revokedAt
                result["guardApplied"] = fightGuard.active || fightGuard.revokedAt > 0 ? 1 : 0
            }
            result["deliveryCuts"] = rebound?.deliveryCuts ?? 0
            result["restoreSteps"] = rebound?.restoreSteps ?? 0
            result["probeSteps"] = rebound?.probeSteps ?? 0
            result["probeBackoffs"] = rebound?.probeBackoffs ?? 0
            if let hybridPacing {
                result.merge(hybridPacing.stats) { _, value in value }
            }
            return result
        }
    }

    private func logAcceleration(_ rebound: ReboundController) {
        if rebound.accelerations > accelerations, let step = rebound.lastAcceleration {
            logger.info("ABR accelerated step \(rebound.accelerations): \(step.from / 1000) -> "
                + "\(step.to / 1000) kbps after \(step.evidence) evidence ticks at tick \(ticks)")
        }
        if rebound.overshoots > overshoots {
            logger.info("ABR accelerated overshoot \(rebound.overshoots): cut to \(rebound.bitrate / 1000) kbps "
                + "(\(rebound.state)) at tick \(ticks), backing off")
        }
        accelerations = rebound.accelerations
        overshoots = rebound.overshoots
    }

    private func startAdaptive(_ adaptive: AdaptiveController, client: SrtlaClient, stream: Stream) throws {
        let header = "ms,bitrate_kbps,age_ms,send_kbps,rtt_ms,base_rtt_ms,in_flight,excess_ms,"
            + "state,trigger,naks,sender_drops,fight_kbps,adaptive_kbps\n"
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
            var bitrate = adaptive.bitrate
            var fight: Int64 = 0
            if let algorithm = self.algorithm {
                self.ticks += 1
                if self.ticks.isMultiple(of: 2) {
                    self.updateController(client: client, stream: stream, stats: stats, interval: AdaptiveController.interval)
                }
                fight = Int64(algorithm.getCurrentBitrate())
                if let hybrid = self.hybrid {
                    bitrate = hybrid.update(stats: stats, pendingMs: Double(age), now: now,
                                            fight: fight, roam: adaptive.bitrate)
                } else if let blend = self.blend {
                    bitrate = blend.update(stats: stats, pendingMs: Double(age), now: now,
                                           fight: fight, roam: adaptive.bitrate)
                }
            }
            let word = adaptive.tier.request(bitrate: UInt32(bitrate))
            self.requestWord.mutate { $0 = word }
            let line = [
                String(Int(now * 1000)), String(bitrate / 1000), String(age),
                String(Int(stats.mbpsSendRate * 1000)), String(stats.msRtt), String(adaptive.baseRtt),
                String(stats.pktFlightSize), String(Int(adaptive.excess)), adaptive.state,
                adaptive.trigger, String(stats.pktRecvNakTotal), String(stats.pktSndDropTotal),
                String(fight / 1000), String(adaptive.bitrate / 1000),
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
        var first = 0
        if let epoch = ProcessInfo.processInfo.environment["HARNESS_EPOCH"].flatMap(Double.init) {
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds) / 1e9 - epoch
            first = max(0, Int(elapsed * 30))
            guard first < frames else { throw "Recovery window ended" }
        }
        helper.arguments = [input, String(frames - first), String(target / 1000), String(first)]
        helper.standardInput = request
        helper.standardOutput = reply
        let sent = folder.appendingPathComponent("encoded.ts")
        try Data().write(to: sent)
        let file = try FileHandle(forWritingTo: sent)
        let csv = folder.appendingPathComponent("bitrate.csv")
        let columns = "frame,target_kbps,ts_bytes,rtt_ms,in_flight,late_ms,tier,keyframe_requested,keyframe\n"
        try Data(columns.utf8).write(to: csv)
        let log = try FileHandle(forWritingTo: csv)
        try log.seekToEnd()
        try helper.run()
        let clock = ContinuousClock()
        var start = clock.now
        for i in first ..< frames {
            let us = i * 1_000_000 / 30
            let deadline = start + .microseconds((i - first) * 1_000_000 / 30)
            let delay = clock.now.duration(to: deadline).microseconds
            if delay > 0 { Thread.sleep(forTimeInterval: Double(delay) / 1e6) }
            let targetWord = requestWord.value
            let word = limit?.apply(targetWord, frame: i) ?? targetWord
            let kbps = word & 0x00FF_FFFF
            let video = word >> 24 != VideoTier.audio.rawValue
            let requested = video && recoveryKeyframe.mutate { pending in
                defer { pending = false }
                return pending
            }
            let command = word | Live.keyframeReport | (requested ? Live.keyframeRequest : 0)
            try request.fileHandleForWriting.write(contentsOf: command.bigEndian.data)
            let header = try reply.fileHandleForReading.exact(4).getUInt32Be()
            let keyframe = header & Live.keyframeRequest != 0
            let size = header & ~Live.keyframeRequest
            guard size < 8_000_000, size % 188 == 0, size > 0 || word >> 24 != 0 else {
                throw "Invalid encoded frame"
            }
            let frame = size == 0 ? Data() : try reply.fileHandleForReading.exact(Int(size))
            if i == first { start = clock.now }
            let late = i == first ? 0 : deadline.duration(to: clock.now).milliseconds
            let stats = stream.stats()
            let line = "\(i),\(kbps),\(size),\(stats.msRtt),\(stats.pktFlightSize),\(late),\(word >> 24),"
                + "\(requested ? 1 : 0),\(keyframe ? 1 : 0)\n"
            try log.write(contentsOf: Data(line.utf8))
            if frame.isEmpty { continue }
            try file.write(contentsOf: frame)
            srtlaClientQueue.async { stream.frame(frame, us: us, keyframe: keyframe) }
        }
        if trackDelivery {
            try queue.sync {
                timer.stop()
                try controllerLog?.close()
                controllerLog = nil
            }
        }
        try file.close()
        try log.close()
        helper.waitUntilExit()
        guard helper.terminationStatus == 0 else { throw "Encoder exited abnormally" }
        srtlaClientQueue.async { stream.endFrames() }
    }
}
