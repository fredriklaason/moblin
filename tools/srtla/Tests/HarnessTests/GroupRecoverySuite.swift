@testable import Harness
import Testing

struct GroupRecoverySuite {
    @Test
    func ignoresRejectionsRightAfterEstablishing() {
        let start = ContinuousClock.now
        var expiry = SrtlaGroupExpiry<Int>()
        expiry.establish(now: start)
        let expired = expiry.reject(path: 1, now: start + .milliseconds(1999), registered: [1])
        #expect(!expired)
    }

    @Test
    func ignoresRejectionsBeforeEstablishing() {
        var expiry = SrtlaGroupExpiry<Int>()
        let expired = expiry.reject(path: 1, now: .now, registered: [])
        #expect(!expired)
    }

    @Test
    func expiresWhenOnlyPathIsRejected() {
        let start = ContinuousClock.now
        var expiry = SrtlaGroupExpiry<Int>()
        expiry.establish(now: start)
        let expired = expiry.reject(path: 1, now: start + .seconds(3), registered: [1])
        #expect(expired)
    }

    @Test
    func singleStalePathDoesNotExpireGroup() {
        let start = ContinuousClock.now
        var expiry = SrtlaGroupExpiry<Int>()
        expiry.establish(now: start)
        let expired = expiry.reject(path: 1, now: start + .seconds(3), registered: [1, 2])
        #expect(!expired)
    }

    @Test
    func expiresWhenAllRegisteredPathsAreRejected() {
        let start = ContinuousClock.now
        var expiry = SrtlaGroupExpiry<Int>()
        expiry.establish(now: start)
        _ = expiry.reject(path: 1, now: start + .seconds(3), registered: [1, 2])
        let expired = expiry.reject(path: 2, now: start + .seconds(4), registered: [1, 2])
        #expect(expired)
    }

    @Test
    func ignoresRejectionWithoutRegisteredPaths() {
        let start = ContinuousClock.now
        var expiry = SrtlaGroupExpiry<Int>()
        expiry.establish(now: start)
        let expired = expiry.reject(path: 1, now: start + .seconds(3), registered: [])
        #expect(!expired)
    }

    @Test
    func joiningPathCannotSupplyEvidenceForLaterRejection() {
        let start = ContinuousClock.now
        var expiry = SrtlaGroupExpiry<Int>()
        expiry.establish(now: start)
        let joining = expiry.reject(path: 2, now: start + .seconds(3), registered: [1])
        let first = expiry.reject(path: 1, now: start + .seconds(4), registered: [1, 2])
        let second = expiry.reject(path: 2, now: start + .seconds(5), registered: [1, 2])
        #expect(!joining)
        #expect(!first)
        #expect(second)
    }

    @Test
    func removedPathCannotSupplyEvidenceAfterReturning() {
        let start = ContinuousClock.now
        var expiry = SrtlaGroupExpiry<Int>()
        expiry.establish(now: start)
        _ = expiry.reject(path: 1, now: start + .seconds(3), registered: [1, 2, 3])
        _ = expiry.reject(path: 2, now: start + .seconds(4), registered: [2, 3])
        let expired = expiry.reject(path: 3, now: start + .seconds(5), registered: [1, 2, 3])
        #expect(!expired)
    }

    @Test
    func oldRejectionsDoNotCombine() {
        let start = ContinuousClock.now
        var expiry = SrtlaGroupExpiry<Int>()
        expiry.establish(now: start)
        _ = expiry.reject(path: 1, now: start + .seconds(3), registered: [1, 2])
        let expired = expiry.reject(path: 2, now: start + .seconds(14), registered: [1, 2])
        #expect(!expired)
    }

    @Test
    func registrationClearsRejections() {
        let start = ContinuousClock.now
        var expiry = SrtlaGroupExpiry<Int>()
        expiry.establish(now: start)
        _ = expiry.reject(path: 1, now: start + .seconds(3), registered: [1, 2])
        expiry.confirm()
        let expired = expiry.reject(path: 2, now: start + .seconds(4), registered: [1, 2])
        #expect(!expired)
    }

    @Test
    func resetForgetsEstablishedGroup() {
        let start = ContinuousClock.now
        var expiry = SrtlaGroupExpiry<Int>()
        expiry.establish(now: start)
        expiry.reset()
        let expired = expiry.reject(path: 1, now: start + .seconds(3), registered: [1])
        #expect(!expired)
    }

    @Test
    func retriesAreBounded() {
        var retry = SrtlaGroupCreationRetry(maximumAttempts: 3, initialDelay: 1)
        let second = retry.attempt()
        let third = retry.attempt()
        let fourth = retry.attempt()
        #expect([second, third, fourth] == [true, true, false])
    }

    @Test
    func retryDelayBacksOffToCeiling() {
        var retry = SrtlaGroupCreationRetry(maximumAttempts: 5, initialDelay: 0.5)
        var delays = [retry.delay()]
        while retry.attempt() {
            delays.append(retry.delay())
        }
        #expect(delays == [0.5, 1, 2, 2, 2])
    }

    @Test
    func singleAttemptNeverRetries() {
        var retry = SrtlaGroupCreationRetry(maximumAttempts: 1, initialDelay: 1)
        let retried = retry.attempt()
        #expect(!retried)
    }
}
