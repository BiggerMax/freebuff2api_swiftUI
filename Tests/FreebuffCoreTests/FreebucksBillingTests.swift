import Foundation
import Testing
@testable import FreebuffCore

/// 新计费（2026-09 起）：Freebucks 按会话计费。
/// 契约来源：官方 `common/src/types/freebuff-session.ts` 的 `FreebuffFreebucksInfo`。
@Suite("FreebucksBilling")
struct FreebucksBillingTests {

    /// 一段真实形状的会话响应（含高峰附加费）。
    private static func session(prices: [String: Double], balance: Double, peakIds: [String] = [], surcharge: Double = 0, exempt: Bool = false) -> [String: Any] {
        var fb: [String: Any] = [
            "quotaExempt": exempt,
            "balance": balance,
            "planId": NSNull(),
            "daily": ["limit": 20, "spent": 12, "remaining": 8, "resetAt": "2026-09-11T07:00:00.000Z"],
            "wallet": ["balance": balance - 8, "monthlyBonus": 0],
            "prices": prices,
        ]
        if !peakIds.isEmpty {
            fb["peak"] = ["modelIds": peakIds, "surcharge": surcharge, "endsAt": "2026-09-10T10:00:00.000Z"]
        }
        return ["status": "active", "freebucks": fb]
    }

    @Test("解析会话响应里的 freebucks 钱包块")
    func parsesSnapshot() throws {
        let snapshot = try #require(FreebuffFreebucks.parse(from: Self.session(
            prices: ["openai/gpt-5.6-luna": 12, "upstage/solar-pro4": 5],
            balance: 38
        )))
        #expect(snapshot.balance == 38)
        #expect(snapshot.daily?.remaining == 8)
        #expect(snapshot.daily?.resetAt != nil)
        #expect(snapshot.wallet?.balance == 30)
        #expect(snapshot.prices["openai/gpt-5.6-luna"] == 12)
        #expect(snapshot.quotaExempt == false)
    }

    @Test("没有 freebucks 块 → nil（旧服务端/未进入 rollout，行为不变）")
    func absentBlockIsNil() {
        #expect(FreebuffFreebucks.parse(from: ["status": "active", "rateLimitsByModel": [:]]) == nil)
    }

    @Test("高峰附加费计入单价：floor(balance / (base + surcharge))")
    func peakSurchargeApplies() throws {
        let snapshot = try #require(FreebuffFreebucks.parse(from: Self.session(
            prices: ["openai/gpt-5.6-luna": 12],
            balance: 38,
            peakIds: ["openai/gpt-5.6-luna"],
            surcharge: 6
        )))
        #expect(snapshot.price(for: "openai/gpt-5.6-luna") == 18)
        #expect(snapshot.affordableSessions(for: "openai/gpt-5.6-luna") == 2)
    }

    @Test("非高峰按 base 价；不在 prices 里的模型交回旧逻辑（nil）")
    func nonMeteredFallsBackToLegacy() throws {
        let snapshot = try #require(FreebuffFreebucks.parse(from: Self.session(
            prices: ["upstage/solar-pro4": 5],
            balance: 38
        )))
        #expect(snapshot.price(for: "upstage/solar-pro4") == 5)
        #expect(snapshot.affordableSessions(for: "mimo/mimo-v2.5") == nil)
        #expect(snapshot.canAfford("mimo/mimo-v2.5"))
    }

    @Test("quotaExempt 账号零余额也能开会话")
    func quotaExemptIgnoresBalance() throws {
        let snapshot = try #require(FreebuffFreebucks.parse(from: Self.session(
            prices: ["openai/gpt-5.6-luna": 12],
            balance: 0,
            exempt: true
        )))
        #expect(snapshot.affordableSessions(for: "openai/gpt-5.6-luna") == .infinity)
        #expect(snapshot.canAfford("openai/gpt-5.6-luna"))
    }

    @Test("余额不足一次会话 → 不可负担")
    func poorAccountCannotAfford() throws {
        let snapshot = try #require(FreebuffFreebucks.parse(from: Self.session(
            prices: ["openai/gpt-5.6-luna": 12],
            balance: 4
        )))
        #expect(snapshot.affordableSessions(for: "openai/gpt-5.6-luna") == 0)
        #expect(!snapshot.canAfford("openai/gpt-5.6-luna"))
    }

    @Test("付费窗口/日重置时刻解析为 Date")
    func parsesResetInstants() throws {
        let snapshot = try #require(FreebuffFreebucks.parse(from: Self.session(
            prices: ["openai/gpt-5.6-luna": 12],
            balance: 38,
            peakIds: ["openai/gpt-5.6-luna"],
            surcharge: 6
        )))
        #expect(snapshot.peak?.endsAt != nil)
        #expect(snapshot.peak?.surcharge == 6)
    }
}

/// 账号池对新计费的接入：可负担性过滤 + 拒绝状态识别。
@Suite("FreebucksAccountPool")
struct FreebucksAccountPoolTests {

    private func pool() -> AccountPool {
        AccountPool(tokens: ["token-aaaa-1111", "token-bbbb-2222"])
    }

