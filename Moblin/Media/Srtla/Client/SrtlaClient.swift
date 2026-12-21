// SRTLA is a bonding protocol on top of SRT.
// Designed by rationalsa for the BELABOX project.
// https://github.com/BELABOX/srtla

import Foundation
import Network

protocol SrtlaDelegate: AnyObject {
    func srtlaReady(client: SrtlaClient, port: UInt16)
    func srtlaError(client: SrtlaClient, message: String)
    func srtlaReceivedPacket(client: SrtlaClient, packet: Data)
    func moblinkStreamerDestinationAddress(address: String, port: UInt16)
    func moblinkStreamerRestartTunnel(relayId: UUID)
}

private enum State {
    case idle
    case waitForRemoteSocketConnected
    case waitForProbe
    case waitForGroupId
    case waitForRegistered
    case waitForLocalSocketListening
    case running
}

class SrtlaNetworkInterfaces {
    var names: [String: String] = [:]
}

let srtlaClientQueue = DispatchQueue(label: "com.eerimoq.srtla-client")

let srtlaGroupExpiredMessage = "SRTLA group expired"

struct SrtlaGroupExpiry<Path: Hashable> {
    private let settleTime = Duration.seconds(2)
    private let window = Duration.seconds(10)
    private var established: ContinuousClock.Instant?
    private var rejections: [Path: ContinuousClock.Instant] = [:]

    mutating func establish(now: ContinuousClock.Instant) {
        established = now
        rejections.removeAll()
    }

    mutating func confirm() {
        rejections.removeAll()
    }

    mutating func reset() {
        established = nil
        rejections.removeAll()
    }

    mutating func reject(path: Path, now: ContinuousClock.Instant, registered: [Path]) -> Bool {
        guard let established, established.duration(to: now) >= settleTime else {
            return false
        }
        rejections = rejections.filter { registered.contains($0.key) && $0.value.duration(to: now) < window }
        guard registered.contains(path) else {
            return false
        }
        rejections[path] = now
        return registered.allSatisfy { rejections[$0] != nil }
    }
}

struct SrtlaGroupCreationRetry {
    private let maximumAttempts: Int
    private let initialDelay: Double
    private let maximumDelay = 2.0
    private(set) var attempts = 1

    init(maximumAttempts: Int, initialDelay: Double) {
        self.maximumAttempts = maximumAttempts
        self.initialDelay = initialDelay
    }

    func delay() -> Double {
        min(initialDelay * Double(1 << min(attempts - 1, 8)), maximumDelay)
    }

    mutating func attempt() -> Bool {
        guard attempts < maximumAttempts else {
            return false
        }
        attempts += 1
        return true
    }
}

func srtlaRetryScore(score: Int, rtt: Int) -> Int {
    guard score > 0, rtt > 0, rtt < 300 else {
        return score
    }
    return score * 300 / max(50, rtt)
}

func srtlaPrefersConfirmedRetransmissions(option: Bool?, refreshesRegistration: Bool) -> Bool {
    option ?? refreshesRegistration
}

func isSrtlaPathDeferred(stalled: Bool, awaitingRegistration: Bool, preferConfirmed: Bool) -> Bool {
    stalled || (preferConfirmed && awaitingRegistration)
}

struct SrtlaRemoteCandidate {
    let score: Int
    let deferred: Bool
}

func selectSrtlaRemoteConnection<Link>(
    links: [Link],
    candidate: (Link) -> SrtlaRemoteCandidate
) -> Link? {
    var selected: Link?
    var selectedScore = -1
    var fallback: Link?
    var fallbackScore = -1
    for link in links {
        let path = candidate(link)
        guard path.score >= 0 else {
            continue
        }
        if path.deferred {
            if path.score > fallbackScore {
                fallback = link
                fallbackScore = path.score
            }
        } else if path.score > selectedScore {
            selected = link
            selectedScore = path.score
        }
    }
    return selected ?? fallback
}

