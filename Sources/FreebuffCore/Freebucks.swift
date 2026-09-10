import Foundation

/// 新计费（2026-09 起）的上游契约：**Freebucks 按会话计费**。
///
/// 对应官方 `common/src/types/freebuff-session.ts` 的 `FreebuffFreebucksInfo`：
/// ```
/// freebucks: {
///   quotaExempt?: Bool, balance: Double,
///   daily:  { limit, spent, remaining, resetAt },
///   wallet: { balance, monthlyBonus, nextBonusAt? },
///   planId: String?,
///   prices: { modelId -> Freebucks },   // 会话单价；只含在 meter 上的模型
///   peak?:  { modelIds, surcharge, endsAt },  // 高峰附加费（DeepSeek 贵窗口）
/// }
/// ```
///
/// 相对旧的 `rateLimitsByModel`（每模型 N 次/天）的关键差异：
/// 1. 在 `prices` 里的模型走钱包：一次会话扣 `price` 个 Freebucks，
///    可开次数 = `floor(balance / price)`；官方原文：“For models in `prices`,
///    this balance takes precedence over legacy `rateLimitsByModel`”。
/// 2. 免费池 = `daily(limit − spent) + wallet.balance`，按太平洋日重置。
/// 3. 高峰时 `peak.modelIds` 里的行单价 = `price + surcharge`。
/// 4. 拒绝用 `spend_limited`（当日供应商花费预算用尽，只挡新会话）。
/// 5. `quotaExempt` 账号零余额也能开会话。
///
/// 兼容策略：只在观测到 `freebucks` 时启用新路径，否则完全走旧逻辑，
/// 因此未进入 rollout 的账号/旧服务端行为不变。
public struct FreebuffFreebucks: Sendable, Equatable {
    public struct Daily: Sendable, Equatable {
        public let limit: Double?
        public let spent: Double?
        public let remaining: Double?
        public let resetAt: Date?

        public init(limit: Double?, spent: Double?, remaining: Double?, resetAt: Date?) {
            self.limit = limit
            self.spent = spent
            self.remaining = remaining
            self.resetAt = resetAt
        }
    }

    public struct Wallet: Sendable, Equatable {
        public let balance: Double?
        public let monthlyBonus: Double?
        public let nextBonusAt: Date?

        public init(balance: Double?, monthlyBonus: Double?, nextBonusAt: Date?) {
            self.balance = balance
            self.monthlyBonus = monthlyBonus
            self.nextBonusAt = nextBonusAt
        }
    }

    public struct Peak: Sendable, Equatable {
        public let modelIds: [String]
        public let surcharge: Double
        public let endsAt: Date?

        public init(modelIds: [String], surcharge: Double, endsAt: Date?) {
            self.modelIds = modelIds
            self.surcharge = surcharge
            self.endsAt = endsAt
        }
    }

    public let quotaExempt: Bool
    public let balance: Double?
    public let planId: String?
    public let daily: Daily?
    public let wallet: Wallet?
    /// 会话单价（不含高峰附加费），只含在 meter 上的模型。
    public let prices: [String: Double]
    public let peak: Peak?
    public let capturedAt: Date

    public init(
        quotaExempt: Bool,
        balance: Double?,
        planId: String?,
        daily: Daily?,
        wallet: Wallet?,
        prices: [String: Double],
        peak: Peak?,
        capturedAt: Date
    ) {
        self.quotaExempt = quotaExempt
        self.balance = balance
        self.planId = planId
        self.daily = daily
        self.wallet = wallet
        self.prices = prices
        self.peak = peak
        self.capturedAt = capturedAt
    }

    /// 从会话响应体解析；没有 `freebucks` 块返回 nil（旧服务端 / 未进入 rollout）。
    public static func parse(from object: [String: Any], now: Date = Date()) -> FreebuffFreebucks? {
        guard let raw = object["freebucks"] as? [String: Any] else { return nil }
        func number(_ value: Any?) -> Double? {
            if let d = value as? Double { return d }
            if let i = value as? Int { return Double(i) }
            if let s = value as? String, let d = Double(s) { return d }
            return nil
        }
        func date(_ value: Any?) -> Date? {
            guard let s = value as? String else { return nil }
            // 上游 resetAt/endsAt 是带毫秒的 ISO instant（2026-09-11T07:00:00.000Z），
            // 默认 ISO8601DateFormatter 不接受小数秒，必须两种都试。
            let withFraction = ISO8601DateFormatter()
            withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let parsed = withFraction.date(from: s) { return parsed }
            return ISO8601DateFormatter().date(from: s)
        }
        var prices: [String: Double] = [:]
        if let rawPrices = raw["prices"] as? [String: Any] {
            for (modelId, value) in rawPrices {
                if let d = number(value) { prices[modelId] = d }
            }
        }
        var daily: Daily?
        if let rawDaily = raw["daily"] as? [String: Any] {
            daily = Daily(
                limit: number(rawDaily["limit"]),
                spent: number(rawDaily["spent"]),
                remaining: number(rawDaily["remaining"]),
                resetAt: date(rawDaily["resetAt"])
            )
        }
        var wallet: Wallet?
        if let rawWallet = raw["wallet"] as? [String: Any] {
            wallet = Wallet(
                balance: number(rawWallet["balance"]),
                monthlyBonus: number(rawWallet["monthlyBonus"]),
                nextBonusAt: date(rawWallet["nextBonusAt"])
            )
        }
        var peak: Peak?
        if let rawPeak = raw["peak"] as? [String: Any],
           let ids = rawPeak["modelIds"] as? [String], !ids.isEmpty {
            peak = Peak(
                modelIds: ids,
                surcharge: number(rawPeak["surcharge"]) ?? 0,
                endsAt: date(rawPeak["endsAt"])
            )
        }
        return FreebuffFreebucks(
            quotaExempt: raw["quotaExempt"] as? Bool == true,
            balance: number(raw["balance"]),
            planId: raw["planId"] as? String,
            daily: daily,
            wallet: wallet,
            prices: prices,
            peak: peak,
            capturedAt: now
        )
    }

    /// 该模型当前会话单价（含高峰附加费）；不在 meter 上返回 nil。
    public func price(for model: String) -> Double? {
        guard let base = prices[model] else { return nil }
        let surcharge = peak?.modelIds.contains(model) == true ? (peak?.surcharge ?? 0) : 0
        return base + surcharge
    }

    /// 按当前余额还能开几次会话；非 metered 模型返回 nil（交回旧逻辑）。
    /// `quotaExempt` 账号无额度概念 → `.infinity`。
    public func affordableSessions(for model: String) -> Double? {
        guard let price = price(for: model) else { return nil }
        if quotaExempt { return .infinity }
        if price <= 0 { return .infinity }
        return ((balance ?? 0) / price).rounded(.down)
    }

    /// 至少还能开一次会话。
    public func canAfford(_ model: String) -> Bool {
        guard let sessions = affordableSessions(for: model) else { return true }
        return sessions >= 1
    }
}
