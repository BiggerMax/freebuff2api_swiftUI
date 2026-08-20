import Foundation
import Testing
@testable import FreebuffCore

struct AccountPoolTests {
    @Test
    func prefersActiveSessionAndSkipsCoolingAccounts() {
        let now = Date(timeIntervalSince1970: 1000)
        var pool = AccountPool(tokens: ["account-one-token", "account-two-token", "account-three-token"])
        pool.markCooldown(token: "account-one-token", for: 300, now: now)

        let candidates = pool.orderedCandidates(preferredToken: "account-three-token", now: now)
        #expect(candidates.first == "account-three-token")
        #expect(!candidates.contains("account-one-token"))
        #expect(candidates.count == 2)
    }

    @Test
    func reportsAllAccountsCooling() {
        let now = Date(timeIntervalSince1970: 2000)
        var pool = AccountPool(tokens: ["account-one-token", "account-two-token"])
        pool.markCooldown(token: "account-one-token", for: 30, now: now)
        pool.markCooldown(token: "account-two-token", for: 60, now: now)

        #expect(pool.orderedCandidates(now: now).isEmpty)
        #expect(pool.retryAfter(now: now) == 30)
        #expect(pool.status(now: now) == AccountPoolStatus(total: 2, available: 0, coolingDown: 2))
    }

    @Test
    func rotatesByLeastRecentlyUsed() {
        let now = Date(timeIntervalSince1970: 3000)
        var pool = AccountPool(tokens: ["account-one-token", "account-two-token"])
        pool.recordUsage(token: "account-two-token", now: now)

        let candidates = pool.orderedCandidates(now: now)
        #expect(candidates.first == "account-one-token")
    }

    @Test
    func exposesPerAccountDetails() {
        let now = Date(timeIntervalSince1970: 4000)
        var pool = AccountPool(tokens: ["account-one-token", "account-two-token"])
        pool.recordFailure(token: "account-one-token")
        pool.recordFailure(token: "account-one-token")
        pool.markCooldown(token: "account-two-token", for: 120, now: now)

        let details = pool.details(now: now)
        #expect(details.count == 2)
        #expect(details[0].consecutiveFailures == 2)
        #expect(details[0].isCooling == false)
        #expect(details[1].isCooling == true)
        #expect(details[1].coolsUntil == now.addingTimeInterval(120))
        #expect(details[0].maskedID == AccountPool.maskedID(for: "account-one-token"))
        #expect(!details[0].maskedID.contains("account-one-token"))
    }

    @Test
    func removesSingleTokenWithoutAffectingOthers() {
        let now = Date(timeIntervalSince1970: 5000)
        var pool = AccountPool(tokens: ["account-one-token", "account-two-token", "account-three-token"])
        pool.recordFailure(token: "account-two-token")
        pool.removeToken("account-two-token")

        #expect(pool.count == 2)
        #expect(pool.status(now: now) == AccountPoolStatus(total: 2, available: 2, coolingDown: 0))
        #expect(pool.token(at: 0) == "account-one-token")
        #expect(pool.token(at: 1) == "account-three-token")
        #expect(pool.details(now: now).allSatisfy { $0.consecutiveFailures == 0 })
    }

    @Test
    func recordUsageClearsFailureCount() {
        var pool = AccountPool(tokens: ["account-one-token"])
        pool.recordFailure(token: "account-one-token")
        pool.recordUsage(token: "account-one-token", now: Date(timeIntervalSince1970: 6000))
        #expect(pool.details(now: Date(timeIntervalSince1970: 6000))[0].consecutiveFailures == 0)
        #expect(pool.details(now: Date(timeIntervalSince1970: 6000))[0].lastUsed == Date(timeIntervalSince1970: 6000))
    }
}