class SrtlaClient: NSObject, @unchecked Sendable {
    private var remoteConnections: [RemoteConnection] = []
    private var localListener: LocalListener?
    private weak let delegate: (any SrtlaDelegate)?
    private let refreshRegistration: Bool
    private let recoverGroup: Bool
    private let adaptiveRegistration: Bool
    private let rapidRegistration: Bool
    var onRegistrationRefresh: ((SrtlaLinkEstimate?) -> Void)?
    private let preferConfirmedRetransmissions: Bool?
    private let estimateLinkCapacity: Bool
    private var hasDeliveryEstimate = false
    private var groupExpiry = SrtlaGroupExpiry<ObjectIdentifier>()
    private var registrationRetry = SrtlaGroupCreationRetry(maximumAttempts: 1, initialDelay: 1)
    private var registrationTimer = SimpleTimer(queue: srtlaClientQueue)
    private var probedConnections: [RemoteConnection] = []
    private let lowDelayRetries: Bool
    private let earlyFailover: Bool
    private let adaptiveHealth: Bool
    private let preferResponsiveLinks: Bool
    private let preferAlternateRetransmissions: Bool
    private var lostPaths: SrtlaLostPathCache?
    private let passThrough: Bool
    private let gradualRejoin: Bool
    private var retiredRejoinStats: [String: Int] = [:]
    private var connectTimer = SimpleTimer(queue: srtlaClientQueue)
    private var state: State = .idle {
        didSet {
            logger.debug("srtla: State \(oldValue) -> \(state)")
            if recoverGroup, state == .running, oldValue != .running {
                groupExpiry.establish(now: .now)
            }
        }
    }

    private let networkPathMonitor = NWPathMonitor()
    private let mpegtsPacketsPerPacket: Int
    private let packetPadding: Bool
    private var host: String = ""
    private var port: Int = 0
    private var groupId: Data?

    private var totalByteCount: Int64 = 0
    private var networkInterfaces: SrtlaNetworkInterfaces
    private var connectionPriorities: [SettingsStreamSrtConnectionPriority]
    private var latestFlushDataPacketsTime = ContinuousClock.now
    private var srtAckDeduplicator = SrtAckDeduplicator()
    private let srtImplementation: SettingsStreamSrtImplementation
    private let srtlaImplementation: SettingsStreamSrtlaImplementation

    init(
        delegate: any SrtlaDelegate,
        passThrough: Bool,
        mpegtsPacketsPerPacket: Int,
        packetPadding: Bool,
        networkInterfaceNames: [SettingsNetworkInterfaceName],
        connectionPriorities: SettingsStreamSrtConnectionPriorities,
        srtImplementation: SettingsStreamSrtImplementation,
        srtlaImplementation: SettingsStreamSrtlaImplementation,
        preferResponsiveLinks: Bool = false,
        preferAlternateRetransmissions: Bool = false,
        refreshRegistration: Bool = false,
        recoverGroup: Bool = false,
        adaptiveRegistration: Bool = false,
        rapidRegistration: Bool = false,
        estimateLinkCapacity: Bool = false,
        preferConfirmedRetransmissions: Bool? = nil,
        earlyFailover: Bool = false,
        lowDelayRetries: Bool = false,
        adaptiveHealth: Bool = false,
        gradualRejoin: Bool = false
    ) {
        self.gradualRejoin = gradualRejoin && !passThrough
        self.adaptiveHealth = adaptiveHealth && !passThrough
        self.lowDelayRetries = lowDelayRetries
        self.earlyFailover = earlyFailover
        self.preferConfirmedRetransmissions = preferConfirmedRetransmissions
        self.estimateLinkCapacity = estimateLinkCapacity && !passThrough
        self.delegate = delegate
        self.refreshRegistration = refreshRegistration && !passThrough
        self.recoverGroup = recoverGroup && !passThrough
        self.adaptiveRegistration = (adaptiveRegistration || rapidRegistration) && !passThrough
        self.rapidRegistration = rapidRegistration && !passThrough
        self.preferResponsiveLinks = preferResponsiveLinks
        self.preferAlternateRetransmissions = preferAlternateRetransmissions && !passThrough
        self.passThrough = passThrough
        self.mpegtsPacketsPerPacket = mpegtsPacketsPerPacket
        self.packetPadding = packetPadding
        networkInterfaces = .init()
        self.connectionPriorities = .init()
        self.srtImplementation = srtImplementation
        self.srtlaImplementation = srtlaImplementation
        super.init()
        setNetworkInterfaceNames(networkInterfaceNames: networkInterfaceNames)
        updateConnectionPriorities(connectionPriorities: connectionPriorities)
        logger.debug("srtla: SRT instead of SRTLA: \(passThrough)")
        if passThrough {
            remoteConnections.append(RemoteConnection(
                type: nil,
                mpegtsPacketsPerPacket: mpegtsPacketsPerPacket,
                packetPadding: packetPadding,
                interface: nil,
                networkInterfaces: networkInterfaces,
                priority: 1.0
            ))
        }
    }

