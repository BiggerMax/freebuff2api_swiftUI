import Foundation

/// A single cached upstream session, surfaced in the settings UI so each account's
/// occupied model slot and remaining time can be inspected and released manually.
public struct ActiveSessionInfo: Sendable, Identifiable, Equatable {
    public let id: String
    public let maskedToken: String
    public let model: String
    public let expiresAt: Date

    public init(id: String, maskedToken: String, model: String, expiresAt: Date) {
        self.id = id
        self.maskedToken = maskedToken
        self.model = model
        self.expiresAt = expiresAt
    }

    public var remaining: TimeInterval { expiresAt.timeIntervalSinceNow }
}

/// 上游 usage 响应解析出的 premium 额度（字段名未知时保留原始 JSON）。
public struct PremiumQuota: Sendable, Equatable {
    public let maskedToken: String
    public let statusCode: Int
    public let capturedAt: Date
    /// 解析出的 premium 剩余/已用/上限（字段名待真实响应确认）。
    public let premiumRemaining: Int?
    public let premiumUsed: Int?
    public let premiumLimit: Int?
    /// 未解析时保留原始 JSON 供 UI 展示与字段确认。
    public let rawJSON: String?

    public init(maskedToken: String, statusCode: Int, capturedAt: Date,
                premiumRemaining: Int? = nil, premiumUsed: Int? = nil,
                premiumLimit: Int? = nil, rawJSON: String? = nil) {
        self.maskedToken = maskedToken
        self.statusCode = statusCode
        self.capturedAt = capturedAt
        self.premiumRemaining = premiumRemaining
        self.premiumUsed = premiumUsed
        self.premiumLimit = premiumLimit
        self.rawJSON = rawJSON
    }
}

