import Foundation
import AppKit
import Observation
import UniformTypeIdentifiers
import FreebuffCore

@MainActor
@Observable
final class AppModel {
    enum Route: Hashable {
        case usage
        case guide
        case models
        case accounts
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
    var notice = ""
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
            notice = "检测到本地 API Key 与 authToken 相同，已自动更换为新的随机 Key"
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
            notice = "开启公网前，请先在设置页设置 ≥16 位的随机 API Key（不要使用默认 key）"
            route = .settings
            return
        }
        startServer()
        if namedTunnelEnabled {
            let name = tunnelNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
            let hostname = tunnelHostnameInput.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !name.isEmpty else {
                notice = "请先填写隧道名称"
                return
            }
            guard !hostname.isEmpty, hostname.contains("."), !hostname.contains(" ") else {
                notice = "请填写有效的固定域名（例如 api.example.com）"
                return
            }
            UserDefaults.standard.set(name, forKey: "tunnel.namedName")
            UserDefaults.standard.set(hostname, forKey: "tunnel.namedHostname")
            tunnelManager.start(targetPort: 8877, mode: .named(name: name, hostname: hostname))
            notice = "正在建立固定域名隧道…"
        } else {
            tunnelManager.start(targetPort: 8877, mode: .quick)
            notice = "正在建立公网隧道…"
        }
    }

    func stopTunnel() {
        tunnelManager.stop()
        notice = "公网隧道已关闭"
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
        notice = "已在浏览器打开 Cloudflare 授权页，完成授权后回到应用再次开启隧道"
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
        notice = "正在安装 cloudflared（可能需要几分钟）…"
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
            notice = "本地 API Key 不能为空"
            return false
        }
        guard !tokens.contains(key) else {
            notice = "本地 API Key 不能与 Freebuff authToken 相同，请改用自定义 Key"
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
            notice = "凭据已保存到 macOS Keychain"
        } catch {
            notice = error.localizedDescription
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
            notice = "已重新生成 API Key，请同步更新客户端配置"
        }
    }

    // MARK: - 一键配置 CLI 客户端

    var claudeSettingsPath: String { configWriter.claudeSettingsPath }
    var codexConfigPath: String { configWriter.codexConfigPath }
    var codexAuthPath: String { configWriter.codexAuthPath }

    /// The exact `~/.claude/settings.json` content the one-click button writes.
    var claudeSettingsSnippet: String {
        configWriter.claudeSettingsContent(apiKey: apiKey, model: claudeModel, smallFastModel: claudeSmallFastModel)
    }

    /// The exact `~/.codex/config.toml` content the one-click button writes.
    var codexConfigSnippet: String {
        configWriter.codexConfigContent(apiKey: apiKey, model: codexModel, smallFastModel: codexSmallFastModel)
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
            notice = message
            return message
        } catch {
            let message = "配置 Claude Code 失败：\(error.localizedDescription)"
            notice = message
            return message
        }
    }

    /// One-click Codex: writes/merges `~/.codex/config.toml` and `~/.codex/auth.json`.
    @discardableResult
    func configureCodex() -> String {
        do {
            let message = try configWriter.writeCodexConfig(apiKey: apiKey, model: codexModel, smallFastModel: codexSmallFastModel)
            notice = message
            return message
        } catch {
            let message = "配置 Codex 失败：\(error.localizedDescription)"
            notice = message
            return message
        }
    }

    /// One-click Pi: writes/merges `~/.pi/agent/models.json` (Freebuff provider)
    /// and `~/.pi/agent/settings.json` (default provider/model).
    @discardableResult
    func configurePi() -> String {
        do {
            let message = try configWriter.writePiConfig(apiKey: apiKey, model: piModel, models: ModelCatalog.sortedByGroup())
            notice = message
            return message
        } catch {
            let message = "配置 Pi 失败：\(error.localizedDescription)"
            notice = message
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
            notice = "没有找到有效 authToken"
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
            notice = "已添加 \(added) 个账号（共 \(tokens.count) 个）"
        } catch {
            notice = error.localizedDescription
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
            notice = "已移除账号 \(AccountPool.maskedID(for: removed))"
        } catch {
            notice = error.localizedDescription
        }
        // 必须同步服务端账号池：否则被删账号仍参与轮询，综述计数也不会更新
        // （对齐 workers：每次请求都重新 parseAccounts，删除即时生效）。
        Task { await syncToService() }
    }

    func clearTokens() {
        tokens.removeAll()
        do {
            try keychain.delete(account: "auth-token")
            notice = "已清空全部账号"
        } catch {
            notice = error.localizedDescription
        }
        Task { await syncToService() }
    }

    func refreshAccounts() {
        Task { await refreshAccountState() }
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
        for step in 0..<factor { attempts *= 2 }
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
            notice = "已同步 freebuff CLI 模型分组：Unlimited \(unlimited) 个 · Premium \(premium) 个"
        } catch {
            modelCatalogState = .failed(error.localizedDescription)
            catalogRefreshFailures += 1
            if manual {
                notice = "模型分组同步失败：\(error.localizedDescription)（继续使用当前目录）"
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
            notice = "已导入并合并 \(imported.count) 个账号（共 \(tokens.count) 个）"
        } catch {
            notice = "凭据导入失败：\(error.localizedDescription)"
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
    }
}
