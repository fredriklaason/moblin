@testable import Moblin
import Testing

private struct RepairCase: CustomTestStringConvertible {
    let testDescription: String
    let age: Int64
    let sinceRetry: Int64?
    let rtt: UInt32
    let expected: Bool
}

struct SrtRepairPolicySuite {
    @Test(arguments: [
        RepairCase(testDescription: "routine reorder", age: 159999, sinceRetry: nil, rtt: 20000, expected: false),
        RepairCase(testDescription: "lost NAK", age: 160000, sinceRetry: nil, rtt: 20000, expected: true),
        RepairCase(testDescription: "slow ACK", age: 200000, sinceRetry: nil, rtt: 90000, expected: false),
        RepairCase(testDescription: "retry in flight", age: 300000, sinceRetry: 99999, rtt: 50000, expected: false),
        RepairCase(testDescription: "lost retry", age: 300000, sinceRetry: 100000, rtt: 50000, expected: true),
        RepairCase(testDescription: "deadline", age: 975000, sinceRetry: 150000, rtt: 50000, expected: false),
    ])
    private func repair(test: RepairCase) {
        let policy = SrtRepairPolicy(latencyMs: 1000)
        #expect(policy.shouldRepair(ageUs: test.age, sinceRetryUs: test.sinceRetry, rttUs: test.rtt) == test.expected)
    }
}
