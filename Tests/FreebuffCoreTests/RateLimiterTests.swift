import Foundation
import Testing
@testable import FreebuffCore

struct RateLimiterTests {
    @Test
    func allowsUpToLimitWithinWindow() async {
        let limiter = RateLimiter(config: RateLimiter.Config(window: 60, limit: 3, maxClients: 16))
        var now = Date(timeIntervalSince1970: 1000)
        #expect(await limiter.allow("1.2.3.4", now: now))
        #expect(await limiter.allow("1.2.3.4", now: now))
        #expect(await limiter.allow("1.2.3.4", now: now))
        #expect(!(await limiter.allow("1.2.3.4", now: now)))
        now = now.addingTimeInterval(61)
        #expect(await limiter.allow("1.2.3.4", now: now))
    }

    @Test
    func isolatesClients() async {
        let limiter = RateLimiter(config: RateLimiter.Config(window: 60, limit: 2, maxClients: 16))
        let now = Date(timeIntervalSince1970: 2000)
        #expect(await limiter.allow("1.1.1.1", now: now))
        #expect(await limiter.allow("1.1.1.1", now: now))
        #expect(!(await limiter.allow("1.1.1.1", now: now)))
        #expect(await limiter.allow("2.2.2.2", now: now))
        #expect(await limiter.allow("2.2.2.2", now: now))
    }

    @Test
    func evictsOldestUnderLoad() async {
        let limiter = RateLimiter(config: RateLimiter.Config(window: 60, limit: 10, maxClients: 4))
        let now = Date(timeIntervalSince1970: 3000)
        // Fill to capacity plus one more to trigger eviction of the oldest client.
        for index in 0..<5 {
            let client = "10.0.0.\(index)"
            _ = await limiter.allow(client, now: now)
        }
        let count = await limiter.activeClients()
        #expect(count <= 4)
        // The evicted oldest client (10.0.0.0) must have full quota again.
        #expect(await limiter.allow("10.0.0.0", now: now))
    }

    @Test
    func prunesStaleEntries() async {
        let limiter = RateLimiter(config: RateLimiter.Config(window: 60, limit: 1, maxClients: 16))
        let early = Date(timeIntervalSince1970: 4000)
        _ = await limiter.allow("6.6.6.6", now: early)
        let later = early.addingTimeInterval(120)
        _ = await limiter.allow("7.7.7.7", now: later)
        let count = await limiter.activeClients()
        #expect(count == 1)
    }
}