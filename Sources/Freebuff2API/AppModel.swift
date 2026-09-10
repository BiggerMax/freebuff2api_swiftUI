import Foundation
import AppKit
import Observation
import UniformTypeIdentifiers
import FreebuffCore

/// 全局提示的语义类别，决定横幅配色（信息 / 成功 / 失败）。
enum NoticeTone: Equatable {
    case info
    case success
    case error
}

@MainActor
@Observable
final class AppModel {
    enum Route: Hashable {
        case usage
        case guide
        case models
        case accounts
        case egress
        case settings
    }

    var route: Route = .usage
    var serverState: LocalServerState = .stopped
    var selectedModel = ModelCatalog.defaultModelID
    /// Claude Code 主模型（交互 / 主任务）。
    var claudeModel: String {
        didSet { UserDefaults.standard.set(claudeModel, forKey: "cli.claudeModel") }
    }
    /// Claude Code 后台快速模型（文件摘要、子代理等轻量任务）。
    var claudeSmallFastModel: String {
        didSet { UserDefaults.standard.set(claudeSmallFastModel, forKey: "cli.claudeSmallFastModel") }
    }
    /// Codex 主模型（交互 / 主任务）。
    var codexModel: String {
        didSet { UserDefaults.standard.set(codexModel, forKey: "cli.codexModel") }
    }
    /// Codex 后台快速模型（`model_small_fast`，轻量任务）。
    var codexSmallFastModel: String {
        didSet { UserDefaults.standard.set(codexSmallFastModel, forKey: "cli.codexSmallFastModel") }
    }
    /// Pi agent 主模型（交互 / 主任务；Pi 无独立的“快速模型”概念）。
    var piModel: String {
        didSet { UserDefaults.standard.set(piModel, forKey: "cli.piModel") }
    }
    var apiKey: String
    var tokenInput = ""
    var tokens: [String]
    var accountDetails: [AccountDetail] = []
    var activeSessions: [ActiveSessionInfo] = []
    var accountUsage: [AccountUsageEntry] = []
    var premiumQuotas: [FreebuffCore.PremiumQuota] = []
    var isRefreshingQuotas = false
    /// 全局上游并发上限（1–4，默认 2；1 = 全局串行，免费档最稳）。
    /// 注意：didSet 内绝不能自赋值（会再次触发 didSet → 无限递归栈溢出）；
    /// 范围由 Stepper 的 1...4 与 init 恢复时钳制，服务端 UpstreamGate 另有钳制。
    var maxUpstreamConcurrency = 2 {
        didSet {
            UserDefaults.standard.set(maxUpstreamConcurrency, forKey: "svc.maxUpstreamConcurrency")
            Task { await service.setMaxUpstreamConcurrency(maxUpstreamConcurrency) }
        }
    }
    /// 请求未指定思考档位时的全局默认值（nil = 跟随上游）。
    var defaultReasoningEffort: String? {
        didSet {
            if let v = defaultReasoningEffort {
                UserDefaults.standard.set(v, forKey: "svc.defaultReasoningEffort")
            } else {
                UserDefaults.standard.removeObject(forKey: "svc.defaultReasoningEffort")
            }
            Task { [v = defaultReasoningEffort] in await service.setDefaultReasoningEffort(v) }
        }
    }
    /// 「避开高峰贵窗口」（省 Freebucks）：默认开。工作日 00:00–10:00 UTC
    /// （北京周末除外）把缺省模型与降级目标优先落到非贵价行；调用方显式指定的
    /// 模型绝不替换。关闭后完全按旧行为。
    var avoidPeakModels: Bool {
        didSet {
            UserDefaults.standard.set(avoidPeakModels, forKey: "svc.avoidPeakModels")
            Task { await service.setAvoidPeakModels(avoidPeakModels) }
        }
    }

    /// 最近一次从服务读到的高峰状态（轮询刷新，用于设置界面文案）。
    var peakStatus: PeakStatus?