    deinit {
        logger.debug("srtla: srtla deinit")
    }

    func start(uri: String, timeout: Double, dnsLookupStrategy: SettingsDnsLookupStrategy) {
        srtlaClientQueue.async {
            guard let url = URL(string: uri), var host = url.host, let port = url.port else {
                logger.info("srtla: Malformed URL")
                return
            }
            if IPv4Address(host) == nil, IPv6Address(host) == nil {
                logger.info("dns: Lookup strategy \(dnsLookupStrategy)")
                switch dnsLookupStrategy {
                case .ipv4:
                    host = performDnsLookup(host: host, family: .ipv4) ?? host
                case .ipv6:
                    host = performDnsLookup(host: host, family: .ipv6) ?? host
                case .ipv4AndIpv6:
                    host = performDnsLookup(host: host, family: .unspec) ?? host
                case .system:
                    break
                }
            }
            if !self.passThrough {
                self.networkPathMonitor.pathUpdateHandler = self.handleNetworkPathUpdate(path:)
                self.networkPathMonitor.start(queue: srtlaClientQueue)
            }
            self.totalByteCount = 0
            self.hasDeliveryEstimate = false
            self.srtAckDeduplicator = .init()
            self.lostPaths = self.preferAlternateRetransmissions ? .init() : nil
            self.groupExpiry.reset()
            self.stopRegistrationRetry()
            self.host = host
            self.port = port
            logger.info("srtla: Using destination address \(host) and port \(port)")
            for connection in self.remoteConnections {
                self.startRemote(connection: connection,
                                 host: NWEndpoint.Host(host),
                                 port: NWEndpoint.Port(integer: port))
            }
            logger.debug("srtla: Setting connect timer to \(timeout) seconds")
            self.connectTimer.startSingleShot(timeout: timeout) {
                logger.debug("srtla: Connect timer expired after \(timeout) seconds")
                self.onDisconnected(message: "connect timer expired")
            }
            self.state = .waitForRemoteSocketConnected
            self.delegate?.moblinkStreamerDestinationAddress(address: host, port: UInt16(clamping: port))
        }
    }

    func stop() {
        srtlaClientQueue.async {
            for connection in self.remoteConnections {
                self.stopRemote(connection: connection)
            }
            self.remoteConnections = []
            self.stopRegistrationRetry()
            self.groupExpiry.reset()
            self.stopListener()
            self.cancelConnectTimer()
            self.state = .idle
            self.networkPathMonitor.cancel()
        }
    }

    func addMoblink(endpoint: NWEndpoint, id: UUID, name: String) {
        guard case let .hostPort(host, port) = endpoint else {
            return
        }
        srtlaClientQueue.async {
            guard self.state != .idle else {
                return
            }
            let remoteConnection = RemoteConnection(
                type: .other,
                mpegtsPacketsPerPacket: self.mpegtsPacketsPerPacket,
                packetPadding: self.packetPadding,
                interface: nil,
                networkInterfaces: self.networkInterfaces,
                priority: self.getRelayConnectionPriority(relayId: id),
                relayId: id,
                relayName: name
            )
            self.startRemote(connection: remoteConnection, host: host, port: port)
            if let groupId = self.groupId {
                remoteConnection.register(groupId: groupId)
            }
            self.remoteConnections.append(remoteConnection)
        }
    }

