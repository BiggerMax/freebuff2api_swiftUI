import Foundation

public struct AccountPoolStatus: Sendable, Equatable {
    public let total: Int
    public let available: Int
    public let coolingDown: Int
    /// 被上游确认永久不可用（封禁/地区限制/token 失效）而移出轮换的账号数。
    public let disabled: Int

    public init(total: Int, available: Int, coolingDown: Int, disabled: Int = 0) {
        self.total = total
        self.available = available
        self.coolingDown = coolingDown
        self.disabled = disabled
    }
}

/// 账号健康观察：从真实业务请求响应判定的一次账号状态，带检查时间戳。
/// 与原版 freebuff2api 的 `acctHealth`（TTL 10 分钟）语义一致。
public struct AccountHealthState: Sendable, Equatable {
    public let state: String
    public let checkedAt: Date

    public init(state: String, checkedAt: Date) {
        self.state = state
        self.checkedAt = checkedAt
    }
}

public struct AccountDetail: Sendable, Equatable, Identifiable {
    public let maskedID: String
    public let isCooling: Bool
    public let coolsUntil: Date?
    public let consecutiveFailures: Int
    public let lastUsed: Date?

    public var id: String { maskedID }

    public init(
        maskedID: String,
        isCooling: Bool,
        coolsUntil: Date?,
        consecutiveFailures: Int,
        lastUsed: Date?
    ) {
        self.maskedID = maskedID
        self.isCooling = isCooling
        self.coolsUntil = coolsUntil
        self.consecutiveFailures = consecutiveFailures
        self.lastUsed = lastUsed
    }
}

public struct AccountPool: Sendable {
    private var tokens: [String] = []
    private var cooldowns: [String: Date] = [:]
    private var lastUsed: [String: Date] = [:]
    private var consecutiveFailures: [String: Int] = [:]
    private var health: [String: AccountHealthState] = [:]
    /// 上游确认的永久性不可用账号（banned / country_blocked / token_invalid）。
    /// 这些账号冷却后重试只会再次失败，因此直接移出轮换，而不是反复进入冷却。
    private var disabled: Set<String> = []
    /// 新计费（2026-09 起）：每号最近一次观测到的 Freebucks 钱包快照。
    /// 只用于“该号是否付得起当前模型一次会话”的可行性过滤与 UI 展示；
    /// 旧计费账号（无 freebucks 块）不记录，行为完全不变。
    private var freebucks: [String: FreebuffFreebucks] = [:]
    /// 健康观察有效期：超过此时长后视同未观测（回退为可用），避免误杀。
    public static let observationTTL: TimeInterval = 10 * 60

    /// 推导为永久禁用状态的账号健康状态集合。
    static let permanentlyUnusableStates: Set<String> = ["banned", "country_blocked", "token_invalid"]

    public init(tokens: [String] = []) {
        configure(tokens: tokens)
    }

    public var count: Int { tokens.count }

    /// All configured tokens, in configuration order.
    public var allTokens: [String] { tokens }