    /// 设置界面用的高峰说明：窗口内显示何时结束；窗口外说明未生效。
    var peakWindowDetail: String {
        let status = peakStatus ?? PeakStatus(avoidPeakEnabled: avoidPeakModels)
        guard status.avoidPeakEnabled else { return "已关闭（DeepSeek 系按原价计费）" }
        guard status.active else { return "窗口外（工作日 00:00–10:00 UTC 生效）" }
        let formatter = ISO8601DateFormatter()
        let ends = status.endsAt.map { formatter.string(from: $0) } ?? "10:00 UTC"
        let rows = status.observedPeakRows.isEmpty ? "DeepSeek 系" : "\(status.observedPeakRows.joined(separator: "、"))"
        return "生效中 · 至 \(ends) · 避让：\(rows)"
    }

    var notice = ""
    /// 全局提示的语义类别（配合 notice 决定横幅配色）。
    var noticeTone: NoticeTone = .info
    /// 每次设置提示自增的序号：同文案连续提示时也强制重显（onChange 以它作键）。
    var noticeVersion = 0
    /// Set when the stored local API key was found to be a Freebuff authToken
    /// (or missing/default) and rotated automatically; used to surface a
    /// "update your clients" banner in the guide and settings.
    var apiKeyWasAutoRotated = false
    enum NamedAccessState: Equatable {
        case unknown
        case checking
        case protected
        case unprotected
    }

    /// 模型目录刷新状态（对齐 workers 的 6 小时动态刷新 + 失败退避）。
    enum ModelCatalogRefreshState: Equatable {
        case idle
        case refreshing
        case success(Date)
        case failed(String)
    }

    var modelCatalogState: ModelCatalogRefreshState = .idle
    var accountStatus = AccountPoolStatus(total: 0, available: 0, coolingDown: 0)
    var tunnelSnapshot = TunnelSnapshot(state: .stopped)
    var tunnelUsage = TunnelUsageSnapshot.empty
    var namedAccessState: NamedAccessState = .unknown
    var namedTunnelEnabled: Bool {
        didSet {
            if oldValue != namedTunnelEnabled {
                UserDefaults.standard.set(namedTunnelEnabled, forKey: "tunnel.namedMode")
            }
        }
    }
    var tunnelNameInput: String {
        didSet { UserDefaults.standard.set(tunnelNameInput, forKey: "tunnel.namedName") }
    }
    var tunnelHostnameInput: String {
        didSet { UserDefaults.standard.set(tunnelHostnameInput, forKey: "tunnel.namedHostname") }
    }

    private let keychain = KeychainStore()
    @ObservationIgnored private let configWriter = ClientConfigWriter()
    @ObservationIgnored private let service: FreebuffService
    @ObservationIgnored private let tunnelManager: TunnelManager
    private var publicGateEnabled = false

    // MARK: - 自适应轮询状态
    /// 防止一轮账号刷新尚未结束时又被并发触发。账号为本地读取、无网络失败，
    /// 真正的失败重试逻辑位于上游请求链（见 FreebuffCore `makeChatStream`）。
    @ObservationIgnored private var accountRefreshInFlight = false
    /// 连续失败的模型目录刷新次数。驱动指数退避（对齐 workers：正常 6 小时，
    /// 连续失败翻倍退避）。
    @ObservationIgnored private var catalogRefreshFailures = 0

    /// 模型目录自动轮询的健康间隔（对齐 workers DYNAMIC_MODELS_REFRESH_MS：6 小时）。
    private static let catalogPollBaseSeconds = 6 * 3600
    /// 模型目录连续失败时的退避上限。
    private static let catalogPollMaxBackoff = 12 * 3600