    func removeMoblink(endpoint: NWEndpoint) {
        guard case let .hostPort(host, port) = endpoint else {
            return
        }
        srtlaClientQueue.async {
            guard self.state != .idle, let remoteConnection = self.remoteConnections
                .first(where: { $0.destinationHost == host && $0.destinationPort == port })
            else {
                return
            }
            self.stopRemote(connection: remoteConnection)
            self.remoteConnections.removeAll(where: { $0 === remoteConnection })
        }
    }

    func setNetworkInterfaceNames(networkInterfaceNames: [SettingsNetworkInterfaceName]) {
        srtlaClientQueue.async {
            self.networkInterfaces.names.removeAll()
            for interface in networkInterfaceNames {
                self.networkInterfaces.names[interface.interfaceName] = interface.name
            }
        }
    }

    func setConnectionPriorities(connectionPriorities: SettingsStreamSrtConnectionPriorities) {
        srtlaClientQueue.async {
            self.updateConnectionPriorities(connectionPriorities: connectionPriorities)
            for connection in self.remoteConnections {
                if let relayId = connection.relayId {
                    connection.setPriority(priority: self.getRelayConnectionPriority(relayId: relayId))
                } else {
                    let name = interfaceName(type: connection.type, interface: connection.interface)
                    connection.setPriority(priority: self.getConnectionPriority(name: name))
                }
            }
        }
    }

    func connectionStatistics() -> [BondingConnection] {
        var connections: [BondingConnection] = []
        srtlaClientQueue.sync {
            for connection in remoteConnections where connection.isEnabled() {
                guard let byteCount = connection.getDataSentDelta() else {
                    continue
                }
                connections.append(BondingConnection(
                    name: connection.typeString,
                    usage: byteCount,
                    rtt: connection.rtt
                ))
            }
        }
        return connections
    }

    func logStatistics() {
        srtlaClientQueue.async {
            for connection in self.remoteConnections {
                connection.logStatistics()
            }
        }
    }

    func rejoinStats() -> [String: Int] {
        srtlaClientQueue.sync {
            var stats = retiredRejoinStats
            stats["active"] = 0
            for connection in remoteConnections {
                stats.merge(connection.rejoinStats()) { $0 + $1 }
            }
            stats["enabled"] = gradualRejoin ? 1 : 0
            return stats
        }
    }

    func getTotalByteCount() -> Int64 {
        srtlaClientQueue.sync {
            totalByteCount
        }
    }

    func deliveredBps() -> Int64? {
        srtlaClientQueue.sync {
            guard estimateLinkCapacity, state == .running else {
                return nil
            }
            let now = ContinuousClock.now
            let estimates = remoteConnections.compactMap { $0.deliveredBps(now: now) }
            guard !estimates.isEmpty else {
                return hasDeliveryEstimate ? 0 : nil
            }
            hasDeliveryEstimate = true
            return estimates.reduce(0, +)
        }
    }

    func handleLocalPacket(packet: Data) {
        let connection = if lostPaths != nil, isSrtRetransmittedDataPacket(packet: packet) {
            selectRetransmissionConnection(sn: getSrtSequenceNumber(packet: packet))
        } else {
            selectRemoteConnection(preferConfirmed: prefersConfirmedRetransmissions() &&
                isSrtRetransmittedDataPacket(packet: packet))
        }
        guard let connection else {
            return
        }
        connection.sendSrtPacket(packet: packet)
        if isSrtDataPacket(packet: packet) {
            let now = ContinuousClock.now
            if latestFlushDataPacketsTime.duration(to: now) > .milliseconds(15) {
                latestFlushDataPacketsTime = now
                for remoteConnection in remoteConnections {
                    remoteConnection.flushDataPackets()
                }
            }
        }
        totalByteCount += Int64(packet.count)
    }

    private func updateConnectionPriorities(connectionPriorities: SettingsStreamSrtConnectionPriorities) {
        self.connectionPriorities = .init()
        guard connectionPriorities.enabled, let lowestPriority = connectionPriorities.priorities
            .filter({ priority in priority.enabled })
            .min(by: { first, second in
                first.priority < second.priority
            })
        else {
            return
        }
        for connectionPriority in connectionPriorities.priorities {
            let priority = connectionPriority.clone()
            priority.priority -= lowestPriority.priority
            priority.priority += 1
            self.connectionPriorities.append(priority)
        }
    }

