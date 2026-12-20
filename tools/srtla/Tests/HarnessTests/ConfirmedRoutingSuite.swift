@testable import Harness
import Testing

struct ConfirmedPreferenceCase: CustomTestStringConvertible, Sendable {
    let option: Bool?
    let refreshesRegistration: Bool
    let expected: Bool

    var testDescription: String {
        "option \(option.map { "\($0)" } ?? "nil"), refresh \(refreshesRegistration) -> \(expected)"
    }
}

struct ConfirmedPath: Sendable {
    let name: String
    let score: Int
    let stalled: Bool
    let awaitingRegistration: Bool

    init(_ name: String, score: Int, stalled: Bool = false, awaiting: Bool = false) {
        self.name = name
        self.score = score
        self.stalled = stalled
        awaitingRegistration = awaiting
    }
}

struct ConfirmedRoutingCase: CustomTestStringConvertible, Sendable {
    let name: String
    let paths: [ConfirmedPath]
    let preferConfirmed: Bool
    let expected: String?

    var testDescription: String {
        name
    }
}

private let routingCases: [ConfirmedRoutingCase] = [
    .init(name: "prefers confirmed over higher scored awaiting path",
          paths: [.init("awaiting", score: 9, awaiting: true), .init("confirmed", score: 2)],
          preferConfirmed: true, expected: "confirmed"),
    .init(name: "ignores registration state when disabled",
          paths: [.init("awaiting", score: 9, awaiting: true), .init("confirmed", score: 2)],
          preferConfirmed: false, expected: "awaiting"),
    .init(name: "falls back to best awaiting path when none confirmed",
          paths: [.init("low", score: 3, awaiting: true), .init("high", score: 7, awaiting: true)],
          preferConfirmed: true, expected: "high"),
    .init(name: "stalled paths are deferred regardless of preference",
          paths: [.init("stalled", score: 9, stalled: true), .init("healthy", score: 1)],
          preferConfirmed: false, expected: "healthy"),
    .init(name: "falls back across stalled and awaiting paths",
          paths: [.init("stalled", score: 4, stalled: true), .init("awaiting", score: 6, awaiting: true)],
          preferConfirmed: true, expected: "awaiting"),
    .init(name: "unusable paths are never selected",
          paths: [.init("down", score: -1), .init("awaiting", score: 0, awaiting: true)],
          preferConfirmed: true, expected: "awaiting"),
    .init(name: "no usable path",
          paths: [.init("down", score: -1, awaiting: true)],
          preferConfirmed: true, expected: nil),
]

struct ConfirmedRoutingSuite {
    @Test(arguments: [
        ConfirmedPreferenceCase(option: nil, refreshesRegistration: false, expected: false),
        ConfirmedPreferenceCase(option: nil, refreshesRegistration: true, expected: true),
        ConfirmedPreferenceCase(option: false, refreshesRegistration: true, expected: false),
        ConfirmedPreferenceCase(option: false, refreshesRegistration: false, expected: false),
        ConfirmedPreferenceCase(option: true, refreshesRegistration: false, expected: true),
        ConfirmedPreferenceCase(option: true, refreshesRegistration: true, expected: true),
    ])
    func preferenceFollowsOptionOrRegistrationRefresh(testCase: ConfirmedPreferenceCase) {
        #expect(srtlaPrefersConfirmedRetransmissions(
            option: testCase.option,
            refreshesRegistration: testCase.refreshesRegistration
        ) == testCase.expected)
    }

    @Test(arguments: routingCases)
    func remoteSelectionDefersUnconfirmedPaths(testCase: ConfirmedRoutingCase) {
        let selected = selectSrtlaRemoteConnection(links: testCase.paths) { path in
            SrtlaRemoteCandidate(score: path.score, deferred: isSrtlaPathDeferred(
                stalled: path.stalled,
                awaitingRegistration: path.awaitingRegistration,
                preferConfirmed: testCase.preferConfirmed
            ))
        }
        #expect(selected?.name == testCase.expected)
    }

    @Test(arguments: routingCases)
    func retransmissionSelectionDefersUnconfirmedPaths(testCase: ConfirmedRoutingCase) {
        let selected = selectSrtlaRetransmissionPath(links: testCase.paths) { path in
            SrtlaRetransmissionCandidate(
                score: path.score,
                stalled: path.score >= 0 && isSrtlaPathDeferred(
                    stalled: path.stalled,
                    awaitingRegistration: path.awaitingRegistration,
                    preferConfirmed: testCase.preferConfirmed
                ),
                avoided: false
            )
        }
        #expect(selected?.name == testCase.expected)
    }
}
