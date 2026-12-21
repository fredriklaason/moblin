import Foundation
@testable import Moblin
import Testing

private let start = ContinuousClock.now

struct ReceiverMovedCase: CustomTestStringConvertible, Sendable {
    let name: String
    let pinned: [String]
    let resolved: [String]
    let moved: Bool

    var testDescription: String {
        name
    }
}

struct RehomeLookupCase: CustomTestStringConvertible, Sendable {
    let name: String
    let deadFor: Int
    let previousLookupAt: Int?
    let recovered: Bool
    let lookup: Bool

    var testDescription: String {
        name
    }
}

struct PreferredAddressCase: CustomTestStringConvertible, Sendable {
    let name: String
    let pinned: [String]
    let resolved: [String]
    let address: String?

    var testDescription: String {
        name
    }
}

private func deadBond(previousLookupAt: Int?,
                      recovered: Bool,
                      now: Int,
                      minimumInterval: Duration = .seconds(60)) -> SrtlaDnsRehomePolicy
{
    var policy = SrtlaDnsRehomePolicy(minimumInterval: minimumInterval)
    policy.update(anyPathAlive: false, now: start)
    if let previousLookupAt {
        _ = policy.claimLookup(now: start + .seconds(previousLookupAt))
    }
    if recovered {
        policy.update(anyPathAlive: true, now: start + .seconds(now - 1))
        policy.update(anyPathAlive: false, now: start + .seconds(now))
    }
    return policy
}

private func rehomedBond(at: Int, minimumInterval: Duration = .seconds(60)) -> SrtlaDnsRehomePolicy {
    var policy = deadBond(previousLookupAt: nil, recovered: false, now: at, minimumInterval: minimumInterval)
    _ = policy.claimLookup(now: start + .seconds(at))
    _ = policy.lookupCompleted(pinned: ["192.0.2.1"], resolved: ["198.51.100.1"], now: start + .seconds(at))
    return policy
}

private let groupId = Data((0 ..< 256).map { UInt8($0) })

struct SrtlaDnsRehomePolicySuite {
    @Test(arguments: [
        ReceiverMovedCase(name: "same address",
                          pinned: ["192.0.2.1"],
                          resolved: ["192.0.2.1"],
                          moved: false),
        ReceiverMovedCase(name: "reordered multi-A answer",
                          pinned: ["192.0.2.1"],
                          resolved: ["192.0.2.9", "192.0.2.1"],
                          moved: false),
        ReceiverMovedCase(name: "GeoDNS keeps one of two pinned",
                          pinned: ["192.0.2.1", "2001:db8::1"],
                          resolved: ["2001:db8::1"],
                          moved: false),
        ReceiverMovedCase(name: "failed lookup", pinned: ["192.0.2.1"], resolved: [], moved: false),
        ReceiverMovedCase(name: "nothing pinned", pinned: [], resolved: ["192.0.2.1"], moved: false),
        ReceiverMovedCase(name: "new address",
                          pinned: ["192.0.2.1"],
                          resolved: ["198.51.100.1"],
                          moved: true),
        ReceiverMovedCase(name: "new multi-A answer",
                          pinned: ["192.0.2.1"],
                          resolved: ["198.51.100.1", "198.51.100.2"],
                          moved: true),
    ])
    func receiverMovesOnlyWhenNoPinnedAddressRemains(moved: ReceiverMovedCase) {
        #expect(srtlaReceiverMoved(pinned: moved.pinned, resolved: moved.resolved) == moved.moved)
    }

    @Test(arguments: [
        RehomeLookupCase(name: "inside dead window", deadFor: 10, previousLookupAt: nil, recovered: false,
                         lookup: false),
        RehomeLookupCase(name: "past dead window", deadFor: 11, previousLookupAt: nil, recovered: false,
                         lookup: true),
        RehomeLookupCase(name: "rate limited", deadFor: 40, previousLookupAt: 11, recovered: false,
                         lookup: false),
        RehomeLookupCase(name: "rate limit expired", deadFor: 71, previousLookupAt: 11, recovered: false,
                         lookup: true),
        RehomeLookupCase(name: "path recovered restarts window", deadFor: 20, previousLookupAt: nil,
                         recovered: true, lookup: false),
    ])
    func dnsLookupNeedsDeadBondAndRateLimit(lookupCase: RehomeLookupCase) {
        var policy = deadBond(previousLookupAt: lookupCase.previousLookupAt,
                              recovered: lookupCase.recovered,
                              now: lookupCase.deadFor)
        let lookup = policy.claimLookup(now: start + .seconds(lookupCase.deadFor))
        #expect(lookup == lookupCase.lookup)
    }

    @Test
    func aliveBondNeverLooksUp() {
        var policy = SrtlaDnsRehomePolicy()
        policy.update(anyPathAlive: true, now: start)
        let lookup = policy.claimLookup(now: start + .seconds(120))
        #expect(!lookup)
    }

    @Test
    func movedReceiverRehomes() {
        var policy = deadBond(previousLookupAt: 11, recovered: false, now: 11)
        let rehomed = policy.lookupCompleted(pinned: ["192.0.2.1"],
                                             resolved: ["198.51.100.1"],
                                             now: start + .seconds(11))
        #expect(rehomed)
    }

    @Test
    func unchangedReceiverDoesNotRehome() {
        var policy = deadBond(previousLookupAt: 11, recovered: false, now: 11)
        let rehomed = policy.lookupCompleted(pinned: ["192.0.2.1"],
                                             resolved: ["192.0.2.1", "192.0.2.2"],
                                             now: start + .seconds(11))
        #expect(!rehomed)
    }

    @Test
    func rehomeGivesFreshRegistrationAFullWindow() {
        var policy = rehomedBond(at: 11, minimumInterval: .seconds(1))
        let lookup = policy.claimLookup(now: start + .seconds(15))
        #expect(!lookup)
    }

    @Test
    func rehomeAllowsNextLookupAfterRateLimit() {
        var policy = rehomedBond(at: 11)
        let lookup = policy.claimLookup(now: start + .seconds(72))
        #expect(lookup)
    }

    @Test
    func rehomedGroupIdKeepsClientHalf() {
        #expect(srtlaRehomedGroupId(groupId).prefix(128) == groupId.prefix(128))
    }

    @Test
    func rehomedGroupIdReplacesReceiverHalf() {
        #expect(srtlaRehomedGroupId(groupId).suffix(128) != groupId.suffix(128))
    }

    @Test(arguments: [0, 128, 300])
    func malformedGroupIdIsReplaced(length: Int) {
        #expect(srtlaRehomedGroupId(Data(repeating: 1, count: length)).count == 256)
    }

    @Test(arguments: [
        PreferredAddressCase(name: "keeps pinned address",
                             pinned: ["192.0.2.1"],
                             resolved: ["192.0.2.9", "192.0.2.1"],
                             address: "192.0.2.1"),
        PreferredAddressCase(name: "moves to first new address",
                             pinned: ["192.0.2.1"],
                             resolved: ["198.51.100.1", "198.51.100.2"],
                             address: "198.51.100.1"),
        PreferredAddressCase(name: "failed lookup", pinned: ["192.0.2.1"], resolved: [], address: nil),
    ])
    func receiverAddressPrefersPinned(preferred: PreferredAddressCase) {
        #expect(srtlaPreferredReceiverAddress(pinned: preferred.pinned, resolved: preferred.resolved)
            == preferred.address)
    }
}