    private func getConnectionPriority(name: String) -> Float {
        guard let priority = connectionPriorities.first(where: { $0.name == name }) else {
            return 1
        }
        if priority.enabled {
            return Float(priority.priority)
        } else {
            return 0
        }
    }

    private func getRelayConnectionPriority(relayId: UUID) -> Float {
        guard let priority = connectionPriorities.first(where: { $0.relayId == relayId }) else {
            return 1
        }
        if priority.enabled {
            return Float(priority.priority)
        } else {
            return 0
        }
    }

    private func handleNetworkPathUpdate(path: NWPath) {
        var newRemoteConnections: [RemoteConnection] = []
        for connection in remoteConnections {
            if let interface = connection.interface {
                if path.uniqueAvailableInterfaces().contains(interface) {
                    newRemoteConnections.append(connection)
                } else {
                    stopRemote(connection: connection)
                }
            } else {
                newRemoteConnections.append(connection)
            }
        }
        let interfaceTypes: [NWInterface.InterfaceType] = [.cellular, .wifi, .wiredEthernet]
        for interface in path.uniqueAvailableInterfaces() where interfaceTypes.contains(interface.type) {
            guard !newRemoteConnections.contains(where: { $0.interface == interface }) else {
                continue
            }
            let name = interfaceName(type: interface.type, interface: interface)
            newRemoteConnections.append(RemoteConnection(
                type: interface.type,
                mpegtsPacketsPerPacket: mpegtsPacketsPerPacket,
                packetPadding: self.packetPadding,
                interface: interface,
                networkInterfaces: networkInterfaces,
                priority: getConnectionPriority(name: name)
            ))
            startRemote(connection: newRemoteConnections.last!,
                        host: NWEndpoint.Host(host),
                        port: NWEndpoint.Port(integer: port))
            if let groupId {
                newRemoteConnections.last!.register(groupId: groupId)
            }
        }
        remoteConnections = newRemoteConnections.sorted(by: { first, second in
            if first.type == .cellular {
                true
            } else if second.type == .cellular {
                false
            } else if first.type == .wifi {
                true
            } else if second.type == .wifi {
                false
            } else {
                true
            }
        })
    }

    private func startRemote(connection: RemoteConnection, host: NWEndpoint.Host, port: NWEndpoint.Port) {
        if preferResponsiveLinks, !passThrough {
            connection.health = SrtlaLinkHealth(now: .now, earlyFailover: earlyFailover)
        }
        connection.adaptiveHealth = adaptiveHealth ? SrtlaAdaptiveLinkHealth(now: .now) : nil
        connection.refreshRegistration = refreshRegistration
        connection.adaptiveRegistration = adaptiveRegistration
        connection.rapidRegistration = rapidRegistration
        connection.estimateCapacity = estimateLinkCapacity
        connection.rejoin = gradualRejoin ? SrtlaRejoinGate() : nil
        connection.reconnectPolicy = recoverGroup ? SrtlaLinkReconnectPolicy() : nil
        connection.delegate = self
        connection.start(host: host, port: port)
    }

    private func stopRemote(connection: RemoteConnection) {
        var retired = connection.rejoinStats()
        retired.removeValue(forKey: "active")
        retiredRejoinStats.merge(retired) { $0 + $1 }
        connection.stop(reason: "Stopping stream")
        connection.delegate = nil
    }

    private func startListener() {
        switch srtImplementation {
        case .moblin:
            startListenerMoblin()
        case .official:
            startListenerOfficial()
        }
    }

    private func startListenerMoblin() {
        state = .running
        delegate?.srtlaReady(client: self, port: 0)
        cancelConnectTimer()
    }

    private func startListenerOfficial() {
        guard localListener == nil else {
            return
        }
        localListener = LocalListener()
        localListener!.onReady = handleLocalReady(port:)
        localListener!.onError = handleLocalError
        localListener!.start()
        state = .waitForLocalSocketListening
    }

    private func stopListener() {
        localListener?.stop()
        localListener?.onReady = nil
        localListener?.onError = nil
        localListener = nil
    }

