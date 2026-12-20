import Foundation
import libsrt
import Network

func checked(_ result: Int32) throws -> Int32 {
    guard result != SRT_ERROR else { throw String(cString: srt_getlasterror_str()) }
    return result
}

func listenSrt(latency: Int32) throws -> (Int32, UInt16) {
    let socket = try checked(srt_create_socket())
    var address = sockaddr_in()
    var length = Int32(MemoryLayout<sockaddr_in>.size)
    address.sin_len = UInt8(length)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var delay = latency
    var tolerance: Int32 = 30
    _ = try checked(srt_setsockflag(socket, SRTO_LOSSMAXTTL, &tolerance, 4))
    _ = try checked(srt_setsockflag(socket, SRTO_LATENCY, &delay, 4))
    try withUnsafeMutablePointer(to: &address) {
        try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            _ = try checked(srt_bind(socket, $0, length))
            _ = try checked(srt_getsockname(socket, $0, &length))
        }
    }
    _ = try checked(srt_listen(socket, 1))
    return (socket, address.sin_port.bigEndian)
}

final class Group: @unchecked Sendable {
    private let listener: NWListener
    private let client: SrtlaServerClient
    private let maintenance = SimpleTimer(queue: srtlaServerQueue)
    private var id = Data()

    init(port: UInt16) throws {
        let parameters = NWParameters.udp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        client = SrtlaServerClient(srtPort: port)
    }

    func start() throws -> UInt16 {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: srtlaServerQueue)
            self.register(connection)
        }
        maintenance.startPeriodic(interval: 3) { [weak self] in
            guard let self, self.client.handlePeriodicTimer() else { return }
            self.client.stop()
            self.id = Data()
            self.maintenance.stop()
        }
        listener.start(queue: srtlaServerQueue)
        guard ready.wait(timeout: .now() + 3) == .success, let port = listener.port else {
            throw "SRTLA listener failed"
        }
        return port.rawValue
    }

    private func register(_ connection: NWConnection) {
        connection.receiveMessage { packet, _, _, error in
            guard error == nil else { return }
            guard let packet, packet.count == 258, !isSrtDataPacket(packet: packet),
                  let type = SrtlaPacketType(rawValue: getSrtControlPacketType(packet: packet)),
                  type == .reg1 || type == .reg2 else {
                self.register(connection)
                return
            }
            let response: Data
            let registered = type == .reg2 && packet.dropFirst(2) == self.id
            if type == .reg1 {
                self.id = packet[2 ..< 130] + Data.random(length: 128)
                response = createSrtlaPacket(type: .reg2, length: 2) + self.id
            } else if registered {
                self.client.addConnection(connection: connection)
                response = createSrtlaPacket(type: .reg3, length: 2)
            } else {
                response = createSrtlaPacket(type: .regNgp, length: 2)
            }
            connection.send(content: response, completion: .idempotent)
            if !registered {
                self.register(connection)
            }
        }
    }
}

extension FileHandle {
    func exact(_ size: Int) throws -> Data {
        var data = Data()
        while data.count < size {
            guard let part = try read(upToCount: size - data.count), !part.isEmpty else {
                throw "Unexpected EOF from helper"
            }
            data.append(part)
        }
        return data
    }
}

final class Receiver {
    private let helper = Process()
    private let pipe = Pipe()
    private var listener: Int32 = -1
    private var socket: Int32 = -1
    private var buffer = [CChar](repeating: 0, count: 1500)
    private var group: Group?

    func start(latency: UInt16) throws {
        let options = ProcessInfo.processInfo.environment
        let port: UInt16
        if let patched = options["HARNESS_PATCHED"] {
            helper.executableURL = URL(fileURLWithPath: patched)
            helper.arguments = [String(latency)]
            helper.standardOutput = pipe
            try helper.run()
            port = try pipe.fileHandleForReading.exact(2).getUInt16Be()
        } else {
            srt_startup()
            (listener, port) = try listenSrt(latency: Int32(latency))
        }
        if options["HARNESS_BELABOX"] == "1" {
            FileHandle.standardOutput.write(Data("\(port)\n".utf8))
            guard readLine() == "ready" else { throw "BELABOX startup failed" }
        } else {
            group = try Group(port: port)
            let server = try group!.start()
            FileHandle.standardOutput.write(Data("\(server)\n".utf8))
        }
    }

    func read() throws -> (Int, Data) {
        if listener == -1 {
            let input = pipe.fileHandleForReading
            let header = try input.exact(8)
            return (Int(header.getUInt32Be()), try input.exact(Int(header.getUInt32Be(offset: 4))))
        }
        if socket == -1 { socket = try checked(srt_accept(listener, nil, nil)) }
        var control = SRT_MSGCTRL()
        srt_msgctrl_init(&control)
        let size = try checked(srt_recvmsg2(socket, &buffer, 1500, &control))
        return (Int(control.pktseq), Data(bytes: buffer, count: Int(size)))
    }

    func stop() {
        if helper.isRunning {
            helper.terminate()
            helper.waitUntilExit()
        }
        if socket != -1 { srt_close(socket) }
        if listener != -1 {
            srt_close(listener)
            srt_cleanup()
        }
    }
}
