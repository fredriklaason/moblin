@testable import Harness
import Testing

struct FightGuardCase: CustomTestStringConvertible {
    let age: Int64
    let flight: Int32
    let retries: Int32
    let drops: Int32
    let active: Bool

    var testDescription: String {
        "age=\(age), in flight=\(flight), retries=\(retries), drops=\(drops)"
    }
}

struct FightGuardSuite {
    @Test
    func ignoresUnadjustedStartup() {
        var guardrail = FightGuard()
        var stats = SrtPerformanceData.zero
        stats.msRtt = 37
        guardrail.update(tick: 1, calibratedMs: 37, stats: stats, pendingMs: 750)
        #expect(!guardrail.active)
        #expect(guardrail.revokedAt == 0)
    }

    @Test(arguments: [
        FightGuardCase(age: 320, flight: 75, retries: 1, drops: 0, active: true),
        FightGuardCase(age: 321, flight: 74, retries: 1, drops: 0, active: true),
        FightGuardCase(age: 321, flight: 75, retries: 0, drops: 0, active: true),
        FightGuardCase(age: 321, flight: 75, retries: 1, drops: 0, active: false),
        FightGuardCase(age: 400, flight: 0, retries: 0, drops: 0, active: true),
        FightGuardCase(age: 401, flight: 0, retries: 0, drops: 0, active: false),
        FightGuardCase(age: 0, flight: 0, retries: 0, drops: 1, active: false),
    ])
    func revokesOnlyOnNewPressure(testCase: FightGuardCase) {
        var guardrail = FightGuard()
        var stats = SrtPerformanceData.zero
        stats.msRtt = 35
        stats.pktRetransTotal = 1
        guardrail.update(tick: 1, calibratedMs: 200, stats: stats, pendingMs: 0)
        #expect(guardrail.active)
        stats.pktFlightSize = testCase.flight
        stats.pktRetransTotal += testCase.retries
        stats.pktSndDropTotal = testCase.drops
        guardrail.update(tick: 6, calibratedMs: 35, stats: stats, pendingMs: testCase.age)
        #expect(guardrail.active == testCase.active)
        guardrail.update(tick: 7, calibratedMs: 200, stats: stats, pendingMs: 0)
        #expect(guardrail.active == testCase.active)
        #expect(guardrail.revokedAt == (testCase.active ? 0 : 6))
    }
}