    private func handleLocalReady(port: UInt16) {
        guard state == .waitForLocalSocketListening else {
            return
        }
        state = .running
        delegate?.srtlaReady(client: self, port: port)
        cancelConnectTimer()
    }

    private func cancelConnectTimer() {
        connectTimer.stop()
    }

    private func handleLocalError(message: String) {
        onDisconnected(message: message)
    }

    private func onDisconnected(message: String) {
        guard state != .idle else {
            return
        }
        stop()
        delegate?.srtlaError(client: self, message: message)
        state = .idle
    }

    private func stopRegistrationRetry() {
        registrationTimer.stop()
        probedConnections.removeAll()
    }

    private func registrationCandidate() -> RemoteConnection? {
        let candidates = probedConnections.filter { connection in
            remoteConnections.contains { $0 === connection }
        }
        guard !candidates.isEmpty else {
            return nil
        }
        return candidates[(registrationRetry.attempts - 1) % candidates.count]
    }

    private func startRegistrationRetry(maximumAttempts: Int, initialDelay: Double) {
        guard adaptiveRegistration else {
            return
        }
        registrationRetry = SrtlaGroupCreationRetry(maximumAttempts: maximumAttempts,
                                                    initialDelay: initialDelay)
        scheduleRegistrationRetry()
    }

    private func scheduleRegistrationRetry() {
        let phase = state
        registrationTimer.startSingleShot(timeout: registrationRetry.delay()) { [weak self] in
            guard let self, self.state == phase, self.registrationRetry.attempt(),
                  let connection = self.registrationCandidate()
            else {
                return
            }
            switch phase {
            case .waitForProbe:
                logger.info("srtla: Retrying probe (attempt \(self.registrationRetry.attempts))")
                connection.probe()
            case .waitForGroupId:
                logger.info("srtla: Retrying group creation (attempt \(self.registrationRetry.attempts))")
                connection.sendSrtlaReg1(retry: true)
            default:
                return
            }
            self.scheduleRegistrationRetry()
        }
    }

    private func handleGroupRejected(connection: RemoteConnection) {
        guard recoverGroup, groupId != nil, connection.isEnabled(),
              remoteConnections.contains(where: { $0 === connection })
        else {
            return
        }
        let registered = remoteConnections
            .filter { $0.isEnabled() && $0.isRegistered }
            .map { ObjectIdentifier($0) }
        guard groupExpiry.reject(path: ObjectIdentifier(connection), now: .now, registered: registered) else {
            logger.debug("srtla: \(connection.typeString): Group rejected, waiting for other paths")
            return
        }
        logger.info("srtla: Group expired on all active paths")
        onDisconnected(message: srtlaGroupExpiredMessage)
    }

    private func prefersConfirmedRetransmissions() -> Bool {
        srtlaPrefersConfirmedRetransmissions(option: preferConfirmedRetransmissions,
                                             refreshesRegistration: onRegistrationRefresh != nil)
    }

    private func selectRemoteConnection(preferConfirmed: Bool = false) -> RemoteConnection? {
        selectSrtlaRemoteConnection(links: remoteConnections) { connection in
            let score = connection.score()
            guard score >= 0 else {
                return SrtlaRemoteCandidate(score: score, deferred: false)
            }
            let deferred = isSrtlaPathDeferred(
                stalled: connection.rejoinDeferred(now: .now)
                    || connection.health?.isStalled(now: .now, rtt: connection.rtt) == true
                    || connection.isDead(now: .now),
                awaitingRegistration: connection.awaitingRegistration,
                preferConfirmed: preferConfirmed
            )
            if deferred {
                connection.probeStalledLink()
            }
            return SrtlaRemoteCandidate(score: score, deferred: deferred)
        }
    }