    public mutating func configure(tokens newTokens: [String]) {
        var seen = Set<String>()
        tokens = newTokens
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count > 8 && seen.insert($0).inserted }
        cooldowns = cooldowns.filter { tokens.contains($0.key) }
        lastUsed = lastUsed.filter { tokens.contains($0.key) }
        consecutiveFailures = consecutiveFailures.filter { tokens.contains($0.key) }
        health = health.filter { tokens.contains($0.key) }
        freebucks = freebucks.filter { tokens.contains($0.key) }
        disabled = disabled.filter { tokens.contains($0) }
    }

    /// 账号选择：**优先把一个账号的额度用完再切换下一个**。
    ///
    /// 1. 按最近使用时间倒序：连续请求优先复用最近服务过的账号（sticky），
    ///    直到它失败进入冷却/被移出轮换，才换到下一个最近使用过的账号——不再
    ///    round-robin 把请求摊到全部账号（避免同一时刻同时占用多个账号的额度
    ///    与 session）；从未用过的账号按配置顺序排在后面；
    /// 2. 冷却中的账号被跳过（与 workers 的 `cooldowns` Map 语义一致）；
    /// 3. 会话亲和：持有可用 session 的账号（preferredToken）直接排最前复用，
    ///    避免“一账号一模型一 session”约束下的会话重建开销；
    /// 4. 永久不可用账号（disabled）移出轮换；临时限流由冷却机制处理，
    ///    冷却到期自动回池；
    /// 5. 返回完整候选序列供请求内多账号重试（单号失败立即冷却并换下一号，
    ///    最多试完整个账号池）。
    ///
    /// 全部账号都在冷却时返回空数组——由调用方决定是否驱逐最早到期者
    /// （`soonestExpiring`）让请求继续。
    /// 新计费（2026-09 起）：`model` 传入时，余额付不起该模型一次会话的账号
    /// 会被跳过（**只过滤、不重排**，与 `disabled` 同类处理）——一次会话按
    /// Freebucks 计价后，“选中一个付不起的号”等于白建一次会话。
    /// 所有号都付不起时回退全池（让上游自己拒绝，而不是本地编造错误）。
    /// 未观测到 freebucks 的号一律视为可负担（避免误杀）。
    public mutating func orderedCandidates(preferredToken: String? = nil, model: String? = nil, now: Date = Date()) -> [String] {
        cooldowns = cooldowns.filter { $0.value > now }
        var pool = tokens.filter { !disabled.contains($0) }
        guard !pool.isEmpty else { return [] }
        if let model {
            let affordable = pool.filter { canAfford(token: $0, model: model) }
            if !affordable.isEmpty { pool = affordable }
        }

        // 最近使用优先：锁定一个账号用到失败/冷却再切换；同分（都没用过）
        // 按配置顺序，保证结果可预测且稳定（排序是严格弱序，无并列）。
        var result = pool
            .filter { cooldowns[$0] == nil }
            .sorted { lhs, rhs in
                let l = lastUsed[lhs] ?? .distantPast
                let r = lastUsed[rhs] ?? .distantPast
                if l != r { return l > r }
                return (tokens.firstIndex(of: lhs) ?? 0) < (tokens.firstIndex(of: rhs) ?? 0)
            }

        // 会话亲和：preferred 未冷却则提到最前，复用已有 session。
        if let preferredToken,
           tokens.contains(preferredToken),
           !disabled.contains(preferredToken),
           cooldowns[preferredToken] == nil,
           let index = result.firstIndex(of: preferredToken) {
            result.remove(at: index)
            result.insert(preferredToken, at: 0)
        }
        return result
    }

    /// 记录一次真实业务请求观察到的账号健康状态。网络错误 / 未知状态不记录
    /// （`deriveAccountState` 返回 nil 时保持不变），避免误杀。
    /// 记录一次观测到的 Freebucks 钱包（新计费）。未观测到不覆盖旧快照。
    public mutating func recordFreebucks(token: String, snapshot: FreebuffFreebucks?, now: Date = Date()) {
        guard tokens.contains(token), let snapshot else { return }
        freebucks[token] = snapshot
    }

    /// 最近一次观测到的钱包快照（UI/健康视图用）。
    public func freebucksSnapshot(for token: String) -> FreebuffFreebucks? {
        freebucks[token]
    }

    /// 服务端权威的“当前带高峰附加费的行”并集（来自各号观测到的
    /// `freebucks.peak.modelIds`）。本地窗口只是回退，这个优先。
    public func observedPeakRows() -> Set<String> {
        var rows: Set<String> = []
        for snapshot in freebucks.values {
            for id in snapshot.peak?.modelIds ?? [] { rows.insert(id) }
        }
        return rows
    }

    /// 该号是否付得起 `model` 一次会话（新计费）。
    /// 未观测 / 非 metered 模型 → true（不跳过，避免误杀）。
    public func canAfford(token: String, model: String) -> Bool {
        guard let snapshot = freebucks[token] else { return true }
        return snapshot.canAfford(model)
    }

    public mutating func recordObservation(token: String, status: Int, upstreamState: String? = nil, now: Date = Date()) {
        guard tokens.contains(token) else { return }
        guard let state = Self.deriveAccountState(status: status, upstreamState: upstreamState) else { return }
        health[token] = AccountHealthState(state: state, checkedAt: now)
        // 上游确认的永久性不可用（封禁/地区限制/token 失效）：直接移出轮换，
        // 并清掉冷却——冷却重试只会再次失败，还会把“所有账号都在冷却”的
        // 误报带给客户端。
        if Self.permanentlyUnusableStates.contains(state) {
            disabled.insert(token)
            cooldowns.removeValue(forKey: token)
        }
    }

    /// 账号是否已被上游确认永久不可用（banned / country_blocked / token_invalid）。
    public func isDisabled(token: String) -> Bool {
        disabled.contains(token)
    }

    /// 推断账号是否“确认不可用”。未观测 / 观测过期视同可用（回退，避免误杀）；
    /// 仅“永久不可用”类状态（banned / country_blocked / token_invalid，已由
    /// recordObservation 移入 disabled）才算不可用。
    /// `rate_limited` / `spend_limited` 等临时限流 **不** 通过健康观察排除账号——
    /// 它们已由独立的冷却机制处理，冷却到期后账号自然回退为可轮换候选项，
    /// 避免一个暂受限的账号在观察 TTL 内把其它账号挤出候选池、导致全池只剩
    /// 一个账号而没法轮询。
    public func isUsable(token: String, now: Date = Date()) -> Bool {
        !disabled.contains(token)
    }

    /// 从一次上游响应推导账号状态；无法判定时返回 nil（不记录）。
    /// 规则与原版 freebuff2api 的 `recordAccountObservation` 一致。
    public static func deriveAccountState(status: Int, upstreamState: String? = nil) -> String? {
        if let state = upstreamState,
           ["banned", "country_blocked", "rate_limited", "spend_limited", "model_locked", "ip_capped"].contains(state) {
            return state
        }
        if status == 401 { return "token_invalid" }
        if status == 403 {
            if upstreamState == "banned" { return "banned" }
            if upstreamState == "country_blocked" { return "country_blocked" }
            return "blocked"
        }
        if status == 429 { return "rate_limited" }
        // 新计费：402 = 当日 Freebucks/花费预算不足以开新会话。
        if status == 402 { return "spend_limited" }
        if status == 404 || (200..<300).contains(status) { return "ok" }
        return nil
    }

    public mutating func markCooldown(token: String, for duration: TimeInterval, now: Date = Date()) {
        guard tokens.contains(token), duration > 0, !disabled.contains(token) else { return }
        cooldowns[token] = now.addingTimeInterval(duration)
    }

    public mutating func recordUsage(token: String, now: Date = Date()) {
        guard tokens.contains(token) else { return }
        lastUsed[token] = now
        consecutiveFailures[token] = 0
    }

    public mutating func recordFailure(token: String) {
        guard tokens.contains(token) else { return }
        consecutiveFailures[token, default: 0] += 1
    }

    /// 当前账号的连续失败次数（用于 UI 展示与诊断）。
    public func failureCount(for token: String) -> Int {
        guard tokens.contains(token) else { return 0 }
        return consecutiveFailures[token] ?? 0
    }

    public mutating func removeToken(_ token: String) {
        tokens.removeAll { $0 == token }
        cooldowns.removeValue(forKey: token)
        lastUsed.removeValue(forKey: token)
        consecutiveFailures.removeValue(forKey: token)
        health.removeValue(forKey: token)
        freebucks.removeValue(forKey: token)
        disabled.remove(token)
    }

    public func retryAfter(now: Date = Date()) -> TimeInterval? {
        cooldowns.values
            .map { $0.timeIntervalSince(now) }
            .filter { $0 > 0 }
            .min()
    }

    /// 只读探测：全部账号都在冷却时，返回最早到期账号及其剩余冷却秒数。
    /// 不修改冷却状态（与 `soonestExpiring` 的破坏性驱逐区分，供调用方先判断
    /// 是否值得驱逐，避免“探一下就把冷却清掉”导致账号被提前重新使用）。
    public func soonestCooldown(now: Date = Date()) -> (token: String, remaining: TimeInterval)? {
        let remainingCooldowns = cooldowns.filter { $0.value > now }
        guard let soonest = remainingCooldowns.min(by: { $0.value < $1.value }) else { return nil }
        return (soonest.key, soonest.value.timeIntervalSince(now))
    }

    /// 全部账号都在冷却时的兜底：驱逐冷却最早到期的账号并返回它，让请求继续
    /// （若再次 429，冷却会重新接管）。与原版 freebuff2api 的 “oldest cooldown
    /// eviction” 一致，而不是在冷却期间直接失败。
    public mutating func soonestExpiring(now: Date = Date()) -> String? {
        cooldowns = cooldowns.filter { $0.value > now }
        guard let soonest = cooldowns.min(by: { $0.value < $1.value })?.key else { return nil }
        cooldowns.removeValue(forKey: soonest)
        return soonest
    }

    public func status(now: Date = Date()) -> AccountPoolStatus {
        let cooling = cooldowns.values.filter { $0 > now }.count
        return AccountPoolStatus(
            total: tokens.count,
            available: tokens.count - cooling - disabled.count,
            coolingDown: cooling,
            disabled: disabled.count
        )
    }

    /// Per-account detail rows, ordered the same as the configured tokens.
    public func details(now: Date = Date()) -> [AccountDetail] {
        tokens.map { token in
            var isCooling = false
            var coolsUntil: Date?
            if let until = cooldowns[token], until > now {
                isCooling = true
                coolsUntil = until
            }
            return AccountDetail(
                maskedID: Self.maskedID(for: token),
                isCooling: isCooling,
                coolsUntil: coolsUntil,
                consecutiveFailures: consecutiveFailures[token] ?? 0,
                lastUsed: lastUsed[token]
            )
        }
    }

    public func token(at index: Int) -> String? {
        guard tokens.indices.contains(index) else { return nil }
        return tokens[index]
    }

    public static func maskedID(for token: String) -> String {
        guard token.count > 8 else { return String(repeating: "•", count: token.count) }
        return "\(token.prefix(4))••••\(token.suffix(4))"
    }
}