public actor FreebuffService {
    public let upstream: UpstreamClient
    public let server: LocalHTTPServer

    private var apiKey = "freebuff-default-key"
    var accountPool = AccountPool()
    /// Upstream sessions, keyed by account token. One account holds at most one
    /// session at a time (upstream enforces a single active model session per
    /// account; switching models releases the previous session first).
    private var sessions: [String: SessionInfo] = [:]
    /// 会话级粘性：conversationKey → 该会话当前锁定的账号（带打点时间）。让一次
    /// 客户端会话（同模型）固定复用一个账号，避免 Claude Code 这类并发客户端把
    /// 一次会话的多个请求轮询到不同账号、同时占用多个账号的 session。
    var conversationPins: [String: ConversationPin] = [:]
    static let conversationPinTTL: TimeInterval = 60 * 60
    /// 会话级串行闸：同一会话（conversationKey）的请求从选号、建/复用 session
    /// 一直串行到响应流被完整消费（SSE 输出结束 / 非流式响应收集完毕），
    /// 全程在此排队——严格全程串行，一次会话绝不会同时占用多个账号的 session。
    /// 排队超过 `conversationGateTimeout` 秒（默认 60s）会放弃串行、按普通轮换
    /// 处理并照常更新会话 pin，避免卡死的上游响应流把整个会话的后续请求拖死。
    var conversationGates: [String: ConversationGate] = [:]
    /// 同会话请求在会话闸上排队的最长等待时间（秒）。超时后放弃串行，降级为
    /// 普通轮换（粘性 pin + 同模型 session 复用仍会让请求尽量落在同一账号）。
    var conversationGateTimeout: TimeInterval
    /// 「避开高峰贵窗口」（省 Freebucks）。
    ///
    /// **核心默认关闭**：策略默认值属于产品设置层——App 由 `AppModel.avoidPeakModels`
    /// （UserDefaults 默认 true）在启动时下发，Node 代理由 env `AVOID_PEAK_MODELS`
    /// （默认开）决定。核心保持关闭，直接构造 service 的调用方（测试、嵌入式用法）
    /// 行为与旧版完全一致，不会因为“跑测试时刚好在窗口内”而改变降级链。
    private var avoidPeakModels = false

    /// 时间源（默认真实时钟）：高峰窗口判定要能被测试固定在某个瞬间，
    /// 否则整套测试的结果会随运行时刻漂移。
    private var nowProvider: @Sendable () -> Date = { Date() }

    public func setAvoidPeakModels(_ enabled: Bool) {
        avoidPeakModels = enabled
    }

    /// 注入时间源（测试/UI 预览用）。
    public func setNowProvider(_ provider: @escaping @Sendable () -> Date) {
        nowProvider = provider
    }

    /// 供 UI/健康视图同步读取的高峰状态快照。
    public func peakStatusSnapshot() -> PeakStatus { peakStatus }

    /// 当前高峰状态：本地窗口 + 服务端权威 peak 名单 + 开关。
    var peakStatus: PeakStatus {
        PeakStatus(
            avoidPeakEnabled: avoidPeakModels,
            at: nowProvider(),
            observedPeakRows: accountPool.observedPeakRows()
        )
    }

    /// 单账号当日请求预算（0 = 不限）。超过上限的账号本轮轮换直接跳过，
    /// 控制每个账号的日请求量、摊薄风控特征（默认 1000 次/日）。
    private let accountDailyRequestCap: Int
    /// 全部账号都在冷却时允许“驱逐最早到期者立即重试”的宽限窗口（秒）。
    /// 只有最早冷却剩余 ≤ 此值时才会驱逐重试，否则把 retryAfter 交还客户端退避，
    /// 避免 403/429 风暴每几秒就打一遍同一批账号、放大 IP/账号级风控特征。
    private static let cooldownEvictionGrace: TimeInterval = 15
    /// 全局上游并发闸：限制同时在途的上游请求链数量。单连接 + HTTP/2 仍会
    /// 多路复用并发流，显式信号量把多会话/多账号的并发突发压到上限以内。
    private let upstreamGate: UpstreamGate
    /// 全局上游并发上限（默认 2，可配 1–4；1 = 全局串行，免费档最稳）。
    public func setMaxUpstreamConcurrency(_ value: Int) async {
        await upstreamGate.setLimit(value)
    }

    public func upstreamConcurrencyLimit() async -> Int {
        await upstreamGate.currentLimit()
    }

    /// 请求未指定思考档位时的全局默认值（nil = 跟随上游）。
    /// 注入时按各模型可用档位过滤：模型 ladder 里没有该档就不注，
    /// 无档位模型（如 MiniMax）永远不受影响。
    public var defaultReasoningEffort: String?

    public func setDefaultReasoningEffort(_ value: String?) {
        if let v = value?.trimmingCharacters(in: .whitespacesAndNewlines),
           !v.isEmpty, Self.reasoningEffortRank.contains(v) {
            defaultReasoningEffort = v
        } else {
            defaultReasoningEffort = nil
        }
    }

    /// 默认档对指定模型是否可注（ladder 包含才注）。
    static func defaultReasoningEffortForModel(_ model: String, default defaultEffort: String?) -> String? {
        guard let d = defaultEffort?.trimmingCharacters(in: .whitespacesAndNewlines),
              !d.isEmpty,
              let allowed = ModelCatalog.reasoningEfforts[model], !allowed.isEmpty,
              allowed.contains(d)
        else { return nil }
        return d
    }
    /// run 链缓存（对齐 workers runCache，TTL 10 分钟）。
    private var runCache: [String: CachedRun] = [:]
    /// workers：实测 run_id 可跨请求复用（上游只校验存在性），10 分钟缓存省两次上游调用。
    private static let runCacheTTL: TimeInterval = 10 * 60
    private var publicMode = false
    private let rateLimiter = RateLimiter()
    private let tunnelUsage: TunnelUsageTracker
    private let accountUsage: AccountUsageTracker
    private static let sessionReaperInterval: TimeInterval = 60
    // NOTE：reaper 只回收“已过期”（expiresAt <= now）的 session，绝不按 idle 时长
    // 主动删除。原因：上游按 session 创建次数计费（premium 池每天仅 4 次），一次
    // idle 删除 = 下一次请求强制重建 = 白烧一次额度；而占着 slot 不额外花钱，
    // 且切模型时 ensureSession 已显式 DELETE 旧 session。之前的 10 分钟 idle 回收
    // 会让低频使用的 premium 账号额度消耗翻倍。
    private var sessionReaperTask: Task<Void, Never>?

    private struct SessionInfo: Sendable {
        let token: String
        let instanceID: String
        let model: String
        let expiresAt: Date
        let lastUsedAt: Date
    }

    /// 全局在途并发闸（信号量）：limit 个并发位，超出的调用方排队等待；
    /// 请求链（session 建/复用 → run → SSE 流）全程持有一个位，流的消费/失败
    /// 终止后才释放。`limit <= 1` 时退化为全局串行。可经
    /// `setMaxUpstreamConcurrency` 在运行时调整（免费档建议 1–2）。
    private actor UpstreamGate {
        private var limit: Int
        private var active = 0
        private var waiters: [CheckedContinuation<Void, Never>] = []

        init(limit: Int) {
            self.limit = Self.clamped(limit)
        }

        static func clamped(_ value: Int) -> Int {
            min(max(value, 1), 4)
        }

        func setLimit(_ value: Int) {
            limit = Self.clamped(value)
        }

        func currentLimit() -> Int { limit }

        func acquire() async {
            if active < limit {
                active += 1
                return
            }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            if let next = waiters.first {
                waiters.removeFirst()
                next.resume()
            } else {
                active -= 1
            }
        }
    }

    private struct RunInfo: Sendable {
        let runID: String
        let childRunID: String?
        let token: String
    }

    private struct ChatContext: Sendable {
        let token: String
        let model: String
        let instanceID: String
        let runID: String
    }

    public init(
        server: LocalHTTPServer = LocalHTTPServer(),
        upstreamBaseURL: URL = URL(string: "https://www.codebuff.com")!,
        tunnelUsage: TunnelUsageTracker = TunnelUsageTracker(),
        accountUsage: AccountUsageTracker = AccountUsageTracker(),
        conversationGateTimeout: TimeInterval = 60,
        accountDailyRequestCap: Int = 1000,
        // 全局在途上限保持 2（不要降到 1）：一条被卡死的上游响应流会一直占着
        // 槽位，会话闸超时降级与其它会话的请求必须各有槽位才能继续进展，否则
        // 全局串行会被单个卡死流拖死（客户端超时→重试→上游压力更大）。
        // 同会话的串行仍由会话闸 + 粘性 pin 保证（绝不同时占用多账号）；
        // 跨会话并发经 LRU/粘性落在不同账号，各自复用自己的单 session。
        maxUpstreamConcurrency: Int = 2
    ) {
        self.upstream = UpstreamClient(baseURL: upstreamBaseURL)
        self.server = server
        self.tunnelUsage = tunnelUsage
        self.accountUsage = accountUsage
        self.conversationGateTimeout = conversationGateTimeout
        self.accountDailyRequestCap = max(0, accountDailyRequestCap)
        self.upstreamGate = UpstreamGate(limit: maxUpstreamConcurrency)
    }

    /// Installs the request bridge after actor initialization, avoiding a strong UI/server cycle.
    nonisolated public func installHTTPHandler() {
        server.requestHandler = { [weak self] request in
            guard let self else {
                return .text(status: 503, body: "{\"error\":\"service_unavailable\"}")
            }
            return await self.handle(request)
        }
    }

    public func configure(apiKey: String, tokens: [String]) {
        self.apiKey = apiKey.isEmpty ? "freebuff-default-key" : apiKey
        self.accountPool.configure(tokens: tokens)
    }

    public func startLocalServer() {
        server.start()
        startSessionReaper()
    }

    public func stopLocalServer() {
        sessionReaperTask?.cancel()
        sessionReaperTask = nil
        server.stop()
    }

    /// Runs a background loop that periodically drops expired upstream sessions
    /// from the local cache (and best-effort DELETEs them upstream), so stale
    /// cache entries never resurrect a dead instance id into a 428->recreate
    /// loop. Live sessions are never touched, however idle.
    private func startSessionReaper() {
        guard sessionReaperTask == nil else { return }
        sessionReaperTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.sessionReaperInterval))
                guard let self else { return }
                await self.reapIdleSessions()
            }
        }
    }

    /// Deletes upstream sessions whose upstream expiry has passed and drops the
    /// local cache entry. Expiry-only: never deletes a live session for being
    /// idle (that would force a quota-burning recreate on the next request).
    /// Best-effort: a failed DELETE is ignored, but the local cache entry is
    /// still removed.
    func reapIdleSessions(now: Date = Date()) async {
        let staleKeys = sessions.keys.filter { key in
            guard let session = sessions[key] else { return false }
            return session.expiresAt <= now
        }
        for key in staleKeys {
            guard let session = sessions[key] else { continue }
            sessions.removeValue(forKey: key)
            _ = try? await upstream.request(
                path: "/api/v1/freebuff/session",
                method: "DELETE",
                token: session.token,
                headers: ["x-freebuff-instance-id": session.instanceID]
            )
        }
    }

    /// Best-effort release of every cached upstream session. Called when the app
    /// exits so sessions from the account pool are not left occupying the
    /// account's single session slot after quitting.
    public func releaseAllSessions() async {
        let entries = sessions
        sessions.removeAll(keepingCapacity: false)
        for session in entries.values {
            _ = try? await upstream.request(
                path: "/api/v1/freebuff/session",
                method: "DELETE",
                token: session.token,
                headers: ["x-freebuff-instance-id": session.instanceID]
            )
        }
    }

    public func accountPoolStatus() -> AccountPoolStatus {
        accountPool.status()
    }

    /// Enables public-facing enforcement (per-client rate limiting).
    /// Only turn this on while a tunnel is active.
    public func setPublicMode(_ enabled: Bool) {
        publicMode = enabled
    }

    public func accountDetails() -> [AccountDetail] {
        accountPool.details()
    }

    /// Snapshot of the sessions currently held in the account pool, for display
    /// in the settings UI (account, model and remaining time per session).
    public func activeSessions() -> [ActiveSessionInfo] {
        sessions.values.map { session in
            ActiveSessionInfo(
                id: session.instanceID,
                maskedToken: AccountPool.maskedID(for: session.token),
                model: session.model,
                expiresAt: session.expiresAt
            )
        }.sorted { $0.maskedToken < $1.maskedToken }
    }

    /// Releases the account's single cached session (upstream DELETE + local
    /// cache removal). One account holds at most one session, so no model is
    /// needed to identify it. No-op when nothing is cached.
    public func releaseSession(token: String) async {
        guard let session = sessions.removeValue(forKey: token) else { return }
        _ = try? await upstream.request(
            path: "/api/v1/freebuff/session",
            method: "DELETE",
            token: session.token,
            headers: ["x-freebuff-instance-id": session.instanceID]
        )
    }

    public func tunnelUsageSnapshot() async -> TunnelUsageSnapshot {
        await tunnelUsage.snapshot()
    }

    /// 从官方 freebuff 镜像拉取并合并动态模型目录（含实际模型名称），
    /// 供 UI、/v1/models 与请求回退使用。失败抛错由调用方记录退避；
    /// 目录缓存保留旧值，服务仍可继续使用内置基线。
    public func refreshModelCatalog() async throws -> [ModelDescriptor] {
        let fetched = try await ModelCatalogFetcher.fetch()
        ModelCatalog.applyRemote(fetched)
        return ModelCatalog.local
    }

    /// Today's per-account usage ledger merged with each account's current
    /// session and cooling state, ordered like the configured tokens.
    public func accountUsageSnapshot() async -> [AccountUsageEntry] {
        let usage = await accountUsage.snapshot()
        let details = accountPool.details()
        return accountPool.allTokens.map { token in
            let masked = AccountPool.maskedID(for: token)
            let counters = usage[AccountUsageTracker.storageKey(for: token)] ?? .zero
            // Sessions are cached per (token-prefix, model); surface the most
            // recently used one for this account.
            let session = sessions.values
                .filter { $0.token == token }
                .max { $0.lastUsedAt < $1.lastUsedAt }
            let detail = details.first { $0.maskedID == masked }
            // 新计费：钱包快照（未观测为 nil）。单价表取当前生效单价（含高峰附加费）。
            let freebucks = accountPool.freebucksSnapshot(for: token)
            var prices: [String: Double] = [:]
            if let freebucks {
                for (model, base) in freebucks.prices {
                    prices[model] = freebucks.price(for: model) ?? base
                }
            }
            return AccountUsageEntry(
                maskedToken: masked,
                requestCount: counters.requestCount,
                bytesIn: counters.bytesIn,
                bytesOut: counters.bytesOut,
                model: session?.model,
                expiresAt: session?.expiresAt,
                isCooling: detail?.isCooling ?? false,
                coolsUntil: detail?.coolsUntil,
                lastUsedAt: detail?.lastUsed,
                freebucksBalance: freebucks?.balance,
                freebucksDailyRemaining: freebucks?.daily?.remaining,
                planId: freebucks?.planId,
                freebucksPrices: prices,
                freebucksQuotaExempt: freebucks?.quotaExempt ?? false
            )
        }
    }

    private func handle(_ request: LocalHTTPRequest) async -> LocalHTTPResponse {
        let shouldTrack = publicMode && request.method != "OPTIONS"
        if shouldTrack {
            await tunnelUsage.recordRequest(bytesIn: Int64(request.body.count))
        }

        let response = await route(request)
        let logged = shouldTrack ? trackedResponse(response) : response
        // One line per request so misbehaving clients (LobeChat, pi,
        // cc-router, …) can be diagnosed from the unified log channel. GUI 启动时
        // stdout 指向 /dev/null，终端启动则刷屏；统一走落盘日志与冷却/降级记录一致。
        Self.appendDiagnosticLog("\(request.method) \(request.path) -> \(logged.status)")
        return logged
    }

    private func route(_ request: LocalHTTPRequest) async -> LocalHTTPResponse {
        if request.method == "OPTIONS" {
            return .data(status: 204, body: Data())
        }
        if publicMode, request.method == "GET", request.path == "/healthz" {
            return .text(status: 200, body: healthJSON())
        }
        if publicMode, request.method != "OPTIONS", request.path != "/healthz" {
            // 公网请求必须携带有效的本地 API Key（Authorization: Bearer 或
            // x-api-key），否则 401。隧道 URL 会被复制/扫码分享，仅靠开启时的
            // 强度门禁拦不住拿到地址的人；不校验等于把账号额度免费送给全网。
            guard authorized(request) else {
                if isAnthropicPath(request.path) {
                    return anthropicError(status: 401, type: "authentication_error", message: "Invalid API key")
                }
                return .text(status: 401, body: "{\"error\":{\"message\":\"Invalid API key\",\"type\":\"invalid_request_error\"}}")
            }
            let clientIP = Self.clientIP(from: request)
            // 回环直连且无转发头的才是本地客户端（本机 Claude Code/pi 等），不参与
            // 公网限流；经 cloudflared 隧道来的请求对端也是 127.0.0.1，但自带
            // CF-Connecting-IP/X-Forwarded-For，仍按真实来源 IP 限流。
            let isDirectLoopback = LocalHTTPServer.isLoopbackAddress(request.peerAddress)
                && request.header("cf-connecting-ip") == nil
                && request.header("x-forwarded-for") == nil
            if !isDirectLoopback {
                guard await rateLimiter.allow(clientIP) else {
                    if isAnthropicPath(request.path) {
                        return anthropicError(status: 429, type: "rate_limit_error", message: "Too many requests, please slow down")
                    }
                    return .text(status: 429, body: "{\"error\":{\"message\":\"Rate limit exceeded\",\"type\":\"rate_limit_error\"}}")
                }
            }
        }
        if request.method == "GET", request.path == "/healthz" {
            return .text(status: 200, body: healthJSON())
        }

        // The local listener is bound to 127.0.0.1 and intentionally does not
        // require an API key. This supports clients such as Reasonix that send
        // discovery and completion requests without Authorization headers.
        // Public exposure is key-enforced + rate-limited above (publicMode), so
        // unauthenticated requests only reach this point on loopback; do not
        // bind this server to a LAN address.
        // Clients may be configured with either the origin URL or an origin
        // ending in `/v1`. Normalize both forms so `/v1/v1/...` still reaches
        // the OpenAI-compatible handlers (Reasonix appends `/v1` itself).
        let path = Self.normalizedAPIPath(request.path)
        if request.method == "GET", path == "/models" {
            return .text(status: 200, body: modelsJSON())
        }
        if request.method == "POST", path == "/chat/completions" {
            return await handleChatCompletions(request)
        }
        if request.method == "POST", path == "/responses" {
            return await handleResponses(request)
        }
        if request.method == "POST", path == "/messages/count_tokens" {
            return handleAnthropicCountTokens(request)
        }
        if request.method == "POST", path == "/messages" {
            return await handleAnthropicMessages(request)
        }
        return .text(status: 404, body: "{\"error\":{\"message\":\"Not found\",\"type\":\"not_found\"}}")
    }

    private func trackedResponse(_ response: LocalHTTPResponse) -> LocalHTTPResponse {
        let tracker = tunnelUsage
        let body = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                do {
                    for try await chunk in response.body {
                        await tracker.recordResponse(bytesOut: Int64(chunk.count))
                        continuation.yield(chunk)
                    }
                    await tracker.flush()
                    continuation.finish()
                } catch {
                    // 流被取消/中断时也把已累计的流量落盘。
                    await tracker.flush()
                    continuation.finish(throwing: error)
                }
            }
            // 客户端停止消费（断开/提前 break）时取消拉取任务，避免后台继续读上游。
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
        return LocalHTTPResponse(status: response.status, headers: response.headers, body: body)
    }

    /// 校验本地 API Key（Authorization: Bearer 或 x-api-key）。只在公网模式下
    /// 被 route() 调用；回环流量免鉴权（同一台机器的用户即可信主体）。
    private func authorized(_ request: LocalHTTPRequest) -> Bool {
        let expected = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if expected.isEmpty { return false }
        if let authorization = request.header("authorization"), authorization.hasPrefix("Bearer ") {
            return String(authorization.dropFirst(7)) == expected
        }
        return request.header("x-api-key") == expected
    }

    private func healthJSON() -> String {
        let status = accountPool.status()
        let accountState = status.total == 0 ? "not_configured" : (status.available > 0 ? "configured" : "cooling_down")
        return "{\"status\":\"ok\",\"version\":\"\(AppInfo.version)\",\"accounts\":\(status.total),\"available_accounts\":\(status.available),\"cooling_down_accounts\":\(status.coolingDown),\"account_state\":\"\(accountState)\",\"billing\":\(billingJSON()),\"peak\":\(peakJSON())}"
    }

    /// 高峰状态（诊断用：确认“避开高峰”策略是否在生效）。
    private func peakJSON() -> String {
        let status = peakStatus
        let ends = status.endsAt.map { "\"\(ISO8601DateFormatter().string(from: $0))\"" } ?? "null"
        let rows = status.observedPeakRows.map { "\"\(Self.escapeJSON($0))\"" }.joined(separator: ",")
        return "{\"avoid_peak_enabled\":\(status.avoidPeakEnabled),\"active\":\(status.active),\"window_utc\":\"00:00-10:00\",\"ends_at\":\(ends),\"observed_peak_rows\":[\(rows)],\"default_model\":\"\(Self.escapeJSON(ModelCatalog.effectiveDefaultModel(peak: status)))\"}"
    }

    /// 新计费（Freebucks）摘要：模式 + 观测到的会话单价（含高峰附加费）。
    /// `legacy_rate_limits_by_model` = 尚无账号观测到 freebucks（旧服务端/未进入
    /// rollout），此时选号与额度判定完全走旧逻辑。
    private func billingJSON() -> String {
        var source = "legacy_rate_limits_by_model"
        var prices: [String: Double] = [:]
        var peak: FreebuffFreebucks.Peak?
        for token in accountPool.allTokens {
            guard let snapshot = accountPool.freebucksSnapshot(for: token) else { continue }
            source = "freebucks"
            for (model, price) in snapshot.prices {
                let effective = snapshot.price(for: model) ?? price
                if let existing = prices[model] { prices[model] = min(existing, effective) }
                else { prices[model] = effective }
            }
            if peak == nil { peak = snapshot.peak }
        }
        let pricesJSON = prices.keys.sorted().map { model in
            "\"\(Self.escapeJSON(model))\":\(prices[model] ?? 0)"
        }.joined(separator: ",")
        var peakJSON = "null"
        if let peak {
            let ids = peak.modelIds.map { "\"\(Self.escapeJSON($0))\"" }.joined(separator: ",")
            peakJSON = "{\"model_ids\":[\(ids)],\"surcharge\":\(peak.surcharge)}"
        }
        return "{\"source\":\"\(source)\",\"unit\":\"freebucks_per_session\",\"prices\":{\(pricesJSON)},\"peak\":\(peakJSON)}"
    }

    private func modelsJSON() -> String {
        ModelCatalog.modelsListJSON()
    }

    private static func normalizedAPIPath(_ path: String) -> String {
        var normalized = path
        while normalized.hasPrefix("/v1/") {
            normalized.removeFirst(3)
        }
        if normalized == "/v1" { return "/" }
        return normalized
    }

    /// 模型可用性校验（对齐 workers resolveModelConfig + PAUSED_MODELS）：
    /// 暂停模型与未知模型一律显式拒绝，不静默回退到其它模型/agent。
    private func isModelAvailable(_ model: String) -> Bool {
        !ModelCatalog.isPaused(model) && ModelCatalog.local.contains { $0.id == model }
    }

    /// workers 形状的“模型不可用”错误：400 unsupported_model。
    private func unsupportedModelResponse(_ model: String) -> LocalHTTPResponse {
        .text(status: 400, body: "{\"error\":{\"message\":\"Model not available: \(Self.escapeJSON(model))\",\"type\":\"unsupported_model\"}}")
    }

    private func handleChatCompletions(_ request: LocalHTTPRequest) async -> LocalHTTPResponse {
        guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
            return .text(status: 400, body: "{\"error\":{\"message\":\"Invalid JSON\",\"type\":\"parse_error\"}}")
        }
        let model = json["model"] as? String ?? ModelCatalog.effectiveDefaultModel(peak: peakStatus)
        guard isModelAvailable(model) else { return unsupportedModelResponse(model) }
        let messages = json["messages"] as? [[String: Any]] ?? []
        do {
            let stream = try await makeChatStream(messages: messages, model: model, parameters: json, requestBodyBytes: Int64(request.body.count))
            if json["stream"] as? Bool == true {
                return LocalHTTPResponse(
                    status: 200,
                    headers: [
                        "Content-Type": "text/event-stream; charset=utf-8",
                        "Cache-Control": "no-cache",
                        "Connection": "close",
                        "Access-Control-Allow-Origin": "*",
                    ],
                    body: stream
                )
            }
            let completed = try await collectAssistant(from: stream)
            var message: [String: Any] = ["role": "assistant", "content": completed.text]
            if !completed.toolCalls.isEmpty { message["tool_calls"] = openAIToolCalls(completed.toolCalls) }
            let completionTokens = max(1, completed.text.split { $0 == " " || $0 == "\n" }.count)
            let response: [String: Any] = [
                "id": "chatcmpl-\(UUID().uuidString)",
                "object": "chat.completion",
                "created": Int(Date().timeIntervalSince1970),
                "model": model,
                "choices": [[
                    "index": 0,
                    "message": message,
                    "finish_reason": completed.toolCalls.isEmpty ? "stop" : "tool_calls",
                ]],
                "usage": [
                    "prompt_tokens": 0,
                    "completion_tokens": completionTokens,
                    "total_tokens": completionTokens,
                ],
            ]
            return try jsonResponse(response)
        } catch let error as ServiceError {
            let status: Int
            let type: String
            switch error {
            case .allAccountsCooling: status = 429; type = "rate_limit_error"
            case .missingToken:
                // 对齐 workers：未配置账号属于服务配置问题，503 config_error。
                return .text(status: 503, body: "{\"error\":{\"message\":\"缺少 FREEBUFF_TOKEN 环境变量\",\"type\":\"config_error\"}}")
            case .unsupportedModelCombo, .noUsableAccounts: status = 400; type = "unsupported_model"
            default: status = 502; type = "upstream_error"
            }
            return .text(status: status, body: "{\"error\":{\"message\":\"\(Self.escapeJSON(Self.clientMessage(for: error)))\",\"type\":\"\(type)\"}}")
        } catch {
            return .text(status: 502, body: "{\"error\":{\"message\":\"\(Self.escapeJSON(Self.clientMessage(for: error)))\",\"type\":\"upstream_error\"}}")
        }
    }

    private func handleResponses(_ request: LocalHTTPRequest) async -> LocalHTTPResponse {
        guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
            return .text(status: 400, body: "{\"error\":{\"message\":\"Invalid JSON\",\"type\":\"parse_error\"}}")
        }
        let model = json["model"] as? String ?? ModelCatalog.effectiveDefaultModel(peak: peakStatus)
        guard isModelAvailable(model) else { return unsupportedModelResponse(model) }
        let messages = responseMessages(from: json)
        let chatParameters = responsesToChatParameters(json)
        do {
            let stream = try await makeChatStream(messages: messages, model: model, parameters: chatParameters, requestBodyBytes: Int64(request.body.count))
            if json["stream"] as? Bool == true {
                return LocalHTTPResponse(
                    status: 200,
                    headers: [
                        "Content-Type": "text/event-stream; charset=utf-8",
                        "Cache-Control": "no-cache",
                        "Connection": "close",
                        "Access-Control-Allow-Origin": "*",
                    ],
                    body: makeResponsesStream(from: stream, model: model)
                )
            }
            let completed = try await collectAssistant(from: stream)
            return try jsonResponse(responseObject(model: model, text: completed.text, toolCalls: completed.toolCalls))
        } catch {
            return .text(status: 502, body: "{\"error\":{\"message\":\"\(Self.escapeJSON(Self.clientMessage(for: error)))\",\"type\":\"upstream_error\"}}")
        }
    }

    private func handleAnthropicCountTokens(_ request: LocalHTTPRequest) -> LocalHTTPResponse {
        guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
            return anthropicError(status: 400, type: "invalid_request_error", message: "Invalid JSON body")
        }
        let messages = anthropicMessages(from: json)
        let system = contentText(json["system"])
        let totalCharacters = messages.reduce(system.count) { partial, message in
            partial + contentText(message["content"]).count
        }
        let estimatedTokens = max(1, (totalCharacters + 3) / 4)
        return .text(status: 200, body: "{\"input_tokens\":\(estimatedTokens)}")
    }

    private func handleAnthropicMessages(_ request: LocalHTTPRequest) async -> LocalHTTPResponse {
        guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
            return anthropicError(status: 400, type: "invalid_request_error", message: "Invalid JSON body")
        }
        let requestedModel = json["model"] as? String ?? ModelCatalog.effectiveDefaultModel(peak: peakStatus)
        // Anthropic-compatible clients usually send Claude model names. The
        // upstream only accepts Freebuff model IDs, so resolve aliases before
        // creating the session and building the upstream payload. 未知模型显式
        // 拒绝——绝不静默跑默认模型（用户请求 A 实际跑 B 是静默数据丢失）。
        guard let model = anthropicModelID(for: requestedModel) else {
            return unsupportedModelResponse(requestedModel)
        }
        // 模型可用性校验与 OpenAI 路径一致（对齐 workers：暂停/未知显式拒绝）。
        guard isModelAvailable(model) else { return unsupportedModelResponse(model) }
        // 视觉/媒体内容块上游不支持：静默丢弃会让模型"看不到"客户端已发送的
        // 内容，显式 400 而不是假装成功。
        if Self.anthropicHasUnsupportedContent(json) {
            return anthropicError(status: 400, type: "invalid_request_error", message: "Unsupported content block: vision/media content is not supported by this bridge")
        }
        let messages = anthropicMessages(from: json)
        let system = contentText(json["system"])
        var openAIMessages: [[String: Any]] = []
        if !system.isEmpty { openAIMessages.append(["role": "system", "content": system]) }
        openAIMessages.append(contentsOf: messages)
        var parameters = json
        if let tools = json["tools"] { parameters["tools"] = openAITools(from: tools) }
        if let toolChoice = json["tool_choice"] { parameters["tool_choice"] = openAIToolChoice(from: toolChoice) }

        do {
            let stream = try await makeChatStream(messages: openAIMessages, model: model, parameters: parameters, requestBodyBytes: Int64(request.body.count))
            if json["stream"] as? Bool == true {
                return LocalHTTPResponse(
                    status: 200,
                    headers: [
                        "Content-Type": "text/event-stream; charset=utf-8",
                        "Cache-Control": "no-cache",
                        "Connection": "close",
                        "Access-Control-Allow-Origin": "*",
                    ],
                    body: makeAnthropicStream(from: stream, model: model)
                )
            }
            let completed = try await collectAssistant(from: stream)
            return try jsonResponse(anthropicResponse(model: model, text: completed.text, toolCalls: completed.toolCalls))
        } catch {
            return anthropicError(status: 502, type: "api_error", message: Self.clientMessage(for: error))
        }
    }

    private func responseMessages(from json: [String: Any]) -> [[String: Any]] {
        var messages: [[String: Any]] = []
        if let instructions = json["instructions"] as? String, !instructions.isEmpty {
            messages.append(["role": "system", "content": instructions])
        }
        if let input = json["input"] as? String {
            messages.append(["role": "user", "content": input])
        } else if let input = json["input"] as? [[String: Any]] {
            for item in input {
                let role = item["role"] as? String ?? "user"
                let content = contentText(item["content"])
                if !content.isEmpty { messages.append(["role": role, "content": content]) }
            }
        }
        return messages
    }

    /// Anthropic 内容块类型白名单：text/input_text/tool_use/tool_result 会被转换，
    /// thinking/redacted_thinking 是 SDK 回传的思考块（安全忽略）；其余类型
    /// （image/document/video/audio 等）上游不支持，显式 400 而不是静默丢弃。
    private static let anthropicSupportedBlockTypes: Set<String> = [
        "text", "input_text", "tool_use", "tool_result", "thinking", "redacted_thinking",
    ]

    /// 请求 messages 中是否包含上游不支持的内容块类型。
    static func anthropicHasUnsupportedContent(_ json: [String: Any]) -> Bool {
        guard let rawMessages = json["messages"] as? [[String: Any]] else { return false }
        for message in rawMessages {
            guard let blocks = message["content"] as? [[String: Any]] else { continue }
            for block in blocks {
                if let type = block["type"] as? String, !anthropicSupportedBlockTypes.contains(type) {
                    return true
                }
            }
        }
        return false
    }

    private func anthropicMessages(from json: [String: Any]) -> [[String: Any]] {
        guard let rawMessages = json["messages"] as? [[String: Any]] else { return [] }
        var result: [[String: Any]] = []
        for message in rawMessages {
            let role = message["role"] as? String ?? "user"
            guard let blocks = message["content"] as? [[String: Any]] else {
                let content = contentText(message["content"])
                if !content.isEmpty { result.append(["role": role, "content": content]) }
                continue
            }

            var textParts: [String] = []
            var toolCalls: [[String: Any]] = []
            var toolResults: [[String: Any]] = []
            for block in blocks {
                switch block["type"] as? String {
                case "text", "input_text":
                    if let text = block["text"] as? String { textParts.append(text) }
                case "tool_use":
                    guard let id = block["id"] as? String, let name = block["name"] as? String else { continue }
                    let input = block["input"] as? [String: Any] ?? [:]
                    let arguments = (try? JSONSerialization.data(withJSONObject: input)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                    toolCalls.append([
                        "id": id,
                        "type": "function",
                        "function": ["name": name, "arguments": arguments],
                    ])
                case "tool_result":
                    guard let toolCallID = block["tool_use_id"] as? String else { continue }
                    toolResults.append([
                        "role": "tool",
                        "tool_call_id": toolCallID,
                        "content": contentText(block["content"]),
                    ])
                default:
                    if let text = block["text"] as? String { textParts.append(text) }
                }
            }

            // 消息包装规则（上游 OpenAI 兼容层对 content 有严格校验，实测如下）：
            // - 有文本 → content 用文本；
            // - assistant 有 tool_calls 无文本 → content 置 null（OpenAI 标准形态，上游接受）；
            // - assistant 仅有 thinking 等忽略块 → content 置空串 ""（null 会被上游整体
            //   拒绝：“Invalid assistant message: content or tool_calls must be set”），
            //   同时维持 role 序列（assistant → user）不被破坏；
            // - user 仅有 tool_result → 不生成包装消息（null content 会被上游拒绝：
            //   “content should be a string or a list”），工具结果由下方独立的
            //   role=tool 消息承载。
            let needsWrapper = !textParts.isEmpty || !toolCalls.isEmpty || (role == "assistant" && !blocks.isEmpty)
            if needsWrapper {
                var wrapped: [String: Any] = ["role": role]
                if !textParts.isEmpty {
                    wrapped["content"] = textParts.joined(separator: "\n")
                } else if !toolCalls.isEmpty {
                    wrapped["content"] = NSNull()
                } else {
                    wrapped["content"] = ""
                }
                if !toolCalls.isEmpty { wrapped["tool_calls"] = toolCalls }
                result.append(wrapped)
            }
            if !toolResults.isEmpty { result.append(contentsOf: toolResults) }
        }
        return result
    }

    private func openAITools(from value: Any) -> [[String: Any]] {
        guard let tools = value as? [[String: Any]] else { return [] }
        return tools.compactMap { tool in
            guard let name = tool["name"] as? String else { return nil }
            var function: [String: Any] = ["name": name]
            if let description = tool["description"] as? String { function["description"] = description }
            function["parameters"] = tool["input_schema"] as? [String: Any] ?? ["type": "object"]
            return ["type": "function", "function": function]
        }
    }

    private func openAIToolChoice(from value: Any) -> Any {
        if let choice = value as? String {
            return choice == "any" ? "required" : choice
        }
        if let choice = value as? [String: Any], let name = choice["name"] as? String {
            return ["type": "function", "function": ["name": name]]
        }
        return "auto"
    }

    /// 解析 Anthropic 模型名 → Freebuff 模型 ID。精确匹配或"xxx/claude 名"后缀
    /// 匹配；未知模型返回 nil，由调用方显式 400（绝不静默映射到默认模型）。
    private func anthropicModelID(for requestedModel: String) -> String? {
        let trimmed = requestedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = ModelCatalog.local.first(where: { $0.id == trimmed }) {
            return exact.id
        }
        let shortName = trimmed
            .replacingOccurrences(of: "anthropic/", with: "", options: [.caseInsensitive])
            .lowercased()
        if let suffixMatch = ModelCatalog.local.first(where: {
            $0.id.lowercased().hasSuffix("/\(shortName)")
        }) {
            return suffixMatch.id
        }
        return nil
    }

    func contentText(_ value: Any?) -> String {
        if let text = value as? String { return text }
        if let blocks = value as? [[String: Any]] {
            return blocks.compactMap { block in
                if let text = block["text"] as? String { return text }
                if let content = block["content"] { return contentText(content) }
                return nil
            }.joined(separator: "\n")
        }
        return ""
    }

    private func responseObject(model: String, text: String, id: String? = nil, toolCalls: [AssistantToolCall] = []) -> [String: Any] {
        let responseID = id ?? "resp_\(UUID().uuidString)"
        var output: [[String: Any]] = [[
            "id": "msg_\(UUID().uuidString)",
            "type": "message",
            "role": "assistant",
            "content": [["type": "output_text", "text": text, "annotations": []]],
        ]]
        // 非流式与流式行为对齐：上游返回工具调用时输出 function_call 条目。
        for call in toolCalls {
            output.append([
                "id": "fc_\(UUID().uuidString)",
                "type": "function_call",
                "status": "completed",
                "name": call.name,
                "arguments": call.arguments,
                "call_id": call.id.isEmpty ? "call_\(call.index)" : call.id,
            ])
        }
        let outputTokens = max(1, (text.count / 4) + toolCalls.count)
        return [
            "id": responseID,
            "object": "response",
            "status": "completed",
            "created_at": Int(Date().timeIntervalSince1970),
            "model": model,
            "output": output,
            "output_text": text,
            "usage": ["input_tokens": 0, "output_tokens": outputTokens, "total_tokens": outputTokens],
        ]
    }

    private func anthropicResponse(model: String, text: String, toolCalls: [AssistantToolCall]) -> [String: Any] {
        var content: [[String: Any]] = []
        if !text.isEmpty { content.append(["type": "text", "text": text]) }
        for call in toolCalls {
            let input = (try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8))) as? [String: Any] ?? [:]
            content.append(["type": "tool_use", "id": call.id, "name": call.name, "input": input])
        }
        return [
            "id": "msg_\(UUID().uuidString)",
            "type": "message",
            "role": "assistant",
            "model": model,
            "content": content,
            "stop_reason": toolCalls.isEmpty ? "end_turn" : "tool_use",
            "stop_sequence": NSNull(),
            "usage": ["input_tokens": 0, "output_tokens": max(1, (text.count / 4) + toolCalls.count)],
        ]
    }

    private static func clientIP(from request: LocalHTTPRequest) -> String {
        if let ip = request.header("cf-connecting-ip"), !ip.isEmpty { return ip }
        if let forwarded = request.header("x-forwarded-for"), let first = forwarded.split(separator: ",").first {
            return String(first).trimmingCharacters(in: .whitespaces)
        }
        return "unknown"
    }

    private func isAnthropicPath(_ path: String) -> Bool {
        let normalized = Self.normalizedAPIPath(path)
        return normalized == "/messages" || normalized == "/messages/count_tokens"
    }

    private func anthropicError(status: Int, type: String, message: String) -> LocalHTTPResponse {
        let body = "{\"type\":\"error\",\"error\":{\"type\":\"\(Self.escapeJSON(type))\",\"message\":\"\(Self.escapeJSON(message))\"}}"
        return .text(status: status, body: body)
    }

    private func makeChatStream(
        messages: [[String: Any]],
        model: String,
        parameters: [String: Any] = [:],
        requestBodyBytes: Int64 = 0
    ) async throws -> AsyncThrowingStream<Data, Error> {
        // 降级链（premium → flash → mimo）：指定模型在所有账号上用量耗尽时，
        // 沿链自动降级再轮询一轮，tried 集合保证每模型最多试一次、不打转。
        // IP 级限流与账号永久不可用由 isQuotaExhausted 事先排除，不会进入降级。
        var tried: Set<String> = []
        var current = model
        while true {
            do {
                return try await rotateChatStream(
                    messages: messages,
                    model: current,
                    parameters: parameters,
                    requestBodyBytes: requestBodyBytes
                )
            } catch let error as ServiceError {
                tried.insert(current)
                guard Self.isQuotaExhausted(error),
                      let next = Self.degradeTarget(from: current, tried: tried, peak: peakStatus),
                      ModelCatalog.local.contains(where: { $0.id == next })
                else { throw error }
                Self.appendDiagnosticLog("model \(current) quota exhausted on all accounts, degrading to \(next)")
                current = next
            }
        }
    }

    /// 降级链下一跳：premium 按 [flash, mimo] 顺序走；flash/glm 等非 mimo 的
    /// unlimited 行耗尽时直接到 mimo（与 flash 不同 lane/pool，仍可能成功，且
    /// unmetered 建 session 不烧额度，重试成本低）。mimo 为终点；未知模型不降级。
    ///
    /// 高峰贵窗口（`peak`）：降级目标也优先非贵价行——降级是为了“还能用”，
    /// 没有理由在省钱的窗口里降到一行每次会话都带附加费的模型上。候选被过滤空时
    /// 回退原链（宁可贵点也别直接失败）。
    static func degradeTarget(from model: String, tried: Set<String>, peak: PeakStatus? = nil) -> String? {
        guard ModelCatalog.local.contains(where: { $0.id == model }) else { return nil }
        let mimo = ModelCatalog.secondaryFallbackModelID
        if model == mimo { return nil }
        let isPremium = ModelCatalog.local.first(where: { $0.id == model })?.group == "premium"
        var candidates = isPremium ? [ModelCatalog.fallbackModelID, mimo] : [mimo]
        if let peak, peak.avoidPeakEnabled {
            let preferred = candidates.filter { !peak.shouldAvoid($0) }
            if !preferred.isEmpty { candidates = preferred }
        }
        return candidates.first(where: { !tried.contains($0) })
    }

    /// 判断错误是否表示“指定模型在账号池上已无可用用量”：全部账号进入冷却，
    /// 或最后一次失败本身就是 429。此时对同一模型的继续重试已无意义，
    /// 是触发模型降级的信号。IP 级限流与账号永久不可用不算——它们与模型无关，
    /// 换模型同样失败。
    static func isQuotaExhausted(_ error: ServiceError) -> Bool {
        switch error {
        case .allAccountsCooling:
            return true
        case .upstreamStatus(let status, let detail), .sessionFailed(let status, let detail):
            // 402 = 新计费（Freebucks）下当日预算/余额不足以开新会话。
            if status == 402 { return true }
            return status == 429 && !isIPScopedFailure(detail)
        case .runFailed(let status):
            return status == 429
        case .missingToken, .invalidJSON, .unsupportedModelCombo, .noUsableAccounts, .emptyUpstreamStream:
            return false
        }
    }

    func performRotation(
        messages: [[String: Any]],
        model: String,
        parameters: [String: Any],
        requestBodyBytes: Int64,
        convoKey: String?
    ) async throws -> AsyncThrowingStream<Data, Error> {
        guard accountPool.count > 0 else { throw ServiceError.missingToken }
        let now = Date()
        // 会话级粘性：同一会话优先复用已锁定账号；其次复用已持有同模型 session
        // 的账号；都没有才 round-robin。
        let stickyPreference = convoKey.flatMap { pinnedToken(for: $0, now: now) }
        let preferred = stickyPreference
            ?? sessions.values.first {
                $0.model == model && $0.expiresAt > now.addingTimeInterval(60)
            }?.token
        var candidates = accountPool.orderedCandidates(preferredToken: preferred, model: model)

        // 单账号当日请求预算（accountDailyRequestCap，0 = 不限）：超过上限的账号
        // 本轮跳过，控制每个账号的日请求量、摊薄风控特征。
        let usageSnapshot: [String: AccountUsageCounters]? = accountDailyRequestCap > 0
            ? await accountUsage.snapshot()
            : nil
        if let usageSnapshot, !candidates.isEmpty {
            candidates = candidates.filter {
                (usageSnapshot[AccountUsageTracker.storageKey(for: $0)]?.requestCount ?? 0) < Int64(accountDailyRequestCap)
            }
        }

        if candidates.isEmpty, let (soonest, remaining) = accountPool.soonestCooldown() {
            // 全部账号都在冷却：仅当最早到期者已进入驱逐宽限（剩余 ≤ 15s）时才
            // 驱逐重试（若再次 429，冷却会重新接管）；否则返回 retryAfter 让本地
            // 客户端退避。无条件驱逐会让 403/429 风暴每几秒就打一遍同一批账号，
            // 是放大 IP/账号级风控特征的最大推手（对应 08-30 的 5 秒级重试风暴）。
            let budgetOK = usageSnapshot.map {
                ($0[AccountUsageTracker.storageKey(for: soonest)]?.requestCount ?? 0) < Int64(accountDailyRequestCap)
            } ?? true
            if remaining <= Self.cooldownEvictionGrace, budgetOK {
                Self.appendDiagnosticLog("all accounts cooling, evicting \(AccountPool.maskedID(for: soonest)) (\(Int(remaining))s left, grace \(Int(Self.cooldownEvictionGrace))s)")
                candidates = [accountPool.soonestExpiring() ?? soonest]
            }
        }

        guard !candidates.isEmpty else {
            // 区分“全部冷却 / 预算耗尽 / 全部被上游确认永久不可用”，给客户端准确的提示。
            let allDisabled = !accountPool.allTokens.isEmpty && accountPool.allTokens.allSatisfy { accountPool.isDisabled(token: $0) }
            if allDisabled {
                throw ServiceError.noUsableAccounts
            }
            if let usageSnapshot {
                let overBudget = accountPool.allTokens.filter {
                    (usageSnapshot[AccountUsageTracker.storageKey(for: $0)]?.requestCount ?? 0) >= Int64(accountDailyRequestCap)
                }
                if !overBudget.isEmpty {
                    Self.appendDiagnosticLog("all \(overBudget.count) usable account(s) over daily budget \(accountDailyRequestCap), refusing request")
                    throw ServiceError.allAccountsCooling(60)
                }
            }
            let retryAfter = Int(accountPool.retryAfter() ?? 60)
            throw ServiceError.allAccountsCooling(retryAfter)
        }

        var lastError: Error?
        for token in candidates {
            do {
                let stream = try await makeChatStream(
                    for: token,
                    messages: messages,
                    model: model,
                    parameters: parameters
                )
                // 会话粘性 pin 只在**成功后**写入：全程串行闸已保证同会话的并发
                // 请求不会同时进入本方法，pin 的唯一职责是跨轮次固定账号，无需在
                // 尝试前“占有”。失败轮换不写 pin，避免下一轮请求优先命中已知
                // 失败的账号（例如不冷却的 unsupportedModelCombo 等抛错路径）。
                if let convoKey {
                    pinConversation(key: convoKey, to: token, now: Date())
                }
                accountPool.recordUsage(token: token)
                await accountUsage.recordRequest(token: token, bytesIn: requestBodyBytes)
                return accountUsage.trackedStream(token: token, stream: stream)
            } catch let error as ServiceError {
                guard shouldRotate(for: error) else { throw error }
                let (status, detail): (Int, String?)
                switch error {
                case .upstreamStatus(let code, let body), .sessionFailed(let code, let body):
                    (status, detail) = (code, body)
                case .runFailed(let code):
                    (status, detail) = (code, nil)
                case .allAccountsCooling, .missingToken, .invalidJSON, .noUsableAccounts, .emptyUpstreamStream:
                    (status, detail) = (0, nil)
                case .unsupportedModelCombo(let body):
                    // 不轮换、不冷却：直接把“模型/模式组合不支持”返回给客户端。
                    Self.appendDiagnosticLog("unsupported model/agent combo, aborting without cooldown: \(String(body.prefix(150)))")
                    throw error
                }
                if Self.isIPScopedFailure(detail) {
                    // IP 级限流/封锁与具体账号无关：其余账号共享同一出口 IP，
                    // 继续轮换只会同样失败并把整个池子烧进冷却。不冷却、不轮换，
                    // 直接把错误返回给客户端。
                    Self.appendDiagnosticLog("ip-scoped failure HTTP \(status) from \(AccountPool.maskedID(for: token)), aborting rotation without cooldown: \(detail.map { String($0.prefix(150)) } ?? "-")")
                    lastError = error
                    break
                }
                // 计算冷却时长并对当前账号进入冷却。
                let duration = cooldownDuration(for: error)
                if accountPool.isDisabled(token: token) {
                    // 健康观察已确认该账号永久不可用（banned / country_blocked /
                    // token_invalid）：不再叠加冷却倒计时，避免 UI 与 healthz 出现
                    // “冷却中”的误导（冷却重试对永久不可用账号毫无意义）。
                    Self.appendDiagnosticLog("HTTP \(status) from \(AccountPool.maskedID(for: token)) -> disabled by upstream (no cooldown): \(detail.map { String($0.prefix(150)) } ?? "-")")
                } else {
                    accountPool.markCooldown(token: token, for: duration)
                    Self.appendDiagnosticLog("HTTP \(status) from \(AccountPool.maskedID(for: token)) -> cooldown \(Int(duration))s: \(detail.map { String($0.prefix(150)) } ?? "-")")
                }
                accountPool.recordFailure(token: token)
                lastError = error
            } catch {
                throw error
            }
        }
        if accountPool.status().available == 0 {
            throw ServiceError.allAccountsCooling(Int(accountPool.retryAfter() ?? 0))
        }
        throw lastError ?? ServiceError.allAccountsCooling(Int(accountPool.retryAfter() ?? 0))
    }

    /// 单账号 chat 流建立。对齐 workers 的同账号自愈语义：
    /// - 僵死会话网关（428 waiting_room_required / 410 session_expired /
    ///   409 session_superseded|session_model_mismatch，状态码+错误码精确匹配，
    ///   以及旧包装层的 502 变体）：删除上游旧实例、强制重建同模型会话后
    ///   **原地重试一次**；不是限流，不计冷却；
    /// - 空流（2xx 但无任何数据，EmptyUpstreamStreamError）：同样重建重试一次；
    /// - 重建后再失败：交由外层轮询按常规冷却换号。
    /// 全局在途并发闸包装：请求链（建/复用 session → run → SSE 流）全程持有一个
    /// 并发位，流的消费/失败终止后才释放；多会话/多账号的并发突发被压到
    /// `maxUpstreamConcurrency` 以内，降低免费档的并发风控特征。
    private func makeChatStream(
        for token: String,
        messages: [[String: Any]],
        model: String,
        parameters: [String: Any]
    ) async throws -> AsyncThrowingStream<Data, Error> {
        await upstreamGate.acquire()
        let stream: AsyncThrowingStream<Data, Error>
        do {
            stream = try await makeChatStreamLocked(for: token, messages: messages, model: model, parameters: parameters)
        } catch {
            await upstreamGate.release()
            throw error
        }
        return AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                defer { Task { await self.upstreamGate.release() } }
                do {
                    for try await chunk in stream { continuation.yield(chunk) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            // 客户端断开时取消消费任务：AsyncThrowingStream 迭代会在任务取消时抛
            // CancellationError → defer 释放 upstreamGate 并发位（H-1 后半部分）。
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    private func makeChatStreamLocked(
        for token: String,
        messages: [[String: Any]],
        model: String,
        parameters: [String: Any]
    ) async throws -> AsyncThrowingStream<Data, Error> {
        var forceCreateSession = false
        for attempt in 0..<2 {
            let session = try await ensureSession(token: token, model: model, forceCreate: forceCreateSession)
            let agent = ModelCatalog.local.first(where: { $0.id == model })?.agent ?? "base2-free-mimo"
            let run = try await startRunChain(token: token, agent: agent)
            let context = ChatContext(token: token, model: model, instanceID: session.instanceID, runID: run.runID)
            let body = try makeUpstreamBody(messages: messages, model: model, session: session, runID: run.runID, parameters: parameters)
            let upstreamResponse = try await upstream.stream(
                path: "/api/v1/chat/completions",
                token: token,
                body: body,
                headers: [
                    "x-freebuff-instance-id": session.instanceID,
                    "User-Agent": Self.freebuffSDKUserAgent,
                ]
            )
            observeAccount(token: token, status: upstreamResponse.1)
            guard (200..<300).contains(upstreamResponse.1) else {
                let detail = await Self.upstreamErrorDetail(upstreamResponse.0)
                // 失败响应非流，可安全读取用于健康观察（如 429/403 的 status 字段）。
                observeAccount(token: token, status: upstreamResponse.1, data: Data(detail.utf8))
                // 会话/请求形状级拒绝（与账号健康、出口 IP 均无关；轮换或冷却只会
                // 把整个账号池烧进冷却并放大风控特征）。分两档处理：
                // - agent 绑定型（invalid_agent_model / legacy / retired）：退役 agent
                //   绑定在旧会话上，任何账号按原样重试都必然持续 403（08-30 每 5 秒级
                //   重试风暴的根因）。丢弃并删除该账号的旧会话实例，让下一次请求
                //   建新会话；绝不轮换、不冷却、不降级重试。
                // - 请求形状型（cli_required / invalid_hierarchy / update_required /
                //   out of credits）：会话本身没坏，删 session 反而多烧一次建会话
                //   额度。只 fail-fast 返回，不删 session、不冷却、不切号。
                if Self.isAgentBindingFailure(detail) {
                    Self.appendDiagnosticLog("agent-binding rejection HTTP \(upstreamResponse.1) from \(AccountPool.maskedID(for: token)), dropping session without cooldown: \(detail.prefix(200))")
                    sessions.removeValue(forKey: token)
                    _ = try? await upstream.request(
                        path: "/api/v1/freebuff/session",
                        method: "DELETE",
                        token: token,
                        headers: ["x-freebuff-instance-id": session.instanceID]
                    )
                    throw ServiceError.unsupportedModelCombo(detail)
                }
                if Self.isClientShapeRejection(detail) {
                    Self.appendDiagnosticLog("client-shape rejection HTTP \(upstreamResponse.1) from \(AccountPool.maskedID(for: token)), fail-fast without cooldown or session drop: \(detail.prefix(200))")
                    throw ServiceError.unsupportedModelCombo(detail)
                }
                // 僵死会话网关：缓存 instance 已失效 → 删旧实例、重建同模型会话重试。
                let staleGate = Self.isStaleSessionGate(status: upstreamResponse.1, body: detail)
                    || Self.looksLikeStaleModelMismatch(status: upstreamResponse.1, body: detail)
                if staleGate && attempt == 0 {
                    Self.appendDiagnosticLog("session stale (HTTP \(upstreamResponse.1)), recreate same-model session for \(AccountPool.maskedID(for: token))")
                    sessions.removeValue(forKey: token)
                    _ = try? await upstream.request(
                        path: "/api/v1/freebuff/session",
                        method: "DELETE",
                        token: token,
                        headers: ["x-freebuff-instance-id": session.instanceID]
                    )
                    forceCreateSession = true
                    continue
                }
                throw ServiceError.upstreamStatus(upstreamResponse.1, detail)
            }

            // 空流检测（对齐 workers EmptyUpstreamStreamError）：先读首行再放行，
            // 200 但无任何数据视为同模型会话脏状态，走同样的“删除-重建-重试”。
            let peeker = LinePeeker(upstreamResponse.0)
            let firstLine = try await peeker.iterator.next()
            if firstLine == nil {
                guard attempt == 0 else {
                    throw ServiceError.emptyUpstreamStream
                }
                Self.appendDiagnosticLog("empty upstream stream, recreate same-model session for \(AccountPool.maskedID(for: token))")
                sessions.removeValue(forKey: token)
                _ = try? await upstream.request(
                    path: "/api/v1/freebuff/session",
                    method: "DELETE",
                    token: token,
                    headers: ["x-freebuff-instance-id": session.instanceID]
                )
                forceCreateSession = true
                continue
            }
            return buildChatOutputStream(
                firstLine: firstLine!,
                peeker: peeker,
                context: context,
                maxOutputCharacters: Self.localOutputBudget(parameters: parameters)
            )
        }
        // 循环固定两轮（首试 + 一次重建重试），理论上不可达；防御性抛错。
        throw ServiceError.upstreamStatus(502, "chat retries exhausted")
    }

    /// 无 tools 时客户端设置的输出上限（max_tokens / max_completion_tokens）
    /// 不会转发给上游（见 makeUpstreamBody 的风控注释：官方客户端 99.2% 无 tools
    /// 时不带采样参数，携带会被记为第三方 lead）。这里把 token 上限按
    /// “1 token ≈ 4 字符”的近似换算成字符预算，在输出流层本地硬截断，让客户
    /// 端设置的输出上限仍然生效（语义近似，非上游精确 token 数）。
    nonisolated static func localOutputBudget(parameters: [String: Any]) -> Int? {
        let hasTools = (parameters["tools"] as? [[String: Any]])?.isEmpty == false
        guard !hasTools else { return nil }
        let requestedTokens = (parameters["max_tokens"] as? Int)
            ?? (parameters["max_completion_tokens"] as? Int)
        guard let requestedTokens, requestedTokens > 0 else { return nil }
        return min(requestedTokens * 4, 1_000_000)
    }

    /// 把已探测过首行的 SSE 字节流包装为客户端输出流（解码 + [DONE] + run 收尾）。
    /// `maxOutputCharacters` 非空时逐条截断文本增量：预算耗尽即停止继续读上游，
    /// 补发一条 finish_reason=length 的终态 chunk 再收尾（客户端据此知道输出被
    /// 截断而非模型自然停笔）。工具调用增量不受影响——有 tools 时不会设置预算。
    private func buildChatOutputStream(
        firstLine: String,
        peeker: LinePeeker,
        context: ChatContext,
        maxOutputCharacters: Int? = nil
    ) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream<Data, Error> { (continuation: AsyncThrowingStream<Data, Error>.Continuation) in
            let task = Task {
                var decoder = SSEDecoder()
                var remaining = maxOutputCharacters ?? Int.max
                let capActive = maxOutputCharacters != nil
                var truncated = false
                func relay(_ payload: Substring) {
                    guard capActive, !truncated else {
                        continuation.yield(Data("data: \(payload)\n\n".utf8))
                        return
                    }
                    guard let data = payload.data(using: .utf8),
                          var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          var choices = object["choices"] as? [[String: Any]], !choices.isEmpty,
                          var delta = choices[0]["delta"] as? [String: Any],
                          let content = delta["content"] as? String, !content.isEmpty
                    else {
                        continuation.yield(Data("data: \(payload)\n\n".utf8))
                        return
                    }
                    if content.count <= remaining {
                        remaining -= content.count
                        continuation.yield(Data("data: \(payload)\n\n".utf8))
                        return
                    }
                    delta["content"] = String(content.prefix(remaining))
                    choices[0]["delta"] = delta
                    object["choices"] = choices
                    remaining = 0
                    truncated = true
                    if let cappedData = try? JSONSerialization.data(withJSONObject: object) {
                        continuation.yield(Data("data: \(String(decoding: cappedData, as: UTF8.self))\n\n".utf8))
                    }
                    let finish: [String: Any] = ["choices": [["index": 0, "delta": [String: Any](), "finish_reason": "length"]]]
                    if let finishData = try? JSONSerialization.data(withJSONObject: finish) {
                        continuation.yield(Data("data: \(String(decoding: finishData, as: UTF8.self))\n\n".utf8))
                    }
                }
                func drainEvents(_ events: [ServerSentEvent]) {
                    for event in events where !event.data.isEmpty {
                        for payload in event.data.split(separator: "\n", omittingEmptySubsequences: true) {
                            relay(payload)
                            if truncated { return }
                        }
                    }
                }
                do {
                    drainEvents(try decoder.append(Data((firstLine + "\n").utf8)))
                    while !truncated, let line = try await peeker.iterator.next() {
                        drainEvents(try decoder.append(Data((line + "\n").utf8)))
                    }
                    if !truncated {
                        drainEvents(decoder.finish())
                    }
                    continuation.yield(Data("data: [DONE]\n\n".utf8))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            // 客户端断开/停止消费时取消任务：peeker 的 URLSession 行迭代支持协作
            // 式取消，取消后立即停拉上游（H-3 SwiftUI 侧）。
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    private func shouldRotate(for error: ServiceError) -> Bool {
        switch error {
        case .unsupportedModelCombo:
            // 上游拒绝的模型/agent 组合与账号无关，轮换无意义。
            return false
        case .noUsableAccounts:
            return false
        case .emptyUpstreamStream:
            // 同账号重建重试已在 makeChatStream 内完成；仍失败则换号。
            return true
        case .upstreamStatus(let status, _), .sessionFailed(let status, _), .runFailed(let status):
            return [401, 403, 429].contains(status)
        case .allAccountsCooling, .missingToken, .invalidJSON:
            return false
        }
    }

    /// 冷却时长：对齐 freebuff2api workers 版（`local-handler.js`）的策略。
    /// - 优先采用服务器建议值（retryAfterMs / “try again in …”），封顶 6 小时；
    /// - 无建议时：429 → 默认 5 分钟，其余可轮换失败 → 默认 60 秒；
    /// - 401：token 永久失效，冷却重试无意义，返回 0（不冷却，仅轮换，
    ///   随后由健康观察将账号移出轮换）。
    private func cooldownDuration(for error: ServiceError) -> TimeInterval {
        switch error {
        case .upstreamStatus(let code, let body), .sessionFailed(let code, let body):
            switch code {
            case 401:
                return 0
            case 429:
                return Self.parseCooldown(body, status: code) ?? Self.defaultRateLimitCooldown
            default:
                return Self.parseCooldown(body, status: code) ?? Self.defaultOtherCooldown
            }
        case .runFailed(let code):
            return code == 429 ? Self.defaultRateLimitCooldown : Self.defaultOtherCooldown
        case .emptyUpstreamStream:
            return Self.defaultOtherCooldown
        case .allAccountsCooling, .missingToken, .invalidJSON, .noUsableAccounts:
            return Self.defaultOtherCooldown
        case .unsupportedModelCombo:
            return 0 // 不应到达此处（shouldRotate 已拦截），防御性返回不冷却
        }
    }

    /// workers 版默认冷却时长：429（额度/频率限流）5 分钟。
    nonisolated static let defaultRateLimitCooldown: TimeInterval = 5 * 60
    /// workers 版默认冷却时长：其余可轮换失败 60 秒。
    nonisolated static let defaultOtherCooldown: TimeInterval = 60

    /// 解析上游响应中的冷却建议时长（对齐 workers 版 `parseCooldown`）：
    /// - JSON 里的 `retryAfterMs`（luna 等模型 429 返回毫秒值）；
    /// - 其次 “try again in Xh Ym Zs” 文本；
    /// - 都没有则返回 nil，由调用方按状态回退到固定时长。
    /// 与 workers 一致：提示文本对任意状态码生效（是否真的冷却由策略层决定，
    /// 例如 401 在 `cooldownDuration` 中恒为 0）。
    /// 封顶 6 小时：上游可能按 IP/全局限流给出超长窗口，超过视为异常读数。
    static func parseCooldown(_ text: String?, status: Int) -> TimeInterval? {
        guard let text, !text.isEmpty else { return nil }
        if let ms = Self.captureInt(pattern: #""retryAfterMs"\s*:\s*(\d+)"#, in: text) {
            let seconds = Double(ms) / 1000
            if seconds > 0 { return min(seconds, Self.maxServerSuggestedCooldown) }
        }
        if text.range(of: "try again in", options: .caseInsensitive) != nil {
            var total: TimeInterval = 0
            if let hours = Self.captureInt(pattern: #"(\d+)\s*h(?:ours)?"#, in: text) { total += Double(hours) * 3600 }
            if let minutes = Self.captureInt(pattern: #"(\d+)\s*m(?:inutes?)?"#, in: text) { total += Double(minutes) * 60 }
            if let seconds = Self.captureInt(pattern: #"(\d+)\s*s(?:econds?)?"#, in: text) { total += Double(seconds) }
            if total > 0 { return min(total, Self.maxServerSuggestedCooldown) }
        }
        return nil
    }

    /// 冷却建议时长的信任上限（对齐 workers 的 6 小时封顶）。
    nonisolated static let maxServerSuggestedCooldown: TimeInterval = 6 * 3600

    /// 判断失败是否为 IP 级/区域级问题（与具体账号无关）：
    /// `ip_capped`（同 IP 并发/配额上限）、`country_blocked`（地区封锁）。
    /// 此类失败轮换账号毫无意义——其余账号共享同一出口 IP，必然同样失败，
    /// 只会把整个账号池烧进冷却。
    static func isIPScopedFailure(_ detail: String?) -> Bool {
        guard let detail, !detail.isEmpty else { return false }
        return detail.range(of: #""?(ip_capped|country_blocked)"?"#, options: .regularExpression) != nil
    }

    /// 错误是否绑定到“请求形状/会话/模型档位”本身（与账号健康、出口 IP 均无关）。
    /// 此类失败换账号重试必然同样失败，轮换只会反复烧冷却、放大风控特征；
    /// 正确响应是终止旧会话并让客户端开新会话/换模型。
    /// 覆盖范围（状态码+错误码由调用方透传原文）：
    /// - free_mode_invalid_agent_model / free_mode_legacy* / retired：退役 agent 或
    ///   free 不支持的模型/agent 组合；
    /// - free_mode_cli_required：Buffy marker 缺失/错位（与 Node 版 isClientShapeError 同源）；
    /// - free_mode_invalid_agent_hierarchy：子 run 父链不对；
    /// - freebuff_update_required / 426：客户端指纹/版本被判过期；
    /// - out of credits / 402：请求走了计量路径，换号同样计费。
    /// agent 绑定型失败：退役 agent 或 free 不支持的模型/agent 组合。
    /// 旧会话绑定在错误的 agent 上，任何账号按原样重试都必然持续失败，
    /// 必须丢弃该账号的旧会话实例，下一次请求才能建新会话。
    static func isAgentBindingFailure(_ detail: String) -> Bool {
        detail.contains("free_mode_legacy_luna_agent")
            || detail.contains("free_mode_legacy")
            || detail.contains("retired")
            || detail.contains("free_mode_invalid_agent_model")
    }

    /// 请求形状型失败（与账号健康、出口 IP、会话本身均无关）：换号重试必然
    /// 同样失败，轮换只会把全池烧进冷却。fail-fast 直接返回，不冷却、不切号，
    /// 也不删 session（会话本身没坏，删了反而多烧一次建 session 额度）。
    /// 与 Node 版 isClientShapeError 同源。
    static func isClientShapeRejection(_ detail: String) -> Bool {
        detail.contains("free_mode_cli_required")
            || detail.contains("free_mode_invalid_agent_hierarchy")
            || detail.contains("freebuff_update_required")
            || detail.contains("out_of_credits")
            || detail.contains("out of credits")
    }

    /// 追加一行诊断日志到 `~/Library/Logs/freebuff2api.log`。
    /// 应用经 LaunchServices 启动时 stdout 不可见，账号冷却/上游失败的
    /// 关键决策必须落盘才可在事后诊断。
    nonisolated static func appendDiagnosticLog(_ message: String) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let line = "\(formatter.string(from: Date())) [freebuff2api] \(message)\n"
        let path = NSHomeDirectory() + "/Library/Logs/freebuff2api.log"
        if let handle = FileHandle(forWritingAtPath: path) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: URL(fileURLWithPath: path))
        }
    }

    /// 取文本中第一个匹配 `pattern` 捕获组的整数；无匹配返回 nil。
    private static func captureInt(pattern: String, in text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              match.range(at: 1).location != NSNotFound,
              let r = Range(match.range(at: 1), in: text),
              let value = Int(text[r])
        else { return nil }
        return value
    }

    private func collectAssistant(from stream: AsyncThrowingStream<Data, Error>) async throws -> CollectedAssistant {
        var content = ""
        var calls: [Int: AssistantToolCall] = [:]
        let maxTextCharacters = 1_000_000
        let maxToolArgumentCharacters = 256_000
        for try await chunk in stream {
            for delta in assistantDeltas(from: chunk) {
                if let text = delta.text, content.count < maxTextCharacters {
                    content += String(text.prefix(maxTextCharacters - content.count))
                }
                for call in delta.toolCalls {
                    var existing = calls[call.index] ?? call
                    if !call.id.isEmpty { existing.id = call.id }
                    if !call.name.isEmpty { existing.name += call.name }
                    if existing.arguments.count < maxToolArgumentCharacters {
                        existing.arguments += String(call.arguments.prefix(maxToolArgumentCharacters - existing.arguments.count))
                    }
                    calls[call.index] = existing
                }
            }
        }
        return CollectedAssistant(text: content, toolCalls: calls.values.sorted { $0.index < $1.index })
    }

    private func openAIToolCalls(_ calls: [AssistantToolCall]) -> [[String: Any]] {
        calls.map { call in
            [
                "id": call.id,
                "type": "function",
                "function": ["name": call.name, "arguments": call.arguments],
            ]
        }
    }

    // MARK: - 正常客户端行为层状态（方法见 ClientBehavior.swift）
    //
    // 稳定指纹 / 广告链 / usage 触碰的行为方法已拆到 ClientBehavior.swift；
    // 这里只保留节流缓存与账号级状态这些存储属性（扩展不能声明存储属性）。

    /// 行为层节流窗口：30 分钟内每账号每类动作最多触发一次。
    var behaviorCache: [String: Date] = [:]
    static let behaviorCacheTTL: TimeInterval = 30 * 60

    /// 官方广告/usage 接口使用的 CLI User-Agent（对齐 workers；随官方 CLI 发版更新，
    /// 指纹/版本过期会被识别为旧客户端 → 426 freebuff_update_required）。
    static let cliUserAgent = "Freebuff-CLI/0.0.166"

    /// 稳定指纹：主机级稳定，同机跨账号一致（FNV-1a 双种子 + hex，
    /// enhanced- 前缀，与 workers 的 `hostStableFingerprint` 算法逐位一致）。
    /// 开源依据 cli/src/utils/fingerprint.ts：官方用 machineId+MAC 做确定性
    /// enhanced- 指纹；按 token 派生会让同机 N 账号呈现 N 台设备（农场形状），
    /// 主机级才是“一台机器多账号”的诚实形状。可经 FREEBUFF_FINGERPRINT_SEED 固定。
    static let hostFingerprintSeed: String = {
        let env = ProcessInfo.processInfo.environment
        let raw = env["FREEBUFF_FINGERPRINT_SEED"] ?? env["FREEBUFF_API_KEY"] ?? env["HOSTNAME"] ?? "freebuff-host"
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "freebuff-host" : trimmed
    }();
    /// 每个 token 一个稳定的广告 sessionId（官方用 chatSessionId，非每次随机）。
    var adSessionIDs: [String: String] = [:]

    // MARK: - Premium 额度（/api/v1/usage 响应按账号捕获）

    /// 常见字段名的 premium 额度解析（顶层、premium 子对象、usage 子对象依次尝试；
    /// 首个命中胜出。解析失败时调用方保留原始 JSON 兜底）。
    nonisolated static func parsePremiumQuota(_ object: [String: Any]) -> (remaining: Int?, used: Int?, limit: Int?) {
        func firstInt(_ keys: [String], in obj: [String: Any]) -> Int? {
            for k in keys {
                if let v = obj[k] as? Int { return v }
                if let v = obj[k] as? String, let i = Int(v) { return i }
            }
            return nil
        }
        func firstDict(_ keys: [String], in obj: [String: Any]) -> [String: Any]? {
            for k in keys {
                if let d = obj[k] as? [String: Any] { return d }
            }
            return nil
        }
        let candidates: [[String: Any]] = [object,
                                           firstDict(["premium", "premium_pool", "quota"], in: object) ?? [:],
                                           firstDict(["usage", "limits"], in: object) ?? [:]]
        for obj in candidates where !obj.isEmpty {
            let remaining = firstInt(["premium_remaining", "remaining", "premium_left", "credits_remaining"], in: obj)
            let used = firstInt(["premium_used", "used", "spent", "credits_used"], in: obj)
            let limit = firstInt(["premium_limit", "limit", "total", "credits_limit", "quota"], in: obj)
            if remaining != nil || used != nil || limit != nil { return (remaining, used, limit) }
        }
        return (nil, nil, nil)
    }

    /// 最近一次捕获的 premium 额度（按 token 索引）。
    private var premiumQuotas: [String: PremiumQuota] = [:]

    func recordPremiumQuota(token: String, status: Int, object: [String: Any]) {
        // 新计费（2026-09 起）：同一响应若带 freebucks 钱包也记下来（复用既有
        // /api/v1/usage 查询，不新增任何上游探测）。
        accountPool.recordFreebucks(token: token, snapshot: FreebuffFreebucks.parse(from: object))
        let parsed = Self.parsePremiumQuota(object)
        let raw: String?
        if parsed.remaining == nil && parsed.used == nil && parsed.limit == nil {
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            raw = String(data: data, encoding: .utf8)
        } else {
            raw = nil
        }
        premiumQuotas[token] = PremiumQuota(
            maskedToken: AccountPool.maskedID(for: token),
            statusCode: status,
            capturedAt: Date(),
            premiumRemaining: parsed.remaining,
            premiumUsed: parsed.used,
            premiumLimit: parsed.limit,
            rawJSON: raw
        )
    }

    /// 最近一次捕获的 premium 额度快照（按配置的 token 顺序）。
    public func premiumQuotaSnapshot() -> [PremiumQuota] {
        accountPool.allTokens.compactMap { premiumQuotas[$0] }
    }

    /// 按号主动刷新 premium 额度：逐号 POST /api/v1/usage（只读查询，
    /// 不创建 session、不消耗额度），结果记入 premiumQuotas 并返回快照。
    /// 上游客户端自带串行+0.3s 错峰，N 个号约 N×0.5s；失败的号静默跳过
    /// （保留旧快照），调用方看 snapshot 缺失即知该号本次未刷新。
    public func refreshPremiumQuotas() async -> [PremiumQuota] {
        let fingerprint = Self.hostStableFingerprint()
        for token in accountPool.allTokens {
            do {
                let usageBody = try JSONSerialization.data(withJSONObject: ["fingerprintId": fingerprint])
                let resp = try await upstream.request(
                    path: "/api/v1/usage",
                    method: "POST",
                    token: token,
                    body: usageBody
                )
                if let object = try? jsonObject(resp.data) {
                    recordPremiumQuota(token: token, status: resp.statusCode, object: object)
                } else if resp.statusCode != 200 {
                    recordPremiumQuota(token: token, status: resp.statusCode, object: ["_raw": String(data: resp.data, encoding: .utf8) ?? ""])
                }
            } catch {
                continue
            }
        }
        return premiumQuotaSnapshot()
    }

    // MARK: - Session 网关恢复（对齐 workers SESSION_GATE_RECOVERY）
    //
    // Official Freebuff session-gate recovery requires matching both the HTTP
    // status and the relayed error code. Do not treat session_limit_reached or
    // waiting_room_queued as stale sessions: those states must not delete a live
    // session or burn another session slot.

    /// 错误码 → 预期 HTTP 状态码。
    private static let sessionGateRecovery: [String: Int] = [
        "waiting_room_required": 428,
        "session_expired": 410,
        "session_superseded": 409,
        "session_model_mismatch": 409,
    ]

    /// 递归在 JSON 值里查找精确匹配的错误码。
    private static func containsErrorCode(_ value: Any, expected: String) -> Bool {
        if let string = value as? String { return string == expected }
        if let dict = value as? [String: Any] { return dict.values.contains { containsErrorCode($0, expected: expected) } }
        if let array = value as? [Any] { return array.contains { containsErrorCode($0, expected: expected) } }
        return false
    }

    /// 僵死会话网关判定：HTTP 状态码与中继错误码**同时精确匹配**才算；
    /// 其余一律不视为僵死会话，避免误删活会话或烧掉另一个 session 名额。
    static func isStaleSessionGate(status: Int, body: String?) -> Bool {
        guard let body, !body.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: Data(body.utf8))
        else { return false }
        return sessionGateRecovery.contains { code, expectedStatus in
            status == expectedStatus && containsErrorCode(object, expected: code)
        }
    }

    /// workers 兼容分支：旧上游包装层把模型不匹配包装成 HTTP 502 返回。
    static func looksLikeStaleModelMismatch(status: Int, body: String?) -> Bool {
        guard status == 502, let body else { return false }
        return body.contains("session_model_mismatch") || body.contains("not valid for limited access")
    }

    private func ensureSession(token: String, model: String, forceCreate: Bool = false) async throws -> SessionInfo {
        // 正常客户端行为层先行（30 分钟节流，失败静默）。对齐 workers 在
        // createSession 入口触发的位置：无论缓存命中与否都保持调用面完整。
        await runNormalClientBehavior(token: token)
        // 一个账号同时只持有一个上游 session：缓存按 token 索引（而非 token:model）。
        let now = Date()
        if !forceCreate, var cached = sessions[token] {
            if cached.expiresAt > now.addingTimeInterval(60) {
                if cached.model == model {
                    cached = SessionInfo(
                        token: cached.token,
                        instanceID: cached.instanceID,
                        model: cached.model,
                        expiresAt: cached.expiresAt,
                        lastUsedAt: now
                    )
                    sessions[token] = cached
                    return cached
                }
                // 同一账号请求了另一个模型：上游一账号只允许一个活跃 session，
                // 先释放旧模型的 session，再为新模型重新创建。
                _ = try? await upstream.request(
                    path: "/api/v1/freebuff/session",
                    method: "DELETE",
                    token: token,
                    headers: ["x-freebuff-instance-id": cached.instanceID]
                )
                sessions.removeValue(forKey: token)
            } else {
                // 本地缓存的 session 已过期：丢弃，交给下面的 GET 重新发现/重建。
                sessions.removeValue(forKey: token)
            }
        }

        // workers：forceCreate 时跳过缓存与 GET 复用，直接 POST 拿全新实例
        // （僵尸 active session 会被 GET 反复复用导致 chat 一直 428）。
        if !forceCreate {
            let current = try await upstream.request(
                path: "/api/v1/freebuff/session",
                token: token,
                headers: ["x-freebuff-include-unused-rate-limits": "1"]
            )
            observeAccount(token: token, status: current.statusCode, data: current.data)
            if current.statusCode == 200,
               let object = try? jsonObject(current.data),
               object["status"] as? String == "active",
               let instanceID = object["instanceId"] as? String {
                if object["model"] as? String == nil || object["model"] as? String == model {
                    let session = SessionInfo(token: token, instanceID: instanceID, model: model, expiresAt: expiry(from: object), lastUsedAt: now)
                    sessions[token] = session
                    return session
                }

                // Freebuff permits only one active model session per account. A
                // different active model must be explicitly released first;
                // otherwise the following POST returns HTTP 409 model_locked.
                _ = try? await upstream.request(
                    path: "/api/v1/freebuff/session",
                    method: "DELETE",
                    token: token,
                    headers: ["x-freebuff-instance-id": instanceID]
                )
            }
        }

        let instanceID = UUID().uuidString
        let created = try await upstream.request(
            path: "/api/v1/freebuff/session",
            method: "POST",
            token: token,
            headers: [
                "x-freebuff-model": model,
                "x-freebuff-instance-id": instanceID,
            ]
        )
        observeAccount(token: token, status: created.statusCode, data: created.data)
        // 立即 active
        if created.statusCode == 200,
           let object = try? jsonObject(created.data),
           object["status"] as? String == "active",
           let returnedID = object["instanceId"] as? String {
            let session = SessionInfo(token: token, instanceID: returnedID, model: model, expiresAt: expiry(from: object), lastUsedAt: now)
            sessions[token] = session
            return session
        }
        // queued：上游尚未就绪，参照 freebuff2api 的做法轮询 GET 直到 active
        // （最多 8 次 × 1.5s），而不是立即失败。
        if created.statusCode == 200,
           let object = try? jsonObject(created.data),
           object["status"] as? String == "queued",
           let queuedID = object["instanceId"] as? String {
            for _ in 0..<8 {
                try? await Task.sleep(for: .seconds(1.5))
                let q = try await upstream.request(
                    path: "/api/v1/freebuff/session",
                    token: token,
                    headers: ["x-freebuff-instance-id": queuedID]
                )
                observeAccount(token: token, status: q.statusCode, data: q.data)
                if q.statusCode == 200,
                   let qo = try? jsonObject(q.data),
                   qo["status"] as? String == "active" {
                    let qid = (qo["instanceId"] as? String) ?? queuedID
                    let session = SessionInfo(token: token, instanceID: qid, model: model, expiresAt: expiry(from: qo), lastUsedAt: now)
                    sessions[token] = session
                    return session
                }
            }
            throw ServiceError.sessionFailed(created.statusCode, "session stayed queued (retry later)")
        }
        throw ServiceError.sessionFailed(created.statusCode, String(String(decoding: created.data, as: UTF8.self).prefix(300)))
    }

    /// run 链缓存（对齐 workers runCache）：`${token}:${agent}` → 主/子 run。
    /// 实测上游只校验 run_id 存在性，10 分钟内跨请求复用可省去每次请求的
    /// 两次上游调用；且 workers 版 chat 路径不发送 FINISH，保持一致。
    private struct CachedRun {
        let runID: String
        let childRunID: String?
        let cachedAt: Date
    }

    private func startRunChain(token: String, agent: String) async throws -> RunInfo {
        let key = token + ":" + agent
        if let hit = runCache[key], Date().timeIntervalSince(hit.cachedAt) < Self.runCacheTTL {
            return RunInfo(runID: hit.runID, childRunID: hit.childRunID, token: token)
        }
        let main = try await startRun(token: token, agent: agent, ancestors: [])
        // context-pruner 是内部辅助 run：创建失败不应拖垮整个请求，也不应让账号进入冷却。
        var child: String?
        do {
            child = try await startRun(token: token, agent: "context-pruner", ancestors: [main])
        } catch {
            child = nil
        }
        runCache[key] = CachedRun(runID: main, childRunID: child, cachedAt: Date())
        return RunInfo(runID: main, childRunID: child, token: token)
    }

    private func startRun(token: String, agent: String, ancestors: [String]) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: [
            "action": "START",
            "agentId": agent,
            "ancestorRunIds": ancestors,
        ])
        let response = try await upstream.request(path: "/api/v1/agent-runs", method: "POST", token: token, body: body)
        guard response.statusCode == 200,
              let object = try? jsonObject(response.data),
              let runID = object["runId"] as? String
        else {
            throw ServiceError.runFailed(response.statusCode)
        }
        return runID
    }

    private static let freebuffSDKUserAgent = "ai-sdk/openai-compatible/0.0.141/codebuff"

    private static let reasoningEffortRank = ["minimal", "low", "medium", "high", "xhigh", "max", "ultra"]

    private static var endTurnTool: [String: Any] {
        [
            "type": "function",
            "function": [
                "name": "end_turn",
                "description": "Signal the end of the current task.",
                "parameters": ["type": "object", "properties": [:] as [String: Any]],
            ],
        ]
    }

    /// Clamps a requested reasoning effort down to the nearest rung the model
    /// exposes (same behavior as the reference handler), leaving unknown or
    /// already-valid values untouched.
    private static func clampReasoningEffort(_ requested: String, for model: String) -> String {
        guard let allowed = ModelCatalog.reasoningEfforts[model], !allowed.isEmpty else { return requested }
        let wantedRank = reasoningEffortRank.firstIndex(of: requested) ?? -1
        guard wantedRank >= 0 else { return requested }

        var best: String?
        var bestRank = -1
        for candidate in allowed {
            guard let rank = reasoningEffortRank.firstIndex(of: candidate),
                  rank <= wantedRank, rank > bestRank
            else { continue }
            best = candidate
            bestRank = rank
        }
        if let best { return best }
        // Every allowed rung sits above the request; clamp up to the lowest one.
        return allowed.min { a, b in
            (reasoningEffortRank.firstIndex(of: a) ?? Int.max) < (reasoningEffortRank.firstIndex(of: b) ?? Int.max)
        } ?? requested
    }

    /// Translates Responses API parameters into chat-completions parameters the
    /// upstream understands (field names, reasoning wrapper, tool format).
    private func responsesToChatParameters(_ json: [String: Any]) -> [String: Any] {
        var chat: [String: Any] = [:]
        for key in ["temperature", "top_p", "tools", "tool_choice", "parallel_tool_calls", "stop", "seed", "store", "metadata", "user", "stream"] {
            if let value = json[key] { chat[key] = value }
        }
        if let maxOutput = json["max_output_tokens"] {
            chat["max_completion_tokens"] = maxOutput
        }
        if let reasoning = json["reasoning"] as? [String: Any], let effort = reasoning["effort"] as? String {
            chat["reasoning_effort"] = effort
        }
        if let text = json["text"] as? [String: Any],
           let format = text["format"] as? [String: Any],
           let type = format["type"] as? String, type != "text" {
            var responseFormat: [String: Any] = ["type": type]
            if let schema = format["json_schema"] { responseFormat["json_schema"] = schema }
            chat["response_format"] = responseFormat
        }
        if let tools = json["tools"] as? [[String: Any]] {
            let translated = tools.compactMap { tool -> [String: Any]? in
                guard tool["type"] as? String == "function", let name = tool["name"] as? String else { return nil }
                return [
                    "type": "function",
                    "function": [
                        "name": name,
                        "description": tool["description"] as? String ?? "",
                        "parameters": tool["parameters"] as? [String: Any] ?? ["type": "object", "properties": [:] as [String: Any]],
                    ],
                ]
            }
            if translated.isEmpty {
                chat.removeValue(forKey: "tools")
            } else {
                chat["tools"] = translated
            }
        }
        if let choice = json["tool_choice"] as? [String: Any] {
            if choice["type"] as? String == "function", let name = choice["name"] as? String {
                chat["tool_choice"] = ["type": "function", "function": ["name": name]]
            } else {
                chat["tool_choice"] = "auto"
            }
        }
        return chat
    }

    private static func upstreamErrorDetail(_ bytes: URLSession.AsyncBytes) async -> String {
        var data = Data()
        do {
            for try await chunk in bytes {
                data.append(chunk)
                if data.count >= 400 { break }
            }
        } catch {}
        return String(decoding: data, as: UTF8.self)
    }

    private func makeUpstreamBody(
        messages: [[String: Any]],
        model: String,
        session: SessionInfo,
        runID: String,
        parameters: [String: Any]
    ) throws -> Data {
        // 上游参数白名单（对齐 workers UPSTREAM_KEYS）：仅透传官方接受的字段，
        // 其余（含 stream/model/messages）由下方显式设置。
        let allowedKeys: Set<String> = [
            "frequency_penalty", "logit_bias", "logprobs", "max_completion_tokens", "max_tokens",
            "metadata", "modalities", "parallel_tool_calls", "presence_penalty", "reasoning_effort",
            "response_format", "seed", "service_tier", "stop", "store", "stream_options",
            "temperature", "tool_choice", "tools", "top_logprobs", "top_p", "top_k", "user",
        ]
        var body: [String: Any] = [:]
        for (key, value) in parameters where allowedKeys.contains(key) {
            body[key] = value
        }
        // 风控：foreign-client-signals.ts 的 sampling_params 信号——官方客户端 99.2%
        // 请求不带 temperature/top_p/max_tokens，无 tools 时携带会被记为第三方 lead。
        let hasTools = (body["tools"] as? [[String: Any]])?.isEmpty == false
        if !hasTools {
            body.removeValue(forKey: "temperature")
            body.removeValue(forKey: "top_p")
            body.removeValue(forKey: "max_tokens")
            body.removeValue(forKey: "max_completion_tokens")
        }
        // reasoning_effort 按官方模型 efforts 表 clamp-down（不拒绝、不换模型）；
        // 请求未带时按全局默认档注入（ladder 无此档则留空跟随上游）。
        if let effort = body["reasoning_effort"] as? String {
            body["reasoning_effort"] = Self.clampReasoningEffort(effort, for: model)
        } else if body["reasoning_effort"] == nil,
                  let injected = Self.defaultReasoningEffortForModel(model, default: defaultReasoningEffort) {
            body["reasoning_effort"] = injected
        }
        body["model"] = model
        body["messages"] = normalizeMessages(messages)
        body["stream"] = true
        // 官方 stop 哨兵；调用方显式传入的 stop 优先。
        if body["stop"] == nil { body["stop"] = ["\"cb_easp\""] }
        body["provider"] = ["data_collection": "deny"]
        // Requests carrying tools need an official tool name in the set, or the
        // upstream classifies the toolset as foreign and rejects/downgrades the
        // request (typically surfaced as an upstream 404). Inject the harmless
        // official `end_turn` signature when none is present.
        if let tools = body["tools"] as? [[String: Any]], !tools.isEmpty {
            let hasSignature = tools.contains { tool in
                (tool["function"] as? [String: Any])?["name"] as? String == "end_turn"
            }
            if !hasSignature {
                body["tools"] = tools + [Self.endTurnTool]
            }
        }
        body["codebuff_metadata"] = [
            "freebuff_instance_id": session.instanceID,
            "trace_session_id": UUID().uuidString,
            "run_id": runID,
            // 官方 SDK：client_id = clientSessionId（会话级稳定标识），不是随机数，
            // 更不是每个 run 一个。旧代码按 runID 派生形同多端抢占，现按 instanceID。
            "client_id": Self.clientIdForSession(instanceID: session.instanceID),
            "cost_mode": "free",
        ]

        return try JSONSerialization.data(withJSONObject: body)
    }

    /// BUFFY 前缀：官方 free-mode marker 要求系统提示以该句**字节级开头**
    /// （服务端 hasFreebuffRootSystemPromptOpening 校验）。
    private static let buffySystemPrefix = "You are Buffy, the strategic coding assistant."

    private func normalizeMessages(_ messages: [[String: Any]]) -> [[String: Any]] {
        var normalized = messages
        var foundSystem = false
        for index in normalized.indices {
            if normalized[index]["role"] as? String == "developer" { normalized[index]["role"] = "system" }
            guard normalized[index]["role"] as? String == "system" else { continue }
            foundSystem = true
            // 每个 system 消息都打上 ephemeral cache_control（对齐 workers）。
            normalized[index]["cache_control"] = ["type": "ephemeral"]
            if let text = normalized[index]["content"] as? String {
                if !text.hasPrefix(Self.buffySystemPrefix) {
                    normalized[index]["content"] = Self.buffySystemPrefix + text
                }
            } else if var blocks = normalized[index]["content"] as? [[String: Any]] {
                // OpenAI SDK 常见数组形态：[{type:'text',text:'...'}]。
                if let textIndex = blocks.firstIndex(where: { ($0["type"] as? String) == "text" && $0["text"] is String }) {
                    let text = blocks[textIndex]["text"] as! String
                    if !text.hasPrefix(Self.buffySystemPrefix) {
                        blocks[textIndex]["text"] = Self.buffySystemPrefix + text
                    }
                    normalized[index]["content"] = blocks
                }
            }
        }
        if !foundSystem {
            normalized.insert([
                "role": "system",
                "content": Self.buffySystemPrefix,
                "cache_control": ["type": "ephemeral"],
            ], at: 0)
        }
        return normalized
    }

    private func expiry(from object: [String: Any]) -> Date {
        if let value = object["expiresAt"] as? String, let date = ISO8601DateFormatter().date(from: value) {
            return date
        }
        if let remaining = object["remainingMs"] as? NSNumber {
            return Date().addingTimeInterval(remaining.doubleValue / 1000)
        }
        return Date().addingTimeInterval(50 * 60)
    }

    func jsonObject(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ServiceError.invalidJSON
        }
        return object
    }

    /// 记录一次上游响应观察到的账号健康状态。`upstreamState` 来自响应中的
    /// `status` / `state` 字段；结果用于在 TTL 内跳过已确认不可用的账号。
    /// `data` 为 nil 时仅按状态码记录（用于不可读取 body 的流式成功场景）。
    private func observeAccount(token: String, status: Int, data: Data? = nil) {
        var upstreamState: String? = nil
        var freebucks: FreebuffFreebucks? = nil
        if let data, let object = try? jsonObject(data) {
            upstreamState = (object["status"] as? String) ?? (object["state"] as? String)
            // 新计费（2026-09 起）：会话响应携带 Freebucks 钱包（余额/每日池/
            // 计划/会话单价/高峰附加费）。没有该块说明是旧服务端或未进入 rollout，
            // 此时 recordFreebucks 不动旧快照，行为保持旧计费不变。
            freebucks = FreebuffFreebucks.parse(from: object)
        }
        accountPool.recordObservation(token: token, status: status, upstreamState: upstreamState)
        accountPool.recordFreebucks(token: token, snapshot: freebucks)
    }

    private func jsonResponse(_ object: [String: Any]) throws -> LocalHTTPResponse {
        let data = try JSONSerialization.data(withJSONObject: object)
        return .data(status: 200, body: data)
    }

    /// JSON 字符串转义：除 `\` 与 `"` 外，换行/制表/控制字符必须转义——错误
    /// 响应会嵌入上游原文（可能含任意字节），不转义会产出非法 JSON 让客户端
    /// 解析崩溃。
    nonisolated static func escapeJSON(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": result += "\\\\"
            case "\"": result += "\\\""
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case "\u{08}": result += "\\b"
            case "\u{0C}": result += "\\f"
            default:
                if scalar.value < 0x20 {
                    result += String(format: "\\u%04x", scalar.value)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result
    }

    /// 客户端可见错误消息统一截断，避免上游原文撑爆响应体。
    nonisolated static func clientMessage(for error: Error, limit: Int = 300) -> String {
        let text = error.localizedDescription
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }
}

/// SSE 行迭代器的 Sendable 包装：makeAsyncIterator() 是同步操作，
/// 允许在 actor 内创建后交给流消费 Task 单消费者使用。
private final class LinePeeker: @unchecked Sendable {
    var iterator: AsyncLineSequence<URLSession.AsyncBytes>.AsyncIterator

    init(_ bytes: URLSession.AsyncBytes) {
        self.iterator = bytes.lines.makeAsyncIterator()
    }
}

public enum ServiceError: Error, LocalizedError, Sendable {
    case missingToken
    case invalidJSON
    case upstreamStatus(Int, String)
    case sessionFailed(Int, String)
    case runFailed(Int)
    case allAccountsCooling(Int)
    /// 上游明确拒绝的模型/agent 组合（如 free 模式不支持该 agent+model）。
    /// 与账号健康无关，不应触发冷却或轮换，直接返回给客户端。
    case unsupportedModelCombo(String)
    /// 所有账号均被上游确认永久不可用（banned / country_blocked / token_invalid）。
    case noUsableAccounts
    /// 上游 2xx 但未返回任何流数据（对齐 workers 的 EmptyUpstreamStreamError）：
    /// 视为同模型会话脏状态，先原地重建重试，仍失败则冷却换号。
    case emptyUpstreamStream

    public var errorDescription: String? {
        switch self {
        case .missingToken: "尚未配置 Freebuff authToken"
        case .invalidJSON: "上游 JSON 无效"
        case .upstreamStatus(let status, let detail): detail.isEmpty ? "上游返回 HTTP \(status)" : "上游返回 HTTP \(status)：\(detail)"
        case .sessionFailed(let status, let detail): "创建 session 失败（HTTP \(status)）：\(detail)"
        case .runFailed(let status): "创建 agent run 失败（HTTP \(status)）"
        case .allAccountsCooling(let retryAfter): "所有账号正在冷却，请在 \(retryAfter) 秒后重试"
        case .unsupportedModelCombo(let detail): "当前模型/模式组合不受支持：\(detail)"
        case .noUsableAccounts: "所有账号均已被上游标记为不可用（封禁/地区限制/凭证失效），请更换账号后重试"
        case .emptyUpstreamStream: "上游返回了空流"
        }
    }
}