    private func selectRetransmissionConnection(sn: UInt32) -> RemoteConnection? {
        let lostPath = lostPaths?.lostPath(sn: sn)
        let preferConfirmed = prefersConfirmedRetransmissions()
        return selectSrtlaRetransmissionPath(links: remoteConnections) { connection in
            let score = connection.score()
            let stalled = score >= 0 && isSrtlaPathDeferred(
                stalled: connection.rejoinDeferred(now: .now)
                    || connection.health?.isStalled(now: .now, rtt: connection.rtt) == true
                    || connection.isDead(now: .now),
                awaitingRegistration: connection.awaitingRegistration,
                preferConfirmed: preferConfirmed
            )
            if stalled {
                connection.probeStalledLink()
            }
            return SrtlaRetransmissionCandidate(
                score: lowDelayRetries ? srtlaRetryScore(score: score, rtt: connection.rtt) : score,
                stalled: stalled,
                avoided: ObjectIdentifier(connection) == lostPath || connection.isInFlight(sn: sn)
            )
        }
    }
}

extension SrtlaClient: RemoteConnectionDelegate {
    func remoteConnectionOnSocketConnected(connection: RemoteConnection) {
        guard state == .waitForRemoteSocketConnected || state == .waitForProbe else {
            return
        }
        if passThrough {
            startListener()
        } else {
            if adaptiveRegistration, !probedConnections.contains(where: { $0 === connection }) {
                probedConnections.append(connection)
            }
            connection.probe()
            let first = state != .waitForProbe
            state = .waitForProbe
            if first {
                startRegistrationRetry(maximumAttempts: 4, initialDelay: 0.5)
            }
        }
    }

    func remoteConnectionOnRegNgp(connection: RemoteConnection) {
        if state == .running {
            handleGroupRejected(connection: connection)
            return
        }
        guard state == .waitForProbe else {
            return
        }
        connection.sendSrtlaReg1()
        state = .waitForGroupId
        if adaptiveRegistration {
            probedConnections = [connection]
            startRegistrationRetry(maximumAttempts: 2, initialDelay: 1)
        }
    }

    func remoteConnectionOnRegErr(connection: RemoteConnection) {
        guard adaptiveRegistration, state == .waitForGroupId, registrationRetry.attempts > 1,
              probedConnections.first === connection
        else {
            return
        }
        onDisconnected(message: "SRTLA group creation rejected")
    }

    func remoteConnectionOnReg2(groupId: Data) {
        guard state == .waitForGroupId else {
            return
        }
        stopRegistrationRetry()
        self.groupId = groupId
        for connection in remoteConnections {
            connection.register(groupId: groupId)
        }
        state = .waitForRegistered
    }

    func remoteConnectionOnRegistered(connection: RemoteConnection) {
        if state == .running {
            onRegistrationRefresh?(connection.capacityEstimate(now: .now))
        }
        if recoverGroup {
            groupExpiry.confirm()
        }
        guard state == .waitForRegistered else {
            return
        }
        startListener()
    }

    func remoteConnectionPacketHandler(packet: Data) {
        switch srtImplementation {
        case .moblin:
            delegate?.srtlaReceivedPacket(client: self, packet: packet)
        case .official:
            localListener?.sendPacket(packet: packet)
        }
        totalByteCount += Int64(packet.count)
    }

    func remoteConnectionOnSrtAck(number: UInt32, sn: UInt32) -> Bool {
        if srtlaImplementation == .experimental, srtAckDeduplicator.isDuplicate(number: number, sn: sn) {
            return false
        }
        for connection in remoteConnections {
            connection.handleSrtAckSn(sn: sn)
        }
        return true
    }

    func remoteConnectionOnSrtNak(sn: UInt32) {
        for connection in remoteConnections where connection.handleSrtNakSn(sn: sn) {
            lostPaths?.recordLoss(sn: sn, path: ObjectIdentifier(connection))
        }
    }

    func remoteConnectionOnSrtlaAck(sn: UInt32) {
        if recoverGroup {
            groupExpiry.confirm()
        }
        for connection in remoteConnections {
            connection.handleSrtlaAckSn(sn: sn)
        }
    }

    func remoteConnectionOnMoblinkReconnect(connection: RemoteConnection) {
        guard let relayId = connection.relayId else {
            return
        }
        delegate?.moblinkStreamerRestartTunnel(relayId: relayId)
    }
}

private func interfaceName(type: NWInterface.InterfaceType?, interface: NWInterface?) -> String {
    switch type {
    case .cellular:
        "Cellular"
    case .wifi:
        "WiFi"
    default:
        interface?.name ?? ""
    }
}
