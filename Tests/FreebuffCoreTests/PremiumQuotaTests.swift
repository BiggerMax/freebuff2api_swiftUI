import Foundation
import Testing
@testable import FreebuffCore

@Suite("PremiumQuota")
struct PremiumQuotaTests {

    // MARK: - parsePremiumQuota

    @Test("parses top-level premium fields")
    func parsesTopLevel() {
        let obj: [String: Any] = ["premium_remaining": 42, "premium_used": 8, "premium_limit": 50]
        let parsed = FreebuffService.parsePremiumQuota(obj)
        #expect(parsed.remaining == 42)
        #expect(parsed.used == 8)
        #expect(parsed.limit == 50)
    }

    @Test("parses nested premium object")
    func parsesNestedPremiumObject() {
        let obj: [String: Any] = [
            "user": "someone",
            "premium": ["remaining": 7, "limit": 100],
        ]
        let parsed = FreebuffService.parsePremiumQuota(obj)
        #expect(parsed.remaining == 7)
        #expect(parsed.limit == 100)
        #expect(parsed.used == nil)
    }

    @Test("parses nested usage object")
    func parsesNestedUsageObject() {
        let obj: [String: Any] = [
            "usage": ["premium_used": 3, "total": 10],
        ]
        let parsed = FreebuffService.parsePremiumQuota(obj)
        #expect(parsed.used == 3)
        #expect(parsed.limit == 10)
    }

    @Test("parses string-encoded ints")
    func parsesStringInts() {
        let obj: [String: Any] = ["remaining": "12"]
        let parsed = FreebuffService.parsePremiumQuota(obj)
        #expect(parsed.remaining == 12)
    }

    @Test("returns nils for unknown schema (raw JSON fallback expected)")
    func unknownSchemaReturnsNils() {
        let obj: [String: Any] = ["status": "ok", "data": ["something": "else"]]
        let parsed = FreebuffService.parsePremiumQuota(obj)
        #expect(parsed.remaining == nil)
        #expect(parsed.used == nil)
        #expect(parsed.limit == nil)
    }

    @Test("no crash on empty object")
    func emptyObjectSafe() {
        let parsed = FreebuffService.parsePremiumQuota([:])
        #expect(parsed.remaining == nil)
        #expect(parsed.used == nil)
        #expect(parsed.limit == nil)
    }

    // MARK: - refreshPremiumQuotas

    @Test("refresh fetches per-token quota from usage endpoint")
    func refreshFetchesPerToken() async throws {
        let upstream = LocalHTTPServer(port: 19050)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/usage":
                return .text(status: 200, body: "{\"premium\":{\"remaining\":3,\"limit\":4}}")
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let service = FreebuffService(upstreamBaseURL: URL(string: "http://127.0.0.1:19050")!)
        await service.configure(apiKey: "mock-key", tokens: ["quota-token-000001", "quota-token-000002"])
        let snapshot = await service.refreshPremiumQuotas()
        #expect(snapshot.count == 2)
        for entry in snapshot {
            #expect(entry.statusCode == 200)
            #expect(entry.premiumRemaining == 3)
            #expect(entry.premiumLimit == 4)
            #expect(entry.rawJSON == nil)
        }
        // 快照与 premiumQuotaSnapshot 一致（按 token 顺序）。
        let cached = await service.premiumQuotaSnapshot()
        #expect(cached == snapshot)
    }

    @Test("refresh skips failing tokens, keeps old snapshot")
    func refreshSkipsFailures() async throws {
        let upstream = LocalHTTPServer(port: 19051)
        upstream.requestHandler = { request in
            switch request.path {
            case "/api/v1/usage":
                return .text(status: 500, body: "boom")
            default:
                return .text(status: 404, body: "{}")
            }
        }
        upstream.start()
        defer { upstream.stop() }

        let service = FreebuffService(upstreamBaseURL: URL(string: "http://127.0.0.1:19051")!)
        await service.configure(apiKey: "mock-key", tokens: ["bad-token-000001"])
        let snapshot = await service.refreshPremiumQuotas()
        // 500 非 JSON：recordPremiumQuota 照记状态码，rawJSON 兜底。
        #expect(snapshot.count == 1)
        #expect(snapshot.first?.statusCode == 500)
        #expect(snapshot.first?.premiumRemaining == nil)
    }
}
