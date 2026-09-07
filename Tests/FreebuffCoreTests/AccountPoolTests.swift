import Foundation
import Testing
@testable import FreebuffCore

struct AccountPoolTests {
    @Test
    func sessionOwnerPreferredAndCoolingSkippedRoundRobin() {
        let now = Date(timeIntervalSince1970: 1000)
        var pool = AccountPool(tokens: ["account-one-token", "account-two-token", "account-three-token"])
        pool.markCooldown(token: "account-one-token", for: 300, now: now)

        let candidates = pool.orderedCandidates(preferredToken: "account-three-token", now: now)
        // 冷却账号被跳过（workers 的 cooldowns Map 语义）。
        #expect(!candidates.contains("account-one-token"))
        // 会话亲和：持有可用 session 的账号排最前直接复用。
        #expect(candidates.first == "account-three-token")
        // 其余按最近使用/配置顺序跟在后面，供请求内多账号重试。
        #expect(candidates == ["account-three-token", "account-two-token"])
    }

    @Test
    func prefersRecentlyUsedAccountUntilItFails() {
        // 核心回归（对齐“用完一个账号再换下一个”）：连续请求必须锁定同一个
        // 账号（最近使用的优先），而不是 round-robin 轮流分摊。
        let now = Date(timeIntervalSince1970: 1000)
        var pool = AccountPool(tokens: ["account-one-token", "account-two-token", "account-three-token"])
        // 从未用过的账号按配置顺序，且多次调用保持不变（不轮流）。
        #expect(pool.orderedCandidates(now: now).first == "account-one-token")
        #expect(pool.orderedCandidates(now: now).first == "account-one-token")
        #expect(pool.orderedCandidates(now: now).first == "account-one-token")
        // 记录使用后：最近使用的账号持续优先。
        pool.recordUsage(token: "account-two-token", now: now)
        #expect(pool.orderedCandidates(now: now).first == "account-two-token")
        // 最近使用的账号进入冷却：换到下一个最近使用的账号。
        pool.markCooldown(token: "account-two-token", for: 300, now: now)
        #expect(pool.orderedCandidates(now: now).first == "account-one-token")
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
    func coolingAccountSkippedAndMostRecentlyUsedTakesOver() {
        // 最近使用的账号进入冷却时被跳过，由下一个最近使用的账号接管，
        // 且多次调用保持不变（不是轮流），不会因为会话亲和而卡死。
        let now = Date(timeIntervalSince1970: 3000)
        var pool = AccountPool(tokens: ["account-one-token", "account-two-token", "account-three-token"])
        pool.recordUsage(token: "account-two-token", now: now)
        pool.markCooldown(token: "account-two-token", for: 300, now: now)

        let first = pool.orderedCandidates(now: now)
        #expect(first == ["account-one-token", "account-three-token"])
        let second = pool.orderedCandidates(now: now)
        #expect(second == first)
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

    @Test
    func soonestExpiringEvictsEarliestAndKeepsOthers() {
        // 全部冷却时，驱逐最早到期账号并返回它（让请求继续，429 会再次接管）。
        let now = Date(timeIntervalSince1970: 7000)
        var pool = AccountPool(tokens: ["account-one-token", "account-two-token"])
        pool.markCooldown(token: "account-one-token", for: 120, now: now)
        pool.markCooldown(token: "account-two-token", for: 30, now: now)

        #expect(pool.soonestExpiring(now: now) == "account-two-token")
        // 被驱逐的账号不再冷却；另一个仍冷却。
        #expect(pool.orderedCandidates(now: now) == ["account-two-token"])
        #expect(pool.status(now: now) == AccountPoolStatus(total: 2, available: 1, coolingDown: 1))
    }

    @Test
    func soonestExpiringReturnsNilWhenNothingCooling() {
        var pool = AccountPool(tokens: ["account-one-token"])
        #expect(pool.soonestExpiring(now: Date(timeIntervalSince1970: 8000)) == nil)
    }

    @Test
    func parseCooldownUsesServerRetryAfterMs() {
        // luna 等模型 429 返回毫秒值：如实采用并封顶 6 小时（workers 版语义）——
        // 数小时的超长窗口多为 IP 级限流，超过视为异常读数。
        let normal = try! FreebuffService.parseCooldown(#"{"retryAfterMs": 15506639}"#, status: 429).map { $0 } ?? 0
        #expect(abs(normal - 15506.639) < 0.01) // 约 4.3 小时，未触及封顶
        #expect(FreebuffService.parseCooldown(#"{"retryAfterMs": 30000000000}"#, status: 429) == FreebuffService.maxServerSuggestedCooldown)
        #expect(FreebuffService.parseCooldown(#"{"retryAfterMs": 45000}"#, status: 429) == 45)
    }

    @Test
    func parseCooldownFallsBackToFixedWhenNoHint() {
        #expect(FreebuffService.parseCooldown(nil, status: 429) == nil)
        #expect(FreebuffService.parseCooldown("some unrelated error", status: 429) == nil)
    }

    @Test
    func parseCooldownReadsRelativeText() {
        #expect(FreebuffService.parseCooldown("try again in 2h 15m 30s", status: 429) == 8130)
        #expect(FreebuffService.parseCooldown("try again in 40 seconds", status: 429) == 40)
    }

    @Test
    func permanentlyDisabledAccountDetachedFromRotation() {
        let now = Date(timeIntervalSince1970: 9000)
        var pool = AccountPool(tokens: ["account-one-token", "account-two-token"])
        // 401 被视为 token 永久失效（token_invalid）：账号移出轮换。
        pool.recordObservation(token: "account-two-token", status: 401, now: now)

        #expect(pool.isUsable(token: "account-one-token", now: now))
        #expect(!pool.isUsable(token: "account-two-token", now: now))
        #expect(pool.isDisabled(token: "account-two-token"))
    }

    @Test
    func accountObservationExpiresUnusedOrUnknownDefaultsUsable() {
        let now = Date(timeIntervalSince1970: 10000)
        var pool = AccountPool(tokens: ["account-one-token"])
        #expect(pool.isUsable(token: "account-one-token", now: now))
        // 无法判定的状态（如 5xx / 网络错误）不记录，账号保持可用。
        pool.recordObservation(token: "account-one-token", status: 502, now: now)
        #expect(pool.isUsable(token: "account-one-token", now: now))
    }

    @Test
    func temporaryRateLimitObservationDoesNotExcludeAccount() {
        // 回归：spend_limited / rate_limited 是临时限流，应由冷却机制处理。
        // 健康观察不应把它们当成“不可用”而将账号挤出候选池——否则其它账号
        // 还在冷却时，全池会被收窄到只剩一个账号，永远无法全账号轮询。
        let now = Date(timeIntervalSince1970: 10500)
        var pool = AccountPool(tokens: ["account-one-token", "account-two-token"])
        pool.recordObservation(token: "account-two-token", status: 429, upstreamState: "spend_limited", now: now)
        #expect(pool.isUsable(token: "account-two-token", now: now))
        // 未被永久禁用，只是临时限流。
        #expect(!pool.isDisabled(token: "account-two-token"))
        // orderedCandidates 仍把两个账号都列为候选项（排序按最近使用优先）。
        let candidates = pool.orderedCandidates(now: now)
        #expect(candidates.count == 2)
        #expect(candidates.contains("account-two-token"))
    }

    @Test
    func permanentlyDisabledAccountsExcludedFromRotation() {
        let now = Date(timeIntervalSince1970: 11000)
        var pool = AccountPool(tokens: ["account-one-token", "account-two-token", "account-three-token"])
        // 永久禁用（token_invalid / banned / country_blocked）才会被移出轮换。
        pool.recordObservation(token: "account-one-token", status: 401, now: now)
        pool.recordObservation(token: "account-two-token", status: 401, now: now)

        #expect(pool.orderedCandidates(now: now) == ["account-three-token"])
        var double = AccountPool(tokens: ["account-one-token", "account-two-token"])
        double.recordObservation(token: "account-one-token", status: 401, now: now)
        double.recordObservation(token: "account-two-token", status: 401, now: now)
        #expect(double.isDisabled(token: "account-one-token"))
        #expect(double.isDisabled(token: "account-two-token"))
        #expect(double.orderedCandidates(now: now).isEmpty)
        // 永久禁用同时清掉冷却，避免“所有账号都在冷却”的误报。
        #expect(double.status(now: now).coolingDown == 0)
    }

    @Test
    func deriveAccountStateCoversUpstreamCodes() {
        #expect(AccountPool.deriveAccountState(status: 200) == "ok")
        #expect(AccountPool.deriveAccountState(status: 404) == "ok")
        #expect(AccountPool.deriveAccountState(status: 401) == "token_invalid")
        #expect(AccountPool.deriveAccountState(status: 403) == "blocked")
        #expect(AccountPool.deriveAccountState(status: 403, upstreamState: "banned") == "banned")
        #expect(AccountPool.deriveAccountState(status: 429) == "rate_limited")
        #expect(AccountPool.deriveAccountState(status: 500) == nil)
        #expect(AccountPool.deriveAccountState(status: 200, upstreamState: "rate_limited") == "rate_limited")
    }

    @Test
    func failureCountTracksConsecutiveFailures() {
        var pool = AccountPool(tokens: ["account-one-token"])
        #expect(pool.failureCount(for: "account-one-token") == 0)
        pool.recordFailure(token: "account-one-token")
        pool.recordFailure(token: "account-one-token")
        #expect(pool.failureCount(for: "account-one-token") == 2)
        pool.recordUsage(token: "account-one-token", now: Date(timeIntervalSince1970: 6000))
        #expect(pool.failureCount(for: "account-one-token") == 0)
    }

    @Test
    func parseCooldownHonorsHintsForAnyStatusAlignedWithWorkers() {
        // 对齐 workers 版 parseCooldown：提示文本对任意状态码生效；
        // “401 不冷却”由策略层（cooldownDuration 恒返回 0）保证，而不是解析层。
        #expect(FreebuffService.parseCooldown("try again in 2h 15m 30s", status: 403) == 8130)
        #expect(FreebuffService.parseCooldown(#"{"retryAfterMs": 30000}"#, status: 401) == 30)
    }

    @Test
    func parseCooldownCapsAtSixHours() throws {
        // 对齐 workers 版的 6 小时封顶：超长 IP 级窗口被截断，短窗口如实采用。
        let huge = FreebuffService.parseCooldown(#"{"retryAfterMs": 15506639000}"#, status: 429)
        #expect(huge == FreebuffService.maxServerSuggestedCooldown)
        let hours = try #require(FreebuffService.parseCooldown(#"{"retryAfterMs": 15506639}"#, status: 429))
        #expect(abs(hours - 15506.639) < 0.01) // 约 4.3 小时，未触及封顶
        let textHours = FreebuffService.parseCooldown("try again in 3h 20m", status: 429)
        #expect(textHours == 12000)
        // 短窗口仍然如实采用。
        #expect(FreebuffService.parseCooldown(#"{"retryAfterMs": 30000}"#, status: 429) == 30)
    }

    @Test
    func ipScopedFailureDetection() {
        #expect(FreebuffService.isIPScopedFailure(#"{"status":"ip_capped","retryAfterMs":60000}"#))
        #expect(FreebuffService.isIPScopedFailure(#"{"state":"country_blocked"}"#))
        #expect(FreebuffService.isIPScopedFailure(#"{"status":"rate_limited"}"#) == false)
        #expect(FreebuffService.isIPScopedFailure(nil) == false)
        #expect(FreebuffService.isIPScopedFailure("") == false)
    }

    @Test
    func staleSessionGateDetectionRequiresExactStatusAndCode() {
        // 状态码+错误码同时精确匹配才算僵死会话（对齐 workers SESSION_GATE_RECOVERY）。
        #expect(FreebuffService.isStaleSessionGate(status: 409, body: #"{"error":{"code":"session_superseded"}}"#))
        #expect(FreebuffService.isStaleSessionGate(status: 428, body: #"{"status":"waiting_room_required"}"#))
        #expect(FreebuffService.isStaleSessionGate(status: 410, body: #"{"error":{"code":"session_expired"}}"#))
        #expect(FreebuffService.isStaleSessionGate(status: 409, body: #"{"error":{"code":"session_model_mismatch"}}"#))
        // 状态码不匹配不算。
        #expect(!FreebuffService.isStaleSessionGate(status: 500, body: #"{"error":{"code":"session_superseded"}}"#))
        // 错误码不匹配不算。
        #expect(!FreebuffService.isStaleSessionGate(status: 409, body: #"{"error":{"code":"rate_limited"}}"#))
        // 非 JSON 不算。
        #expect(!FreebuffService.isStaleSessionGate(status: 409, body: "plain text"))
        #expect(!FreebuffService.isStaleSessionGate(status: 409, body: nil))
        // workers 兼容：旧上游把模型不匹配包装成 HTTP 502。
        #expect(FreebuffService.looksLikeStaleModelMismatch(status: 502, body: "upstream: session_model_mismatch"))
        #expect(FreebuffService.looksLikeStaleModelMismatch(status: 502, body: "not valid for limited access"))
        #expect(!FreebuffService.looksLikeStaleModelMismatch(status: 409, body: "session_model_mismatch"))
    }

    @Test
    func stableFingerprintDeterministicAndPrefixed() {
        let a1 = FreebuffService.stableFingerprint("token-alpha")
        let a2 = FreebuffService.stableFingerprint("token-alpha")
        let b = FreebuffService.stableFingerprint("token-beta")
        // 主机级稳定：同机跨账号一致（官方 fingerprint.ts 语义；按 token 区分
        // 会呈现多设备，是农场形状）。同一进程内永远同一指纹。
        #expect(a1 == a2)
        // 不同 token 同一主机指纹相同。
        #expect(a1 == b)
        #expect(a1 == FreebuffService.hostStableFingerprint())
        // 会话级 client_id：同 session 稳定，不同 session 不同。
        #expect(FreebuffService.clientIdForSession(instanceID: "sess-1") == FreebuffService.clientIdForSession(instanceID: "sess-1"))
        #expect(FreebuffService.clientIdForSession(instanceID: "sess-1") != FreebuffService.clientIdForSession(instanceID: "sess-2"))
        // 官方 enhanced- 前缀 + 双种子 FNV-1a 的 16 位 hex。
        #expect(a1.hasPrefix("enhanced-"))
        #expect(a1.count == "enhanced-".count + 16)
        #expect(a1.dropFirst("enhanced-".count).allSatisfy { $0.isHexDigit })
    }
}
