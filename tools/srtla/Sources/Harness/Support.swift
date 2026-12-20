import Foundation
import Network

extension String: @retroactive Error {}

let logger = Log()
var sizeFormatter: ByteCountFormatter { ByteCountFormatter() }
let srtlaServerQueue = DispatchQueue(label: "srtla.server")

struct Log {
    func debug(_: @autoclosure () -> String) {}
    func info(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}

extension NWPath {
    func uniqueAvailableInterfaces() -> [NWInterface] { [] }
}

extension NWEndpoint.Port {
    init(integer: Int) { self.init(integerLiteral: UInt16(integer)) }
}

enum SettingsDnsLookupStrategy { case ipv4, ipv6, ipv4AndIpv6, system }
enum Family { case ipv4, ipv6, unspec }
func performDnsLookup(host _: String, family _: Family) -> String? { fatalError("Loopback only") }

enum SettingsStreamSrtImplementation { case moblin, official }
enum SettingsStreamSrtlaImplementation { case classic, experimental }
struct SettingsNetworkInterfaceName {
    let interfaceName: String
    let name: String
}

struct SettingsStreamSrtConnectionPriorities {
    let enabled = false
    let priorities: [SettingsStreamSrtConnectionPriority] = []
}

final class SettingsStreamSrtConnectionPriority: @unchecked Sendable {
    let name = ""
    var priority = 1
    let relayId: UUID? = nil
    let enabled = true
    func clone() -> SettingsStreamSrtConnectionPriority { .init() }
}

struct BondingConnection {
    let name: String
    let usage: UInt64
    let rtt: Int
}

enum MpegTsPacket {
    static let syncByte = 0x47
    static let size = 188
}

extension Comparable {
    func clamped(to limits: ClosedRange<Self>) -> Self {
        min(max(self, limits.lowerBound), limits.upperBound)
    }
}

extension String {
    var utf8Data: Data { Data(utf8) }
}

extension Double {
    init(data: Data) { self = data.withUnsafeBytes { $0.loadUnaligned(as: Double.self) } }
}

extension UnsafeMutableRawBufferPointer {
    func writeUInt32(_ value: UInt32, offset: Int) {
        storeBytes(of: value.bigEndian, toByteOffset: offset, as: UInt32.self)
    }
}

extension UnsafeRawBufferPointer {
    func readUInt16(offset: Int) -> UInt16 { loadUnaligned(fromByteOffset: offset, as: UInt16.self).bigEndian }
    func readUInt32(offset: Int) -> UInt32 { loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian }
}

extension Data {
    static func random(length: Int) -> Data { Data((0 ..< length).map { _ in UInt8.random(in: 0 ... 255) }) }
    func getUInt16Be(offset: Int = 0) -> UInt16 { withUnsafeBytes { $0.readUInt16(offset: offset) } }
    func getUInt32Be(offset: Int = 0) -> UInt32 { withUnsafeBytes { $0.readUInt32(offset: offset) } }
    func getInt64Be(offset: Int = 0) -> Int64 {
        withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Int64.self).bigEndian }
    }
    mutating func setUInt16Be(value: UInt16, offset: Int = 0) {
        withUnsafeMutableBytes { $0.storeBytes(of: value.bigEndian, toByteOffset: offset, as: UInt16.self) }
    }
    mutating func setUInt32Be(value: UInt32, offset: Int = 0) {
        withUnsafeMutableBytes { $0.writeUInt32(value, offset: offset) }
    }
    mutating func setInt64Be(value: Int64, offset: Int = 0) {
        withUnsafeMutableBytes { $0.storeBytes(of: value.bigEndian, toByteOffset: offset, as: Int64.self) }
    }
}

extension Duration {
    var microseconds: Int64 { components.seconds * 1_000_000 + components.attoseconds / 1_000_000_000_000 }
    var milliseconds: Int64 { microseconds / 1000 }
    var seconds: Double { Double(milliseconds) / 1000 }
}

let defaultSrtLatency: Int32 = 3000
func formatTwoDecimals(_ value: some BinaryFloatingPoint) -> String {
    String(format: "%.2f", Double(value))
}