    init() {
        let storedTokens = (try? keychain.readTokens()) ?? []
        tokens = storedTokens

        // The local API key must NEVER be a Freebuff authToken. If the stored
        // value is missing, still the shipped default, or happens to equal one
        // of the configured tokens (e.g. a token pasted into the API Key field
        // in the past), rotate to a fresh random per-install key immediately so
        // the access page and copied connection info never expose the account
        // credential.
        var key = (try? keychain.read(account: "api-key")) ?? ""
        if key.isEmpty || key == "freebuff-default-key" || storedTokens.contains(key) {
            key = Self.generateAPIKey()
            try? keychain.save(key, account: "api-key")
            apiKeyWasAutoRotated = true
            // init 阶段不能调用 self 方法或读属性（其余成员尚未就绪），
            // 直接赋值属性；noticeVersion 用赋值而非自增。
            notice = "检测到本地 API Key 与 authToken 相同，已自动更换为新的随机 Key"
            noticeTone = .info
            noticeVersion = 1
        }
        apiKey = key

        tokenInput = storedTokens.joined(separator: "\n")
        // 每个 CLI 工具独立保存主模型 + 后台快速模型；默认主模型与 API 默认
        // 模型一致（DeepSeek V4 Flash 07/31），快速模型默认取保底模型
        // （同为 DeepSeek V4 Flash 07/31，unlimited 档额度最宽松，适合后台任务）。
        let defaultModel = ModelCatalog.defaultModelID
        claudeModel = UserDefaults.standard.string(forKey: "cli.claudeModel") ?? defaultModel
        claudeSmallFastModel = UserDefaults.standard.string(forKey: "cli.claudeSmallFastModel") ?? ModelCatalog.fallbackModelID
        codexModel = UserDefaults.standard.string(forKey: "cli.codexModel") ?? defaultModel
        codexSmallFastModel = UserDefaults.standard.string(forKey: "cli.codexSmallFastModel") ?? ModelCatalog.fallbackModelID
        piModel = UserDefaults.standard.string(forKey: "cli.piModel") ?? defaultModel
        namedTunnelEnabled = UserDefaults.standard.bool(forKey: "tunnel.namedMode")
        tunnelNameInput = UserDefaults.standard.string(forKey: "tunnel.namedName") ?? ""
        tunnelHostnameInput = UserDefaults.standard.string(forKey: "tunnel.namedHostname") ?? ""

        let server = LocalHTTPServer(host: "127.0.0.1", port: 8877)
        service = FreebuffService(server: server)
        // 恢复请求策略（下发在 init 末尾、全部成员就绪后）：并发上限 1–4
        // （默认 2），默认思考档跟随上游。
        let storedConcurrency = UserDefaults.standard.integer(forKey: "svc.maxUpstreamConcurrency")
        maxUpstreamConcurrency = storedConcurrency == 0 ? 2 : min(max(1, storedConcurrency), 4)
        // 缺省开（未写过该键即为 true）；显式关过的用户保持关闭。
        if UserDefaults.standard.object(forKey: "svc.avoidPeakModels") == nil {
            avoidPeakModels = true
        } else {
            avoidPeakModels = UserDefaults.standard.bool(forKey: "svc.avoidPeakModels")
        }
        defaultReasoningEffort = UserDefaults.standard.string(forKey: "svc.defaultReasoningEffort")
        tunnelManager = TunnelManager()
        service.installHTTPHandler()
        server.stateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                self?.serverState = state
            }
        }
        tunnelManager.stateHandler = { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.tunnelSnapshot = snapshot
                switch snapshot.state {
                case .active:
                    self.setPublicGate(true)
                    if self.namedTunnelEnabled { self.checkNamedTunnelAccess() }
                case .stopped, .failed:
                    self.setPublicGate(false)
                    self.namedAccessState = .unknown
                default:
                    break
                }
            }
        }
        // 请求策略下发（全部成员就绪后）：并发上限与默认思考档。
        Task {
            await service.setMaxUpstreamConcurrency(maxUpstreamConcurrency)
            await service.setAvoidPeakModels(avoidPeakModels)
            await service.setDefaultReasoningEffort(defaultReasoningEffort)
        }
        // 菜单栏常驻实时速度采样（独立于可见性门控的共享轮询）。
        startSpeedSampler()
    }

    /// 实时吞吐速度（字节/秒），由菜单栏常驻采样 Task 每秒更新，
    /// 驱动菜单栏标签上的“实时速度”展示。
    var realtimeBytesPerSecond: Double = 0

    /// 菜单栏标签文字：当前模型简称 + 实时速度（简称去掉版本号/日期，节省状态栏宽度）。
    var menuBarStatusText: String {
        let name = ModelCatalog.local.first { $0.id == selectedModel }?.shortName ?? selectedModel
        return "\(name) · \(Self.formatSpeed(realtimeBytesPerSecond))"
    }

    /// 把字节/秒格式化成可读的速度文本（B/s、KB/s、MB/s）。
    static func formatSpeed(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond >= 1_048_576 {
            return String(format: "%.1f MB/s", bytesPerSecond / 1_048_576)
        }
        if bytesPerSecond >= 1_024 {
            return String(format: "%.0f KB/s", bytesPerSecond / 1_024)
        }
        return String(format: "%.0f B/s", bytesPerSecond)
    }

    var isServerRunning: Bool { serverState == .running }
    var isConfigured: Bool { !tokens.isEmpty }

    func startServer() {
        guard serverState != .running else { return }
        serverState = .starting
        Task {
            await syncToService()
            await service.startLocalServer()
        }
    }

    func stopServer() {
        tunnelManager.stop()
        Task { await service.stopLocalServer() }
    }

    /// Releases every cached upstream session. Called before the app quits so
    /// account sessions are not left occupying the single-session slot.
    func releaseSessionsOnExit() async {
        await service.releaseAllSessions()
    }

    // MARK: - 公网隧道

    var tunnelPublicURL: String? { tunnelSnapshot.activeURL }

    var tunnelRequiresInstall: Bool {
        if case .failed = tunnelSnapshot.state { return tunnelSnapshot.binaryPath == nil }
        return false
    }

    var isTunnelActive: Bool {
        if case .active = tunnelSnapshot.state { return true }
        return false
    }

    var apiKeyIsStrong: Bool {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.count >= 16 && key != "freebuff-default-key"
    }

    /// A per-install random key, long enough for the public-tunnel strength gate.
    static func generateAPIKey() -> String {
        let source = UUID().uuidString + UUID().uuidString + UUID().uuidString
        return String(source.filter { $0 != "-" })
    }

    func startTunnel() {
        guard apiKeyIsStrong else {
            showError("开启公网前，请先在设置页设置 ≥16 位的随机 API Key（不要使用默认 key）")
            route = .settings
            return
        }
        startServer()
        if namedTunnelEnabled {
            let name = tunnelNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
            let hostname = tunnelHostnameInput.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !name.isEmpty else {
                showError("请先填写隧道名称")
                return
            }
            guard !hostname.isEmpty, hostname.contains("."), !hostname.contains(" ") else {
                showError("请填写有效的固定域名（例如 api.example.com）")
                return
            }
            UserDefaults.standard.set(name, forKey: "tunnel.namedName")
            UserDefaults.standard.set(hostname, forKey: "tunnel.namedHostname")
            tunnelManager.start(targetPort: 8877, mode: .named(name: name, hostname: hostname))
            showInfo("正在建立固定域名隧道…")
        } else {
            tunnelManager.start(targetPort: 8877, mode: .quick)
            showInfo("正在建立公网隧道…")
        }
    }

    func stopTunnel() {
        tunnelManager.stop()
        showSuccess("公网隧道已关闭")
    }

    func refreshTunnelUsage() async {
        tunnelUsage = await service.tunnelUsageSnapshot()
    }

    func refreshActiveSessions() async {
        activeSessions = await service.activeSessions()
    }

    /// Releases one account's cached session, identified by its masked token
    /// (resolved to the full token from the configured pool). One account holds
    /// at most one session, so no model is needed.
    func releaseSession(maskedToken: String) async {
        guard let token = tokens.first(where: { AccountPool.maskedID(for: $0) == maskedToken }) else { return }
        await service.releaseSession(token: token)
        await refreshActiveSessions()
    }

    func loginCloudflare() {
        tunnelManager.loginToCloudflare()
        showInfo("已在浏览器打开 Cloudflare 授权页，完成授权后回到应用再次开启隧道")
    }

    func openAccessDashboard() {
        guard let url = URL(string: "https://one.dash.cloudflare.com/") else { return }
        NSWorkspace.shared.open(url)
    }

    func checkNamedTunnelAccess() {
        namedAccessState = .checking
        guard let publicURL = tunnelPublicURL, let url = URL(string: "\(publicURL)/healthz") else {
            namedAccessState = .unknown
            return
        }
        Task {
            do {
                let request = URLRequest(url: url, timeoutInterval: 8)
                let (_, response) = try await URLSession.shared.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                namedAccessState = code == 200 ? .unprotected : .protected
            } catch {
                namedAccessState = .unknown
            }
        }
    }

    func installCloudflared() {
        tunnelManager.installViaBrew()
        showInfo("正在安装 cloudflared（可能需要几分钟）…")
    }

    private func setPublicGate(_ enabled: Bool) {
        guard publicGateEnabled != enabled else { return }
        publicGateEnabled = enabled
        Task { await service.setPublicMode(enabled) }
    }

    @discardableResult
    func saveCredentials() -> Bool {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            showError("本地 API Key 不能为空")
            return false
        }
        guard !tokens.contains(key) else {
            showError("本地 API Key 不能与 Freebuff authToken 相同，请改用自定义 Key")
            return false
        }
        do {
            try keychain.save(key, account: "api-key")
            if tokens.isEmpty {
                try keychain.delete(account: "auth-token")
            } else {
                try keychain.saveTokens(tokens)
            }
            apiKeyWasAutoRotated = false
            showSuccess("凭据已保存到 macOS Keychain")
        } catch {
            showError(error.localizedDescription)
            return false
        }
        Task { await syncToService() }
        return true
    }

    /// Rotates the local API key to a fresh random value and persists it.
    /// Clients must be updated to the new key afterwards.
    func regenerateAPIKey() {
        apiKey = Self.generateAPIKey()
        if saveCredentials() {
            showSuccess("已重新生成 API Key，请同步更新客户端配置")
        }
    }

    // MARK: - 提示（带语义类别，驱动横幅配色）

    func showInfo(_ message: String) {
        notice = message
        noticeTone = .info
        noticeVersion += 1
    }

    func showSuccess(_ message: String) {
        notice = message
        noticeTone = .success
        noticeVersion += 1
    }

    func showError(_ message: String) {
        notice = message
        noticeTone = .error
        noticeVersion += 1
    }

    // MARK: - 一键配置 CLI 客户端

    var claudeSettingsPath: String { configWriter.claudeSettingsPath }
    var codexConfigPath: String { configWriter.codexConfigPath }
    var codexAuthPath: String { configWriter.codexAuthPath }

    /// The exact `~/.claude/settings.json` content the one-click button writes.
    var claudeSettingsSnippet: String {
        configWriter.claudeSettingsContent(apiKey: apiKey, model: claudeModel, smallFastModel: claudeSmallFastModel)
    }

    /// The exact `~/.codex/freebuff.config.toml` overlay (`codex -p freebuff`).
    var codexProfilePath: String { configWriter.codexProfilePath }
    var codexProfileSnippet: String {
        configWriter.codexProfileContent(apiKey: apiKey, model: codexModel, smallFastModel: codexSmallFastModel)
    }

    /// The exact `~/.codex/auth.json` content the one-click button writes.
    var codexAuthSnippet: String {
        configWriter.codexAuthContent(apiKey: apiKey)
    }

    var piModelsPath: String { configWriter.piModelsPath }
    var piSettingsPath: String { configWriter.piSettingsPath }
    var piProviderID: String { configWriter.piProviderID }

    /// The exact `~/.pi/agent/models.json` content the one-click button writes
    /// (a `freebuff` provider listing every available catalog model).
    var piModelsSnippet: String {
        configWriter.piModelsContent(apiKey: apiKey, models: ModelCatalog.sortedByGroup())
    }

    /// The exact `~/.pi/agent/settings.json` content the one-click button writes.
    var piSettingsSnippet: String {
        configWriter.piSettingsContent(model: piModel)
    }

    /// Fallback shell exports, for terminals that won't pick up the config files.
    var claudeExportCommand: String { configWriter.claudeExportCommand(apiKey: apiKey) }
    var codexExportCommand: String { configWriter.codexExportCommand(apiKey: apiKey) }

    /// One-click Claude Code: writes/merges `~/.claude/settings.json`.
    @discardableResult
    func configureClaudeCode() -> String {
        do {
            let message = try configWriter.writeClaudeSettings(apiKey: apiKey, model: claudeModel, smallFastModel: claudeSmallFastModel)
            showSuccess(message)
            return message
        } catch {
            let message = "配置 Claude Code 失败：\(error.localizedDescription)"
            showError(message)
            return message
        }
    }

    /// One-click Codex: writes/merges `~/.codex/config.toml` and `~/.codex/auth.json`.
    @discardableResult
    func configureCodex() -> String {
        do {
            let message = try configWriter.writeCodexConfig(apiKey: apiKey, model: codexModel, smallFastModel: codexSmallFastModel)
            showSuccess(message)
            return message
        } catch {
            let message = "配置 Codex 失败：\(error.localizedDescription)"
            showError(message)
            return message
        }
    }

    /// One-click Pi: writes/merges `~/.pi/agent/models.json` (Freebuff provider)
    /// and `~/.pi/agent/settings.json` (default provider/model).
    @discardableResult
    func configurePi() -> String {
        do {
            let message = try configWriter.writePiConfig(apiKey: apiKey, model: piModel, models: ModelCatalog.sortedByGroup())
            showSuccess(message)
            return message
        } catch {
            let message = "配置 Pi 失败：\(error.localizedDescription)"
            showError(message)
            return message
        }
    }

    /// Parses the paste field, merges valid tokens, persists and reconfigures the pool.
    func appendInputTokens() {
        let parsed = tokenInput
            .split { $0 == "," || $0 == "\n" || $0 == " " }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count > 8 }
        guard !parsed.isEmpty else {
            showError("没有找到有效 authToken")
            return
        }
        var seen = Set(tokens)
        var added = 0
        for token in parsed where seen.insert(token).inserted {
            tokens.append(token)
            added += 1
        }
        tokenInput = ""
        do {
            try keychain.saveTokens(tokens)
            showSuccess("已添加 \(added) 个账号（共 \(tokens.count) 个）")
        } catch {
            showError(error.localizedDescription)
        }
        Task { await syncToService() }
    }

    func removeToken(at index: Int) {
        guard tokens.indices.contains(index) else { return }
        let removed = tokens.remove(at: index)
        do {
            if tokens.isEmpty {
                try keychain.delete(account: "auth-token")
            } else {
                try keychain.saveTokens(tokens)
            }
            showSuccess("已移除账号 \(AccountPool.maskedID(for: removed))")
        } catch {
            showError(error.localizedDescription)
        }
        // 必须同步服务端账号池：否则被删账号仍参与轮询，综述计数也不会更新
        // （对齐 workers：每次请求都重新 parseAccounts，删除即时生效）。
        Task { await syncToService() }
    }

    func clearTokens() {
        tokens.removeAll()
        do {
            try keychain.delete(account: "auth-token")
            showSuccess("已清空全部账号")
        } catch {
            showError(error.localizedDescription)
        }
        Task { await syncToService() }
    }

    func refreshAccounts() {
        Task { await refreshAccountState() }
    }

    /// 按号主动刷新 premium 额度（只读 /api/v1/usage，不消耗额度；防重入）。
    func refreshPremiumQuotas() {
        guard !isRefreshingQuotas else { return }
        isRefreshingQuotas = true
        Task {
            premiumQuotas = await service.refreshPremiumQuotas()
            isRefreshingQuotas = false
        }
    }

    // MARK: - 模型目录刷新（对齐 workers 动态模型注册表）

    /// 刷新模型目录（手动按钮路径），失败记录用于自动退避。
    func refreshModelCatalog() {
        guard modelCatalogState != .refreshing else { return }
        Task { @MainActor in await pollModelCatalog(manual: true) }
    }

    /// 模型目录自动轮询间隔：正常 6 小时，连续失败翻倍退避。
    var catalogRefreshInterval: Duration {
        var attempts = Self.catalogPollBaseSeconds
        let factor = min(catalogRefreshFailures, 3)
        for _ in 0..<factor { attempts *= 2 }
        return .seconds(min(attempts, Self.catalogPollMaxBackoff))
    }

    /// 目录已过期（上次成功较早）或从未成功 / 上次刷新失败，需要重新拉取。
    var modelCatalogIsStale: Bool {
        guard case .success(let date) = modelCatalogState else { return true }
        return Date().timeIntervalSince(date) > 300
    }

    /// 单次模型目录刷新，记录失败状态供自动轮询退避。
    /// 拉取失败不影响业务：目录保留旧缓存或内置基线。
    /// 手动触发（`manual: true`）时用 notice 汇报与 freebuff CLI 分组
    /// （Unlimited / Premium）的同步结果；后台自动轮询保持静默。
    @MainActor
    func pollModelCatalog(manual: Bool = false) async {
        guard modelCatalogState != .refreshing else { return }
        modelCatalogState = .refreshing
        do {
            let models = try await service.refreshModelCatalog()
            modelCatalogState = .success(Date())
            catalogRefreshFailures = 0
            guard manual else { return }
            let unlimited = models.filter { $0.group == "unlimited" }.count
            let premium = models.count - unlimited
            showSuccess("已同步 freebuff CLI 模型分组：Unlimited \(unlimited) 个 · Premium \(premium) 个")
        } catch {
            modelCatalogState = .failed(error.localizedDescription)
            catalogRefreshFailures += 1
            if manual {
                showError("模型分组同步失败：\(error.localizedDescription)（继续使用当前目录）")
            }
        }
    }

    func importCredentials() {
        let panel = NSOpenPanel()
        panel.title = "导入 Freebuff 凭据"
        panel.message = "选择旧版 freebuff_credentials.json；token 只会写入 Keychain，不会显示或记录。"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let securityScoped = url.startAccessingSecurityScopedResource()
        defer { if securityScoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let imported = try keychain.importTokens(from: url)
            try keychain.addTokens(imported)
            tokens = try keychain.readTokens()
            tokenInput = ""
            showSuccess("已导入并合并 \(imported.count) 个账号（共 \(tokens.count) 个）")
        } catch {
            showError("凭据导入失败：\(error.localizedDescription)")
        }
        Task { await syncToService() }
    }

    func refreshAccountUsage() {
        Task { await refreshAccountUsageState() }
    }

    // MARK: - 账号 / 用量单次刷新（防并发）

    /// 单次账号状态 + 用量刷新，带并发保护：若上一轮仍在进行则直接跳过。
    /// 菜单栏、用量页和账号页都会触发刷新，这里确保同一时刻只有一轮在跑，
    /// 避免固定间隔 polling 在慢网络 / 高频入口下互相叠加。
    @MainActor
    func refreshAccountsNow() async {
        guard !accountRefreshInFlight else { return }
        accountRefreshInFlight = true
        defer { accountRefreshInFlight = false }
        await refreshAccountState()
        await refreshAccountUsageState()
    }

    @MainActor
    private func syncToService() async {
        await service.configure(apiKey: apiKey, tokens: tokens)
        await refreshAccountState()
        await refreshAccountUsageState()
    }

    @MainActor
    private func refreshAccountState() async {
        accountStatus = await service.accountPoolStatus()
        accountDetails = await service.accountDetails()
    }

    @MainActor
    private func refreshAccountUsageState() async {
        accountUsage = await service.accountUsageSnapshot()
        premiumQuotas = await service.premiumQuotaSnapshot()
        peakStatus = await service.peakStatusSnapshot()
    }

    // MARK: - 模型中心：Freebucks 派生

    /// 观测到 Freebucks 计费的账号（逐号展示与单价聚合用）。
    var freebucksAccounts: [AccountUsageEntry] {
        accountUsage.filter { $0.freebucksBalance != nil || $0.freebucksDailyRemaining != nil }
    }

    /// 是否已有账号观测到 Freebucks；旧计费（未进入灰度）时为 false。
    var hasFreebucksData: Bool { !freebucksAccounts.isEmpty }

    /// 模型当前会话单价（跨账号取最小值，与健康检查 billing 口径一致）；
    /// 未计价（不在 meter 上）返回 nil。
    func freebucksPrice(for modelID: String) -> Double? {
        freebucksAccounts.compactMap { $0.freebucksPrices[modelID] }.min()
    }

    /// 按各账号当前余额可开的会话总数；免额度账号返回 nil（= 不限）。
    /// 未计价或无观测数据返回 nil。
    func freebucksAffordableSessions(for modelID: String) -> Int? {
        guard let price = freebucksPrice(for: modelID), price > 0 else { return nil }
        var total = 0.0
        for entry in freebucksAccounts where entry.freebucksPrices[modelID] != nil {
            if entry.freebucksQuotaExempt { return nil }
            total += ((entry.freebucksBalance ?? 0) / price).rounded(.down)
        }
        return Int(total)
    }

    // MARK: - 共享轮询（AppModel 单一驱动）

    /// 主窗口与菜单栏按“界面可见”引用计数共享一个轮询 Task：任一界面可见时
    /// 保持运行，全部关闭即停止。页面不再各自维护 while 循环，同一份数据不会
    /// 被主窗口 + 菜单栏多路重复拉取。
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var pollHolders = 0
    /// 上次模型目录轮询尝试时间（成功/失败都记录，驱动 6h / 失败翻倍退避）。
    @ObservationIgnored private var lastCatalogPollAt = Date.distantPast

    // MARK: - 菜单栏实时速度采样

    /// 菜单栏常驻的实时吞吐采样 Task：独立于共享轮询（共享轮询只在前台
    /// 窗口/弹层可见时运行），保证菜单栏标签上的速度始终在更新。
    @ObservationIgnored private var speedSamplerTask: Task<Void, Never>?
    @ObservationIgnored private var lastSampledTotalBytes: Int64 = 0
    @ObservationIgnored private var lastSampledAt = Date.distantPast

    /// 启动常驻采样：每 1s 拉一次本地用量账本，用总字节增量算瞬时速度。
    /// 本地读取（无网络），频率低，对 CPU/内存影响可忽略。
    private func startSpeedSampler() {
        guard speedSamplerTask == nil else { return }
        speedSamplerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let usage = await self.service.accountUsageSnapshot()
                let total = usage.reduce(Int64(0)) { $0 + $1.totalBytes }
                let now = Date()
                let dt = now.timeIntervalSince(self.lastSampledAt)
                if self.lastSampledAt != .distantPast, dt > 0 {
                    let delta = total - self.lastSampledTotalBytes
                    self.realtimeBytesPerSecond = delta > 0 ? Double(delta) / dt : 0
                }
                self.lastSampledTotalBytes = total
                self.lastSampledAt = now
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// 界面可见时调用（幂等）：引用计数 +1，首个持有者启动共享轮询。
    func startPolling() {
        pollHolders += 1
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            guard let self else { return }
            // 启动即先刷一轮，让刚打开的界面立即拿到新鲜数据。
            await self.refreshAccountsNow()
            await self.refreshActiveSessions()
            await self.refreshTunnelUsage()
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                tick += 1
                // 账号/用量与会话 3s、隧道 2s；模型目录 30s 检查一次是否到期。
                if tick % 3 == 0 {
                    await self.refreshAccountsNow()
                    await self.refreshActiveSessions()
                }
                if tick % 2 == 0 {
                    await self.refreshTunnelUsage()
                }
                if tick % 30 == 0 {
                    await self.pollModelCatalogIfDue()
                }
            }
        }
    }

    /// 界面关闭时调用：引用计数归零才真正停止共享轮询。
    func stopPolling() {
        pollHolders = max(0, pollHolders - 1)
        if pollHolders == 0 {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    /// 模型目录轮询（带退避节流）：目录过期且距上次尝试已超过
    /// catalogRefreshInterval（成功 6h、失败翻倍）才真正拉取。
    func pollModelCatalogIfDue() async {
        guard modelCatalogIsStale else { return }
        let intervalSeconds = catalogRefreshInterval.components.seconds
        guard Date().timeIntervalSince(lastCatalogPollAt) >= TimeInterval(intervalSeconds) else { return }
        lastCatalogPollAt = Date()
        await pollModelCatalog()
    }
}
