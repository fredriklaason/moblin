import Foundation
import Network

struct SrtlaReconnectWait: Equatable {
    let attempt: UInt64
    let probe: Bool
    let delay: Double
}

enum SrtlaReconnectAction: Equatable {
    case none
    case wait(SrtlaReconnectWait)
    case reconnect(attempt: UInt64)
}

func srtlaReconnectEarliestDelay(failures: Int, maximum: Double) -> Double {
    guard failures > 1 else {
        return 0
    }
    return min(0.5 * Double(1 << min(failures - 2, 8)), maximum)
}

func srtlaReconnectProbeInterval(round: Int) -> Double {
    switch round {
    case 0:
        0.25
    case 1:
        0.5
    default:
        1
    }
}

func isSrtlaReconnectProbeResponse(packet: Data) -> Bool {
    guard packet.count >= srtControlTypeSize, !isSrtDataPacket(packet: packet) else {
        return false
    }
    switch SrtlaPacketType(rawValue: getSrtControlPacketType(packet: packet)) {
    case .regNgp, .regErr, .regNak:
        return true
    default:
        return false
    }
}

func createSrtlaReconnectProbe() -> Data {
    let groupId = Data.random(length: 256)
    var packet = createSrtlaPacket(type: .reg2, length: srtControlTypeSize + groupId.count)
    packet[srtControlTypeSize...] = groupId
    return packet
}

struct SrtlaReconnectSupervisor {
    private enum Phase {
        case stopped
        case connecting
        case connected(since: ContinuousClock.Instant)
        case waiting(earliest: ContinuousClock.Instant, deadline: ContinuousClock.Instant, responded: Bool)
    }

    private let defaultDelay: Double
    private let stableTime: Double
    private var phase: Phase = .stopped
    private(set) var attempt: UInt64 = 0
    private(set) var failures = 0

    init(defaultDelay: Double = 5, stableTime: Double = 10) {
        self.defaultDelay = defaultDelay
        self.stableTime = stableTime
    }

    var isWaiting: Bool {
        if case .waiting = phase {
            return true
        }
        return false
    }

    var isStopped: Bool {
        if case .stopped = phase {
            return true
        }
        return false
    }

    mutating func start() {
        switch phase {
        case .stopped:
            failures = 0
        case .waiting:
            break
        case .connecting, .connected:
            return
        }
        attempt += 1
        phase = .connecting
    }

    mutating func connected(now: ContinuousClock.Instant) {
        guard case .connecting = phase else {
            return
        }
        phase = .connected(since: now)
    }

    mutating func disconnected(now: ContinuousClock.Instant) -> SrtlaReconnectAction {
        switch phase {
        case .stopped, .waiting:
            return .none
        case .connecting:
            failures += 1
        case let .connected(since):
            failures = since.duration(to: now) >= .seconds(stableTime) ? 1 : failures + 1
        }
        attempt += 1
        let earliest = srtlaReconnectEarliestDelay(failures: failures, maximum: defaultDelay)
        phase = .waiting(earliest: now + .seconds(earliest),
                         deadline: now + .seconds(defaultDelay),
                         responded: false)
        return .wait(SrtlaReconnectWait(attempt: attempt, probe: earliest < defaultDelay, delay: defaultDelay))
    }

    mutating func pathResponded(attempt: UInt64, now: ContinuousClock.Instant) -> SrtlaReconnectAction {
        guard attempt == self.attempt, case let .waiting(earliest, deadline, responded) = phase,
              !responded
        else {
            return .none
        }
        if now >= earliest {
            phase = .connecting
            return .reconnect(attempt: attempt)
        }
        phase = .waiting(earliest: earliest, deadline: deadline, responded: true)
        return .wait(SrtlaReconnectWait(attempt: attempt, probe: false, delay: seconds(now.duration(to: earliest))))
    }

