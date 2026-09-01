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
}
