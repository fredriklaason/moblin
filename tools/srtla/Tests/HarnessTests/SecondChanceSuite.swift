@testable import Harness
import Testing

struct SecondChanceEligibilityCase: CustomTestStringConvertible {
    let name: String
    let ageUs: Int64
    let sinceRetryUs: Int64
    let rttUs: UInt32
    let eligible: Bool

    var testDescription: String {
        name
    }
}

struct SecondChanceSuite {
    let start = ContinuousClock.now

    func candidates(count: Int, ageMs: Int = 400, sinceRetryMs: Int = 200) -> [SrtSecondChanceCandidate] {
        (0 ..< count).map {
            SrtSecondChanceCandidate(sequenceNumber: UInt32($0),
                                     createdAt: start - .milliseconds(ageMs),
                                     retransmittedAt: start - .milliseconds(sinceRetryMs))
        }
    }

    @Test(arguments: [
        SecondChanceEligibilityCase(name: "retry overdue with time left", ageUs: 400_000,
                                    sinceRetryUs: 150_000, rttUs: 100_000, eligible: true),
        SecondChanceEligibilityCase(name: "retry may still be in flight", ageUs: 400_000,
                                    sinceRetryUs: 149_999, rttUs: 100_000, eligible: false),
        SecondChanceEligibilityCase(name: "past playout deadline", ageUs: 920_000,
                                    sinceRetryUs: 300_000, rttUs: 100_000, eligible: false),
        SecondChanceEligibilityCase(name: "just inside playout deadline", ageUs: 919_999,
                                    sinceRetryUs: 300_000, rttUs: 100_000, eligible: true),
        SecondChanceEligibilityCase(name: "floor on tiny rtt", ageUs: 100_000,
                                    sinceRetryUs: 29999, rttUs: 1000, eligible: false),
        SecondChanceEligibilityCase(name: "no rtt sample", ageUs: 100_000,
                                    sinceRetryUs: 300_000, rttUs: 0, eligible: false),
    ])
    func eligibility(testCase: SecondChanceEligibilityCase) {
        #expect(SrtSecondChance.isEligible(ageUs: testCase.ageUs,
                                           sinceRetryUs: testCase.sinceRetryUs,
                                           rttUs: testCase.rttUs,
                                           latencyMs: 1000) == testCase.eligible)
    }

    @Test
    func eachEventIsTightlyCapped() {
        var policy = SrtSecondChance()
        let selected = policy.select(evidence: .stalledAck, candidates: candidates(count: 20),
                                     now: start, rttUs: 100_000, latencyMs: 1000)
        #expect(selected == [0, 1, 2, 3])
    }

    @Test
    func burstBudgetStopsFloodsUntilRefilled() {
        var policy = SrtSecondChance()
        for _ in 0 ..< 2 {
            _ = policy.select(evidence: .repeatedLoss, candidates: candidates(count: 20),
                              now: start, rttUs: 100_000, latencyMs: 1000)
        }
        let exhausted = policy.select(evidence: .repeatedLoss, candidates: candidates(count: 20),
                                      now: start, rttUs: 100_000, latencyMs: 1000)
        #expect(exhausted.isEmpty)
    }

    @Test
    func budgetRefillsOverTime() {
        var policy = SrtSecondChance()
        for _ in 0 ..< 2 {
            _ = policy.select(evidence: .registration, candidates: candidates(count: 20),
                              now: start, rttUs: 100_000, latencyMs: 1000)
        }
        let refilled = policy.select(evidence: .registration, candidates: candidates(count: 20),
                                     now: start + .milliseconds(125), rttUs: 100_000, latencyMs: 1000)
        #expect(refilled == [0, 1])
    }

    @Test
    func skipsIneligibleWithoutSpendingBudget() {
        var policy = SrtSecondChance()
        let fresh = candidates(count: 3, sinceRetryMs: 10)
        let overdue = candidates(count: 2).map {
            SrtSecondChanceCandidate(sequenceNumber: $0.sequenceNumber + 10,
                                     createdAt: $0.createdAt,
                                     retransmittedAt: $0.retransmittedAt)
        }
        let selected = policy.select(evidence: .stalledAck, candidates: fresh + overdue,
                                     now: start, rttUs: 100_000, latencyMs: 1000)
        #expect(selected == [10, 11])
    }

    @Test
    func telemetryCountsTriggersAndSelections() {
        var policy = SrtSecondChance()
        _ = policy.select(evidence: .stalledAck, candidates: candidates(count: 3),
                          now: start, rttUs: 100_000, latencyMs: 1000)
        _ = policy.select(evidence: .stalledAck, candidates: candidates(count: 3, sinceRetryMs: 10),
                          now: start, rttUs: 100_000, latencyMs: 1000)
        #expect(policy.triggers == 1)
        #expect(policy.selected == 3)
    }
}