    mutating func timerExpired(attempt: UInt64, now: ContinuousClock.Instant) -> SrtlaReconnectAction {
        guard attempt == self.attempt, case let .waiting(earliest, deadline, responded) = phase else {
            return .none
        }
        let due = responded ? earliest : deadline
        guard now >= due else {
            return .wait(SrtlaReconnectWait(attempt: attempt,
                                            probe: !responded && earliest < deadline,
                                            delay: seconds(now.duration(to: due))))
        }
        phase = .connecting
        return .reconnect(attempt: attempt)
    }

    mutating func stop() {
        attempt += 1
        failures = 0
        phase = .stopped
    }

    private func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

protocol SrtlaReconnectProbing: AnyObject {
    func start(onResponse: @escaping @Sendable (String) -> Void)
    func stop()
}

protocol SrtlaReconnectScheduling: AnyObject {
    func schedule(after delay: Double, handler: @escaping @Sendable () -> Void)
    func cancel()
}

extension SimpleTimer: SrtlaReconnectScheduling {
    func schedule(after delay: Double, handler: @escaping @Sendable () -> Void) {
        startSingleShot(timeout: delay, handler: handler)
    }

    func cancel() {
        stop()
    }
}

func srtlaExcludedProbePaths(_ priorities: SettingsStreamSrtConnectionPriorities) -> Set<String> {
    guard priorities.enabled else {
        return []
    }
    return Set(priorities.priorities.filter { !$0.enabled && $0.relayId == nil }.map { priority in
        ["Cellular", "WiFi"].contains(priority.name) ? priority.name : "Ethernet"
    })
}

final class SrtlaPathProber: SrtlaReconnectProbing, @unchecked Sendable {
    private let excluded: Set<String>
    private let host: NWEndpoint.Host
    private let port: NWEndpoint.Port
    private let queue: DispatchQueue
    private let timer: SimpleTimer
    private var paths: [(name: String, connection: NWConnection)] = []
    private var ready: Set<ObjectIdentifier> = []
    private var round = 0
    private var onResponse: (@Sendable (String) -> Void)?

    init(host: String, port: UInt16, excluded: Set<String> = [], queue: DispatchQueue = srtlaClientQueue) {
        self.excluded = excluded
        self.host = NWEndpoint.Host(host)
        self.port = NWEndpoint.Port(rawValue: port) ?? .any
        self.queue = queue
        timer = SimpleTimer(queue: queue)
    }

    func start(onResponse: @escaping @Sendable (String) -> Void) {
        queue.async { [weak self] in
            guard let self, self.onResponse == nil else {
                return
            }
            self.onResponse = onResponse
            self.round = 0
            let types: [(String, NWInterface.InterfaceType)] = [
                ("Cellular", .cellular),
                ("WiFi", .wifi),
                ("Ethernet", .wiredEthernet),
                ("Loopback", .loopback),
            ]
            for (name, type) in types where !self.excluded.contains(name) {
                let parameters = NWParameters.udp
                parameters.requiredInterfaceType = type
                let connection = NWConnection(host: self.host, port: self.port, using: parameters)
                connection.stateUpdateHandler = { [weak self, weak connection] state in
                    guard let self, let connection else {
                        return
                    }
                    self.handleState(name: name, connection: connection, state: state)
                }
                self.paths.append((name, connection))
                connection.start(queue: self.queue)
            }
            self.scheduleProbe()
        }
    }

    func stop() {
        queue.async {
            self.onResponse = nil
            self.timer.stop()
            for path in self.paths {
                path.connection.stateUpdateHandler = nil
                path.connection.cancel()
            }
            self.paths.removeAll()
            self.ready.removeAll()
        }
    }

    private func handleState(name: String, connection: NWConnection, state: NWConnection.State) {
        guard onResponse != nil else {
            return
        }
        switch state {
        case .ready:
            ready.insert(ObjectIdentifier(connection))
            send(connection: connection)
            receive(name: name, connection: connection)
        case .failed, .cancelled:
            ready.remove(ObjectIdentifier(connection))
        default:
            break
        }
    }

