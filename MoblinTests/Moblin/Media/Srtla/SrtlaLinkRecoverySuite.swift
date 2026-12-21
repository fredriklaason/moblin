import Foundation
@testable import Moblin
import Testing

struct SocketGenerationCase: CustomTestStringConvertible, Sendable {
    let replacements: Int
    let current: Bool

    var testDescription: String {
        "\(replacements) replacements -> \(current ? "current" : "stale")"
    }
}

enum GrantStep: Sendable {
    case arm
    case consume
    case revoke
}

struct GrantCase: CustomTestStringConvertible, Sendable {
    let name: String
    let steps: [GrantStep]
    let granted: Bool

    var testDescription: String {
        name
    }
}

struct RebuildCase: CustomTestStringConvertible, Sendable {
    let rebuild: Int
    let schedule: SrtlaLinkReconnectSchedule

    var testDescription: String {
        let probe = schedule.probeInterval.map { "\($0) s" } ?? "none"
        return "rebuild \(rebuild) -> \(schedule.timeout) s, probe \(probe)"
    }
}

private let fast = SrtlaLinkReconnectSchedule(timeout: 1, probeInterval: nil)
private let slow = SrtlaLinkReconnectSchedule(timeout: 5, probeInterval: 1)
private let initial = SrtlaLinkReconnectSchedule(timeout: 5, probeInterval: nil)

private func generation(replacements: Int) -> (SrtlaSocketGeneration, UInt64) {
    var generations = SrtlaSocketGeneration()
    let captured = generations.advance()
    for _ in 0 ..< replacements {
        _ = generations.advance()
    }
    return (generations, captured)
}

private func grant(steps: [GrantStep]) -> SrtlaRegistrationGrant {
    var grant = SrtlaRegistrationGrant()
    for step in steps {
        switch step {
        case .arm:
            grant.arm()
        case .consume:
            _ = grant.consume()
        case .revoke:
            grant.revoke()
        }
    }
    return grant
}

private func policy(established: Bool, rebuilds: Int) -> SrtlaLinkReconnectPolicy {
    var policy = SrtlaLinkReconnectPolicy()
    if established {
        policy.registered()
    }
    for _ in 0 ..< rebuilds {
        _ = policy.socketRebuilt()
    }
    return policy
}

private func reregisteredPolicy(rebuilds: Int) -> SrtlaLinkReconnectPolicy {
    var policy = policy(established: true, rebuilds: 10)
    policy.registered()
    for _ in 0 ..< rebuilds {
        _ = policy.socketRebuilt()
    }
    return policy
}

struct SrtlaLinkRecoverySuite {
    @Test(arguments: [
        SocketGenerationCase(replacements: 0, current: true),
        SocketGenerationCase(replacements: 1, current: false),
        SocketGenerationCase(replacements: 3, current: false),
    ])
    func callbacksFromReplacedSocketsAreStale(socket: SocketGenerationCase) {
        let (generations, captured) = generation(replacements: socket.replacements)
        #expect(generations.isCurrent(captured) == socket.current)
    }

    @Test(arguments: [
        GrantCase(name: "REG3 without REG2", steps: [], granted: false),
        GrantCase(name: "REG3 answering REG2", steps: [.arm], granted: true),
        GrantCase(name: "duplicate REG3", steps: [.arm, .consume], granted: false),
        GrantCase(name: "several REG2 one grant", steps: [.arm, .arm, .consume], granted: false),
        GrantCase(name: "REG3 after socket rebuild", steps: [.arm, .revoke], granted: false),
        GrantCase(name: "refresh REG2 re-arms", steps: [.arm, .consume, .arm], granted: true),
    ])
    func reg3IsHonoredOncePerRegistrationRequest(grantCase: GrantCase) {
        var grant = grant(steps: grantCase.steps)
        let granted = grant.consume()
        #expect(granted == grantCase.granted)
    }

    @Test(arguments: [
        RebuildCase(rebuild: 1, schedule: fast),
        RebuildCase(rebuild: 2, schedule: fast),
        RebuildCase(rebuild: 3, schedule: fast),
        RebuildCase(rebuild: 4, schedule: slow),
        RebuildCase(rebuild: 5, schedule: slow),
        RebuildCase(rebuild: 8, schedule: slow),
    ])
    func establishedLinkRebuildsFastThenFlat(rebuildCase: RebuildCase) {
        var policy = policy(established: true, rebuilds: rebuildCase.rebuild - 1)
        let schedule = policy.socketRebuilt()
        #expect(schedule == rebuildCase.schedule)
    }

    @Test(arguments: [1, 2, 5])
    func initialRegistrationKeepsFiveSecondRebuilds(rebuild: Int) {
        var policy = policy(established: false, rebuilds: rebuild - 1)
        let schedule = policy.socketRebuilt()
        #expect(schedule == initial)
    }

    @Test(arguments: [
        RebuildCase(rebuild: 1, schedule: fast),
        RebuildCase(rebuild: 3, schedule: fast),
        RebuildCase(rebuild: 4, schedule: slow),
    ])
    func registrationRestoresFastRebuilds(rebuildCase: RebuildCase) {
        var policy = reregisteredPolicy(rebuilds: rebuildCase.rebuild - 1)
        let schedule = policy.socketRebuilt()
        #expect(schedule == rebuildCase.schedule)
    }
}
