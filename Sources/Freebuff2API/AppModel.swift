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
    var selectedModel = ModelCatalog.local[0].id
    var apiKey: String
    var tokenInput = ""
    var tokens: [String]
    var accountDetails: [AccountDetail] = []
    var activeSessions: [ActiveSessionInfo] = []
    var accountUsage: [AccountUsageEntry] = []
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

    /// Releases one cached session, identified by its masked token (resolved to
    /// the full token from the configured pool) and model.
    func releaseSession(maskedToken: String, model: String) async {
        guard let token = tokens.first(where: { AccountPool.maskedID(for: $0) == maskedToken }) else { return }
        await service.releaseSession(token: token, model: model)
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
        configWriter.claudeSettingsContent(apiKey: apiKey, model: selectedModel)
    }

    /// The exact `~/.codex/config.toml` content the one-click button writes.
    var codexConfigSnippet: String {
        configWriter.codexConfigContent(apiKey: apiKey, model: selectedModel)
    }

    /// The exact `~/.codex/auth.json` content the one-click button writes.
    var codexAuthSnippet: String {
        configWriter.codexAuthContent(apiKey: apiKey)
    }

    /// Fallback shell exports, for terminals that won't pick up the config files.
    var claudeExportCommand: String { configWriter.claudeExportCommand(apiKey: apiKey) }
    var codexExportCommand: String { configWriter.codexExportCommand(apiKey: apiKey) }

    /// One-click Claude Code: writes/merges `~/.claude/settings.json`.
    @discardableResult
    func configureClaudeCode() -> String {
        do {
            let message = try configWriter.writeClaudeSettings(apiKey: apiKey, model: selectedModel)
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
            let message = try configWriter.writeCodexConfig(apiKey: apiKey, model: selectedModel)
            notice = message
            return message
        } catch {
            let message = "配置 Codex 失败：\(error.localizedDescription)"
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
        Task { await refreshAccountState() }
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
        Task { await refreshAccountState() }
    }

    func clearTokens() {
        tokens.removeAll()
        do {
            try keychain.delete(account: "auth-token")
            notice = "已清空全部账号"
        } catch {
            notice = error.localizedDescription
        }
        Task { await refreshAccountState() }
    }

    func refreshAccounts() {
        Task { await refreshAccountState() }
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
        Task { await refreshAccountState() }
    }

    func refreshAccountUsage() {
        Task { await refreshAccountUsageState() }
    }

    /// Re-fetches the model catalog from the upstream repo and swaps it in.
    func refreshModelCatalog() {
        guard modelCatalogState != .refreshing else { return }
        modelCatalogState = .refreshing
        Task {
            do {
                _ = try await service.refreshModelCatalog()
                modelCatalogState = .success(Date())
            } catch {
                modelCatalogState = .failed(error.localizedDescription)
            }
        }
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
    }
}