    private func scheduleProbe() {
        timer.startSingleShot(timeout: srtlaReconnectProbeInterval(round: round)) { [weak self] in
            guard let self, self.onResponse != nil else {
                return
            }
            self.round += 1
            for path in self.paths where self.ready.contains(ObjectIdentifier(path.connection)) {
                self.send(connection: path.connection)
            }
            self.scheduleProbe()
        }
    }

    private func send(connection: NWConnection) {
        connection.send(content: createSrtlaReconnectProbe(), completion: .contentProcessed { _ in })
    }

    private func receive(name: String, connection: NWConnection) {
        connection.receiveMessage { [weak self, weak connection] data, _, _, error in
            guard let self, let connection, let onResponse = self.onResponse else {
                return
            }
            if let data, isSrtlaReconnectProbeResponse(packet: data) {
                logger.info("srtla: Reconnect probe answered on \(name)")
                self.onResponse = nil
                onResponse(name)
            } else if error == nil {
                self.receive(name: name, connection: connection)
            }
        }
    }
}

final class SrtlaReconnector: @unchecked Sendable {
    private let queue: DispatchQueue
    private let timer: any SrtlaReconnectScheduling
    private let now: @Sendable () -> ContinuousClock.Instant
    private var supervisor: SrtlaReconnectSupervisor
    private var prober: (any SrtlaReconnectProbing)?
    var onReconnect: (@Sendable () -> Void)?

    init(queue: DispatchQueue = .main,
         defaultDelay: Double = 5,
         timer: (any SrtlaReconnectScheduling)? = nil,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now })
    {
        self.queue = queue
        self.timer = timer ?? SimpleTimer(queue: queue)
        self.now = now
        supervisor = SrtlaReconnectSupervisor(defaultDelay: defaultDelay)
    }

    var isWaiting: Bool {
        supervisor.isWaiting
    }

    var failures: Int {
        supervisor.failures
    }

    func start() {
        guard supervisor.isStopped || supervisor.isWaiting else {
            return
        }
        supervisor.start()
        timer.cancel()
        stopProber()
    }

    func connected() {
        supervisor.connected(now: now())
    }

    func disconnected(prober: (any SrtlaReconnectProbing)?) -> Bool {
        let action = supervisor.disconnected(now: now())
        guard action != .none else {
            return false
        }
        stopProber()
        if case let .wait(wait) = action, wait.probe, let prober {
            self.prober = prober
            let attempt = wait.attempt
            prober.start { [weak self] _ in
                guard let self else {
                    return
                }
                self.queue.async {
                    self.apply(self.supervisor.pathResponded(attempt: attempt, now: self.now()))
                }
            }
        }
        apply(action)
        return true
    }

    func stop() {
        supervisor.stop()
        timer.cancel()
        stopProber()
    }

    private func apply(_ action: SrtlaReconnectAction) {
        switch action {
        case .none:
            break
        case let .wait(wait):
            if !wait.probe {
                stopProber()
            }
            let attempt = wait.attempt
            timer.schedule(after: wait.delay) { [weak self] in
                guard let self else {
                    return
                }
                self.apply(self.supervisor.timerExpired(attempt: attempt, now: self.now()))
            }
        case .reconnect:
            timer.cancel()
            stopProber()
            onReconnect?()
        }
    }

    private func stopProber() {
        prober?.stop()
        prober = nil
    }
}

struct ActiveSrtlaSession<Client: AnyObject & Sendable>: Sendable {
    private let current = Atomic<Client?>(nil)

    var client: Client? {
        get { current.value }
        nonmutating set { current.mutate { $0 = newValue } }
    }

    func deliver(from source: Client, handler: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async {
            guard source === client else {
                return
            }
            handler()
        }
    }
}
