import Foundation

/// Generates and writes one-click client configuration files so CLI tools
/// (Claude Code, Codex) talk to the local Freebuff bridge without manual setup.
///
/// Existing files are merged rather than clobbered: `settings.json` and
/// `auth.json` are deep-merged, `config.toml` keeps every unrelated table, and
/// any existing file is backed up next to itself as `*.freebuff-backup` before
/// it is touched. The home directory is injectable so tests can run against a
/// sandbox instead of the real `~`.
public struct ClientConfigWriter: Sendable {
    public let homeDirectory: URL
    public let baseURL: String
    public let codexEnvVar: String

    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        baseURL: String = "http://127.0.0.1:8877/v1",
        codexEnvVar: String = "FREE2API_KEY"
    ) {
        self.homeDirectory = homeDirectory
        self.baseURL = baseURL
        self.codexEnvVar = codexEnvVar
    }

    // MARK: - Paths

    public var anthropicBaseURL: String {
        baseURL.hasSuffix("/v1") ? String(baseURL.dropLast(3)) : baseURL
    }

    public var claudeSettingsPath: String { "~/.claude/settings.json" }
    public var codexConfigPath: String { "~/.codex/config.toml" }
    public var codexAuthPath: String { "~/.codex/auth.json" }
    public var codexEnvVarName: String { codexEnvVar }

    private var claudeSettingsURL: URL { homeDirectory.appendingPathComponent(".claude/settings.json") }
    private var codexConfigURL: URL { homeDirectory.appendingPathComponent(".codex/config.toml") }
    private var codexAuthURL: URL { homeDirectory.appendingPathComponent(".codex/auth.json") }

    // MARK: - Claude Code

    /// The merged `~/.claude/settings.json` content: the `env` block is updated
    /// with the local bridge settings while every other key (permissions, hooks,
    /// existing env vars) is preserved. `smallFastModel` is the lightweight model
    /// Claude Code uses for background tasks (file summaries, subagents, …);
    /// when omitted it falls back to the main `model`.
    public func claudeSettingsContent(apiKey: String, model: String, smallFastModel: String? = nil) -> String {
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: claudeSettingsURL),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            root = object
        }
        var env = root["env"] as? [String: String] ?? [:]
        env["ANTHROPIC_BASE_URL"] = anthropicBaseURL
        env["ANTHROPIC_AUTH_TOKEN"] = apiKey
        env["ANTHROPIC_MODEL"] = model
        env["ANTHROPIC_SMALL_FAST_MODEL"] = smallFastModel ?? model
        root["env"] = env
        return Self.prettyJSON(root)
    }

    /// Writes `~/.claude/settings.json` (merged), returning a short summary.
    @discardableResult
    public func writeClaudeSettings(apiKey: String, model: String, smallFastModel: String? = nil) throws -> String {
        let url = claudeSettingsURL
        let existed = FileManager.default.fileExists(atPath: url.path)
        try Self.backupIfNeeded(url)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try claudeSettingsContent(apiKey: apiKey, model: model, smallFastModel: smallFastModel).write(to: url, atomically: true, encoding: .utf8)
        return existed
            ? "已更新 \(claudeSettingsPath)（原有配置已合并，原文件备份于同目录 *.freebuff-backup）"
            : "已创建 \(claudeSettingsPath)，重启终端后运行 claude 即可"
    }

    /// Command that exports the local key as the env var Claude Code uses.
    public func claudeExportCommand(apiKey: String) -> String {
        "export ANTHROPIC_AUTH_TOKEN=\"\(apiKey)\""
    }

    // MARK: - Codex

    /// The merged `~/.codex/config.toml` content. Every previous Freebuff
    /// fragment — top-level `model` / `model_small_fast` / `model_provider` /
    /// `model_reasoning_effort` assignments, capability comments, and the
    /// `[model_providers.freebuff]` table — is replaced with the current values
    /// no matter where it landed in the file (TOML tables stay open until the
    /// next header, so a fragment appended after the last table ends up *inside*
    /// it; those copies must be removed too or Codex fails with a duplicate-key
    /// error). The user's own unrelated content is preserved.
    ///
    /// `smallFastModel` (optional) is the lightweight model Codex uses for
    /// background tasks; it is emitted as `model_small_fast` only when set.
    ///
    /// The local API key is embedded directly in the provider as
    /// `experimental_bearer_token` (same mechanism the stock Codex config uses)
    /// rather than an `env_key`: Codex only reads `env_key` from the process
    /// environment and does not fall back to `~/.codex/auth.json`, so relying on
    /// it would fail with "Missing environment variable".
    public func codexConfigContent(apiKey: String, model: String, smallFastModel: String? = nil) -> String {
        let descriptor = ModelCatalog.local.first { $0.id == model }
        var existing = (try? String(contentsOf: codexConfigURL, encoding: .utf8)) ?? ""
        existing = Self.stripTopLevelAssignments(existing, keys: ["model", "model_small_fast", "model_provider", "model_reasoning_effort"])
        existing = Self.stripManagedFreebuff(existing)
        existing = Self.stripTable(existing, named: "model_providers.freebuff")
        existing = existing.trimmingCharacters(in: .whitespacesAndNewlines)

        // Top-level keys are emitted BEFORE any table header so they are never
        // parsed into a table; the provider table goes at the very end.
        var result = "# --- Freebuff 一键配置（freebuff2api 生成）---\n"
        if let descriptor {
            result += "# 模型能力：\(descriptor.groupLabel) · streaming · reasoning_efforts="
            result += descriptor.reasoningEfforts.isEmpty
                ? "不限\n"
                : "\(descriptor.reasoningEfforts.joined(separator: "/"))\n"
        }
        result += "model = \"\(model)\"\n"
        if let smallFastModel, !smallFastModel.isEmpty {
            result += "model_small_fast = \"\(smallFastModel)\"\n"
        }
        result += "model_provider = \"freebuff\"\n"
        if let descriptor, !descriptor.reasoningEfforts.isEmpty {
            result += "model_reasoning_effort = \"\(Self.defaultReasoningEffort(for: descriptor))\"\n"
        }
        result += "\n"
        if !existing.isEmpty {
            result += existing + "\n\n"
        }
        result += """
        [model_providers.freebuff]
        name = "Freebuff"
        base_url = "\(baseURL)"
        experimental_bearer_token = "\(apiKey)"
        wire_api = "responses"
        """
        return result
    }

    /// A sensible default reasoning effort for a model: the second-highest
    /// rung it exposes (quality without always paying for `max`), or its only
    /// rung when it exposes just one.
    public static func defaultReasoningEffort(for descriptor: ModelDescriptor) -> String {
        let efforts = descriptor.reasoningEfforts
        guard !efforts.isEmpty else { return "" }
        if efforts.count >= 2 { return efforts[efforts.count - 2] }
        return efforts[0]
    }

    /// The merged `~/.codex/auth.json` content: the API key is stored under the
    /// provider's `env_key` name inside `api_keys` (plus the legacy flat key for
    /// older Codex builds), leaving any existing ChatGPT/API credentials intact.
    public func codexAuthContent(apiKey: String) -> String {
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: codexAuthURL),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            root = object
        }
        var apiKeys = root["api_keys"] as? [String: String] ?? [:]
        apiKeys[codexEnvVar] = apiKey
        root["api_keys"] = apiKeys
        root[codexEnvVar] = apiKey // legacy flat credential entry
        return Self.prettyJSON(root)
    }

    /// Writes `~/.codex/config.toml` (merged) and mirrors the key into
    /// `~/.codex/auth.json`, returning a short summary.
    @discardableResult
    public func writeCodexConfig(apiKey: String, model: String, smallFastModel: String? = nil) throws -> String {
        let configURL = codexConfigURL
        let existed = FileManager.default.fileExists(atPath: configURL.path)
        try Self.backupIfNeeded(configURL)
        try Self.backupIfNeeded(codexAuthURL)
        try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try codexConfigContent(apiKey: apiKey, model: model, smallFastModel: smallFastModel).write(to: configURL, atomically: true, encoding: .utf8)
        try codexAuthContent(apiKey: apiKey).write(to: codexAuthURL, atomically: true, encoding: .utf8)
        return existed
            ? "已更新 \(codexConfigPath)（Key 已写入 provider 配置，无需环境变量；原文件备份于同目录 *.freebuff-backup），重新打开终端后运行 codex"
            : "已创建 \(codexConfigPath)（Key 已写入 provider 配置，无需环境变量），重新打开终端后运行 codex"
    }

    /// Fallback command exporting the key as the provider's env var, for Codex
    /// versions that do not read `auth.json` for custom providers.
    public func codexExportCommand(apiKey: String) -> String {
        "export \(codexEnvVar)=\"\(apiKey)\""
    }

    // MARK: - Pi

    /// Paths used by the Pi coding agent (`@earendil-works/pi-coding-agent`).
    public var piModelsPath: String { "~/.pi/agent/models.json" }
    public var piSettingsPath: String { "~/.pi/agent/settings.json" }

    /// The Pi provider identifier registered in `models.json`. The one-click
    /// writer owns the whole `freebuff` provider block, so re-runs stay
    /// idempotent and never duplicate it.
    public var piProviderID: String { "freebuff" }

    private var piModelsURL: URL { homeDirectory.appendingPathComponent(".pi/agent/models.json") }
    private var piSettingsURL: URL { homeDirectory.appendingPathComponent(".pi/agent/settings.json") }

    /// The merged `~/.pi/agent/models.json` content. A `freebuff` provider
    /// (OpenAI Chat Completions against the local bridge) replaces the previous
    /// Freebuff block while every other provider the user defined is preserved.
    ///
    /// Only `id` is required per model; a non-empty display name and the
    /// reasoning capability are attached so `/model` shows useful labels and
    /// Pi only passes thinking/`reasoning_effort` params to models that accept
    /// them. `authHeader: true` makes Pi send `Authorization: Bearer <apiKey>`
    /// on every request — the same auth scheme the local bridge expects. The
    /// local API key is a per-install random key (never a Freebuff authToken),
    /// stored the same way the Codex provider embeds it in `config.toml`.
    public func piModelsContent(apiKey: String, models: [ModelDescriptor] = ModelCatalog.sortedByGroup()) -> String {
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: piModelsURL),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            root = object
        }
        var providers = root["providers"] as? [String: Any] ?? [:]
        let entries = models.map { model -> [String: Any] in
            var entry: [String: Any] = ["id": model.id]
            if let displayName = model.displayName, !displayName.isEmpty {
                // 模型名带上权限档位（对齐 freebuff CLI 的 Unlimited / Premium 分组）。
                entry["name"] = "\(displayName) · \(model.groupLabel)"
            }
            entry["reasoning"] = !model.reasoningEfforts.isEmpty
            return entry
        }
        providers[piProviderID] = [
            "name": "Freebuff",
            "baseUrl": baseURL,
            "api": "openai-completions",
            "apiKey": apiKey,
            "authHeader": true,
            "models": entries,
        ]
        root["providers"] = providers
        return Self.prettyJSON(root)
    }

    /// The merged `~/.pi/agent/settings.json`: the startup provider is pointed
    /// at the Freebuff bridge and the startup model is set to the selection.
    /// Any existing settings (theme, compaction, packages, …) are preserved.
    public func piSettingsContent(model: String, provider: String? = nil) -> String {
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: piSettingsURL),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            root = object
        }
        root["defaultProvider"] = provider ?? piProviderID
        root["defaultModel"] = model
        return Self.prettyJSON(root)
    }

    /// Writes `~/.pi/agent/models.json` (merged provider list) and
    /// `~/.pi/agent/settings.json` (merged defaults), returning a short summary.
    @discardableResult
    public func writePiConfig(apiKey: String, model: String, models: [ModelDescriptor] = ModelCatalog.sortedByGroup()) throws -> String {
        let modelsURL = piModelsURL
        let existed = FileManager.default.fileExists(atPath: modelsURL.path)
        try Self.backupIfNeeded(modelsURL)
        try Self.backupIfNeeded(piSettingsURL)
        try FileManager.default.createDirectory(at: modelsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try piModelsContent(apiKey: apiKey, models: models).write(to: modelsURL, atomically: true, encoding: .utf8)
        try piSettingsContent(model: model).write(to: piSettingsURL, atomically: true, encoding: .utf8)
        return existed
            ? "已更新 \(piModelsPath) 与 \(piSettingsPath)（原有 provider 与设置已合并，原文件备份于同目录 *.freebuff-backup），重新打开终端后运行 pi"
            : "已创建 \(piModelsPath) 与 \(piSettingsPath)（默认 provider 已指向本地 Freebuff），重新打开终端后运行 pi"
    }

    // MARK: - Helpers

    private static func prettyJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func backupIfNeeded(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let backup = URL(fileURLWithPath: url.path + ".freebuff-backup")
        try? FileManager.default.removeItem(at: backup)
        try FileManager.default.copyItem(at: url, to: backup)
    }

    /// Removes top-level `key = ...` assignments (duplicate keys are a TOML
    /// parse error), leaving assignments nested inside tables untouched.
    private static func stripTopLevelAssignments(_ text: String, keys: Set<String>) -> String {
        var inTable = false
        return text.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                inTable = true
                return true
            }
            if inTable { return true }
            for key in keys where trimmed.hasPrefix("\(key) =") || trimmed == key {
                return false
            }
            return true
        }.joined(separator: "\n")
    }

    /// Removes every fragment the one-click writer previously appended — marker
    /// comments, capability comments, and the three assignments belonging to a
    /// Freebuff block — regardless of position. A previous run could place the
    /// block inside an already-open table, so the assignments are matched by
    /// proximity to the marker rather than by TOML table scope.
    private static func stripManagedFreebuff(_ text: String) -> String {
        let marker = "# --- Freebuff 一键配置（freebuff2api 生成）---"
        var inBlock = false
        return text.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == marker {
                inBlock = true
                return false
            }
            if inBlock {
                let isBlockContent =
                    trimmed.hasPrefix("# 模型能力：")
                    || trimmed.hasPrefix("model = ")
                    || trimmed.hasPrefix("model_small_fast = ")
                    || trimmed.hasPrefix("model_provider = ")
                    || trimmed.hasPrefix("model_reasoning_effort = ")
                    || trimmed.isEmpty
                if isBlockContent { return false }
                // Any other line ends the managed block.
                inBlock = false
                return true
            }
            return true
        }.joined(separator: "\n")
    }

    /// Removes the `[<name>]` table block (header through the next header).
    private static func stripTable(_ text: String, named name: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let start = lines.firstIndex(where: { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed == "[\(name)]" || trimmed == "[[\(name)]]"
        }) else { return text }

        var end = lines.count
        for index in (start + 1)..<lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                end = index
                break
            }
        }
        var kept = lines[..<start].joined(separator: "\n")
        if !kept.isEmpty { kept += "\n" }
        kept += lines[end...].joined(separator: "\n")
        return kept
    }
}