    private func snapshot(balance: Double, price: Double) throws -> FreebuffFreebucks {
        try #require(FreebuffFreebucks.parse(from: ["freebucks": [
            "balance": balance,
            "prices": ["openai/gpt-5.6-luna": price],
        ]]))
    }

    @Test("付不起的号被跳过（只过滤不重排）；全付不起时回退全池")
    func selectionSkipsUnaffordable() throws {
        let now = Date()
        var p = pool()
        p.recordFreebucks(token: "token-aaaa-1111", snapshot: try snapshot(balance: 4, price: 12), now: now)
        p.recordFreebucks(token: "token-bbbb-2222", snapshot: try snapshot(balance: 38, price: 12), now: now)

        let candidates = p.orderedCandidates(model: "openai/gpt-5.6-luna", now: now)
        #expect(candidates == ["token-bbbb-2222"])

        // 两个号都付不起 → 回退全池（让上游拒绝，而不是本地编造错误）
        var poor = pool()
        poor.recordFreebucks(token: "token-aaaa-1111", snapshot: try snapshot(balance: 1, price: 12), now: now)
        poor.recordFreebucks(token: "token-bbbb-2222", snapshot: try snapshot(balance: 2, price: 12), now: now)
        #expect(poor.orderedCandidates(model: "openai/gpt-5.6-luna", now: now).count == 2)
    }

    @Test("非 metered 模型不做可负担性过滤（旧计费行为不变）")
    func nonMeteredModelKeepsAllCandidates() throws {
        let now = Date()
        var p = pool()
        p.recordFreebucks(token: "token-aaaa-1111", snapshot: try snapshot(balance: 0, price: 12), now: now)
        #expect(p.orderedCandidates(model: "mimo/mimo-v2.5", now: now).count == 2)
        // 不传 model 时行为与旧版完全一致
        #expect(p.orderedCandidates(now: now).count == 2)
    }

    @Test("spend_limited / 402 被识别为新计费下的额度拒绝")
    func recognizesNewBillingRefusals() {
        #expect(AccountPool.deriveAccountState(status: 200, upstreamState: "spend_limited") == "spend_limited")
        #expect(AccountPool.deriveAccountState(status: 402) == "spend_limited")
        // 临时拒绝不进 disabled（由冷却机制处理）
        let now = Date()
        var p = pool()
        p.recordObservation(token: "token-aaaa-1111", status: 402, now: now)
        #expect(!p.isDisabled(token: "token-aaaa-1111"))
    }
}

/// 账号用量快照向 UI（模型中心）暴露 Freebucks 单价与免额度标记。
@Suite("FreebucksUsageSnapshot")
struct FreebucksUsageSnapshotTests {

    @Test("accountUsageSnapshot 暴露单价（含高峰附加费）与余额")
    func snapshotExposesPrices() async throws {
        let upstream = LocalHTTPServer(port: 19110)
        upstream.requestHandler = { request in
            if request.path == "/api/v1/usage" {
                let body = """
                {"premium":{"remaining":3,"limit":4},
                 "freebucks":{"balance":38,"prices":{"openai/gpt-5.6-luna":12},
                              "daily":{"remaining":8},
                              "peak":{"modelIds":["openai/gpt-5.6-luna"],"surcharge":6}}}
                """
                return .text(status: 200, body: body)
            }
            return .text(status: 404, body: "{}")
        }
        upstream.start()
        defer { upstream.stop() }

        let service = FreebuffService(upstreamBaseURL: URL(string: "http://127.0.0.1:19110")!)
        await service.configure(apiKey: "mock-key", tokens: ["fb-token-000001"])
        _ = await service.refreshPremiumQuotas()

        let entry = try #require(await service.accountUsageSnapshot().first)
        #expect(entry.freebucksBalance == 38)
        #expect(entry.freebucksDailyRemaining == 8)
        // 高峰附加费已计入单价：12 + 6 = 18。
        #expect(entry.freebucksPrices["openai/gpt-5.6-luna"] == 18)
        #expect(entry.freebucksQuotaExempt == false)
        // 非 meter 模型不出现在单价表里。
        #expect(entry.freebucksPrices["mimo/mimo-v2.5"] == nil)
    }

    @Test("quotaExempt 账号打标，零余额也免额度")
    func snapshotMarksQuotaExempt() async throws {
        let upstream = LocalHTTPServer(port: 19112)
        upstream.requestHandler = { request in
            if request.path == "/api/v1/usage" {
                return .text(status: 200, body: "{\"freebucks\":{\"quotaExempt\":true,\"balance\":0,\"prices\":{\"openai/gpt-5.6-luna\":12}}}")
            }
            return .text(status: 404, body: "{}")
        }
        upstream.start()
        defer { upstream.stop() }

        let service = FreebuffService(upstreamBaseURL: URL(string: "http://127.0.0.1:19112")!)
        await service.configure(apiKey: "mock-key", tokens: ["fb-exempt-000001"])
        _ = await service.refreshPremiumQuotas()

        let entry = try #require(await service.accountUsageSnapshot().first)
        #expect(entry.freebucksQuotaExempt)
        #expect(entry.freebucksBalance == 0)
    }
}
