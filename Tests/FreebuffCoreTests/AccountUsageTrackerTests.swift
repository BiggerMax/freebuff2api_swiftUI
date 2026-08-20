import Foundation
import Testing
@testable import FreebuffCore

/// Mutable box so a `@Sendable` date provider can observe test-controlled time.
private final class MutableDate: @unchecked Sendable {
    var value: Date
    init(_ value: Date) { self.value = value }
}

@Suite("AccountUsageTracker")
struct AccountUsageTrackerTests {
    private func makeDefaults() -> TunnelUsageDefaults {
        TunnelUsageDefaults(suiteName: "test.account.usage.\(UUID().uuidString)")
    }

    @Test
    func recordsPerTokenIndependently() async {
        let defaults = makeDefaults()
        defer { defaults.removePersistentDomain() }
        let tracker = AccountUsageTracker(defaults: defaults)

        await tracker.recordRequest(token: "token-alpha-0001", bytesIn: 100)
        await tracker.recordRequest(token: "token-beta-0002", bytesIn: 50)
        await tracker.recordBytesOut(token: "token-alpha-0001", bytes: 250)

        let snapshot = await tracker.snapshot()
        #expect(snapshot[AccountUsageTracker.storageKey(for: "token-alpha-0001")] == AccountUsageCounters(requestCount: 1, bytesIn: 100, bytesOut: 250))
        #expect(snapshot[AccountUsageTracker.storageKey(for: "token-beta-0002")] == AccountUsageCounters(requestCount: 1, bytesIn: 50, bytesOut: 0))
        #expect(snapshot[AccountUsageTracker.storageKey(for: "token-gamma-0003")] == nil)
    }

    @Test
    func persistsAcrossInstancesSameDay() async {
        let defaults = makeDefaults()
        defer { defaults.removePersistentDomain() }

        let first = AccountUsageTracker(defaults: defaults)
        await first.recordRequest(token: "token-alpha-0001", bytesIn: 100)

        let second = AccountUsageTracker(defaults: defaults)
        let snapshot = await second.snapshot()
        #expect(snapshot[AccountUsageTracker.storageKey(for: "token-alpha-0001")] == AccountUsageCounters(requestCount: 1, bytesIn: 100, bytesOut: 0))
    }

    @Test
    func rotatesOnNewDay() async {
        let defaults = makeDefaults()
        defer { defaults.removePersistentDomain() }
        let nowBox = MutableDate(Date())
        let tracker = AccountUsageTracker(defaults: defaults, dateProvider: { nowBox.value })

        await tracker.recordRequest(token: "token-alpha-0001", bytesIn: 100)
        nowBox.value = nowBox.value.addingTimeInterval(24 * 3600)
        let snapshot = await tracker.snapshot()
        #expect(snapshot.isEmpty)
    }

    @Test
    func trackedStreamCountsResponseBytes() async throws {
        let defaults = makeDefaults()
        defer { defaults.removePersistentDomain() }
        let tracker = AccountUsageTracker(defaults: defaults)

        let stream = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(Data("hello world".utf8))
            continuation.yield(Data("!".utf8))
            continuation.finish()
        }
        var collected = Data()
        for try await chunk in tracker.trackedStream(token: "token-alpha-0001", stream: stream) {
            collected.append(chunk)
        }
        #expect(String(decoding: collected, as: UTF8.self) == "hello world!")

        let snapshot = await tracker.snapshot()
        #expect(snapshot[AccountUsageTracker.storageKey(for: "token-alpha-0001")] == AccountUsageCounters(requestCount: 0, bytesIn: 0, bytesOut: 12))
    }

    @Test
    func storageKeyIsStableHashWithoutRawToken() {
        let first = AccountUsageTracker.storageKey(for: "token-alpha-0001")
        let second = AccountUsageTracker.storageKey(for: "token-alpha-0001")
        #expect(first == second)
        #expect(first.count == 64)
        #expect(!first.contains("token-alpha-0001"))
    }
}
