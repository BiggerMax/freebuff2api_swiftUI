import Foundation
import Testing
@testable import FreebuffCore

private final class MutableDate: @unchecked Sendable {
    var value: Date

    init(_ value: Date) {
        self.value = value
    }
}

struct TunnelUsageTests {
    @Test
    func persistsUsageAndResetsAtLocalMidnight() async throws {
        let suiteName = "TunnelUsageTests.\(UUID().uuidString)"
        let defaults = TunnelUsageDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain() }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let clock = MutableDate(ISO8601DateFormatter().date(from: "2026-08-20T23:59:00Z")!)
        let tracker = TunnelUsageTracker(defaults: defaults, calendar: calendar, dateProvider: { clock.value })

        await tracker.recordRequest(bytesIn: 12)
        await tracker.recordResponse(bytesOut: 34)
        #expect(await tracker.snapshot() == TunnelUsageSnapshot(
            date: "2026-08-20",
            requestCount: 1,
            bytesIn: 12,
            bytesOut: 34
        ))

        // 流式出站字节为节流落盘：跨实例恢复前需要 flush。
        await tracker.flush()
        let restored = TunnelUsageTracker(defaults: defaults, calendar: calendar, dateProvider: { clock.value })
        #expect(await restored.snapshot().totalBytes == 46)

        clock.value = ISO8601DateFormatter().date(from: "2026-08-21T00:01:00Z")!
        #expect(await restored.snapshot() == TunnelUsageSnapshot(
            date: "2026-08-21",
            requestCount: 0,
            bytesIn: 0,
            bytesOut: 0
        ))
    }

    @Test
    func throttledPersistenceFlushesOnDemand() async {
        let suiteName = "TunnelUsageTests.flush.\(UUID().uuidString)"
        let defaults = TunnelUsageDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain() }
        let tracker = TunnelUsageTracker(defaults: defaults)
        // 大量小 chunk：未达落盘阈值前只在内存累计。
        for _ in 0..<100 {
            await tracker.recordResponse(bytesOut: 10)
        }
        #expect(await tracker.snapshot().bytesOut == 1000)

        let before = TunnelUsageTracker(defaults: defaults)
        #expect(await before.snapshot().bytesOut == 0)

        await tracker.flush()
        let after = TunnelUsageTracker(defaults: defaults)
        #expect(await after.snapshot().bytesOut == 1000)
    }

    @Test
    func countsOnlyRequestsWhilePublicModeIsEnabled() async throws {
        let server = LocalHTTPServer(port: 18993)
        let defaults = TunnelUsageDefaults(suiteName: "TunnelUsageTests.service.\(UUID().uuidString)")
        defer { defaults.removePersistentDomain() }
        let tracker = TunnelUsageTracker(defaults: defaults)
        let service = FreebuffService(server: server, tunnelUsage: tracker)
        service.installHTTPHandler()
        await service.configure(apiKey: "usage-test-key", tokens: [])
        await service.startLocalServer()
        defer { Task { await service.stopLocalServer() } }
        try await Task.sleep(for: .milliseconds(100))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:18993/v1/models")!)
        request.setValue("Bearer usage-test-key", forHTTPHeaderField: "Authorization")
        _ = try await URLSession.shared.data(for: request)
        #expect(await service.tunnelUsageSnapshot().requestCount == 0)

        await service.setPublicMode(true)
        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let usage = await service.tunnelUsageSnapshot()
        #expect(usage.requestCount == 1)
        #expect(usage.bytesIn == 0)
        #expect(usage.bytesOut == Int64(data.count))

        await service.setPublicMode(false)
        _ = try await URLSession.shared.data(for: request)
        #expect(await service.tunnelUsageSnapshot().requestCount == 1)
    }
}
