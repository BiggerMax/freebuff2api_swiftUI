import Foundation
import Testing
@testable import FreebuffCore

struct ClientConfigWriterTests {
    private func makeSandbox() throws -> (ClientConfigWriter, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ccw-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let writer = ClientConfigWriter(homeDirectory: dir)
        return (writer, dir)
    }

    private func cleanup(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }

    @Test
    func writesClaudeSettingsWithEnvBlock() throws {
        let (writer, dir) = try makeSandbox()
        defer { cleanup(dir) }

        _ = try writer.writeClaudeSettings(apiKey: "test-key", model: "mimo/mimo-v2.5")

        let url = dir.appendingPathComponent(".claude/settings.json")
        #expect(FileManager.default.fileExists(atPath: url.path))
        let data = try Data(contentsOf: url)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let env = try #require(object["env"] as? [String: String])
        #expect(env["ANTHROPIC_AUTH_TOKEN"] == "test-key")
        #expect(env["ANTHROPIC_BASE_URL"] == "http://127.0.0.1:8877")
        #expect(env["ANTHROPIC_MODEL"] == "mimo/mimo-v2.5")
        #expect(env["ANTHROPIC_SMALL_FAST_MODEL"] == "mimo/mimo-v2.5")
    }

    @Test
    func claudeSettingsWritesSeparateSmallFastModel() throws {
        let (writer, dir) = try makeSandbox()
        defer { cleanup(dir) }

        _ = try writer.writeClaudeSettings(
            apiKey: "test-key",
            model: "z-ai/glm-5.3-flash",
            smallFastModel: "mimo/mimo-v2.5"
        )

        let url = dir.appendingPathComponent(".claude/settings.json")
        let data = try Data(contentsOf: url)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let env = try #require(object["env"] as? [String: String])
        #expect(env["ANTHROPIC_MODEL"] == "z-ai/glm-5.3-flash")
        #expect(env["ANTHROPIC_SMALL_FAST_MODEL"] == "mimo/mimo-v2.5")
    }

    @Test
    func claudeSettingsMergePreservesExistingContent() throws {
        let (writer, dir) = try makeSandbox()
        defer { cleanup(dir) }

        let url = dir.appendingPathComponent(".claude/settings.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try """
        {
          "permissions": { "allow": ["Bash(npm test)"] },
          "env": { "MY_VAR": "keep-me", "ANTHROPIC_AUTH_TOKEN": "old-token" }
        }
        """.write(to: url, atomically: true, encoding: .utf8)

        _ = try writer.writeClaudeSettings(apiKey: "new-key", model: "mimo/mimo-v2.5")

        let data = try Data(contentsOf: url)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let env = try #require(object["env"] as? [String: String])
        #expect(env["MY_VAR"] == "keep-me")
        #expect(env["ANTHROPIC_AUTH_TOKEN"] == "new-key")
        #expect(object["permissions"] != nil)
        // The original file must be preserved as a backup.
        #expect(FileManager.default.fileExists(atPath: url.path + ".freebuff-backup"))
    }

    @Test
    func writesCodexConfigAndAuth() throws {
        let (writer, dir) = try makeSandbox()
        defer { cleanup(dir) }

        _ = try writer.writeCodexConfig(apiKey: "codex-key", model: "openai/gpt-5.6-luna")

        let configURL = dir.appendingPathComponent(".codex/config.toml")
        #expect(FileManager.default.fileExists(atPath: configURL.path))
        let config = try String(contentsOf: configURL, encoding: .utf8)
        #expect(config.contains("model = \"openai/gpt-5.6-luna\""))
        #expect(config.contains("model_provider = \"freebuff\""))
        #expect(config.contains("[model_providers.freebuff]"))
        #expect(config.contains("base_url = \"http://127.0.0.1:8877/v1\""))
        // The key is embedded in the provider (no env var required).
        #expect(config.contains("experimental_bearer_token = \"codex-key\""))
        #expect(!config.contains("env_key"))
        #expect(config.contains("wire_api = \"responses\""))
        // Reasoning capability is advertised and pinned for restricted models.
        #expect(config.contains("model_reasoning_effort = \"high\""))
        #expect(config.contains("# 模型能力：Premium · streaming · reasoning_efforts=low/medium/high/max"))

        let authURL = dir.appendingPathComponent(".codex/auth.json")
        #expect(FileManager.default.fileExists(atPath: authURL.path))
        let authData = try Data(contentsOf: authURL)
        let authObject = try #require(try JSONSerialization.jsonObject(with: authData) as? [String: Any])
        let apiKeys = try #require(authObject["api_keys"] as? [String: String])
        #expect(apiKeys["FREE2API_KEY"] == "codex-key")
        #expect(authObject["FREE2API_KEY"] as? String == "codex-key")
    }

    @Test
    func codexConfigMergeReplacesPreviousProviderAndModel() throws {
        let (writer, dir) = try makeSandbox()
        defer { cleanup(dir) }

        let configURL = dir.appendingPathComponent(".codex/config.toml")
        try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try """
        model = "gpt-5.5"
        model_provider = "openai"

        [model_providers.openai]
        name = "OpenAI"
        base_url = "https://api.openai.com/v1"
        """.write(to: configURL, atomically: true, encoding: .utf8)

        _ = try writer.writeCodexConfig(apiKey: "k", model: "mimo/mimo-v2.5")

        let config = try String(contentsOf: configURL, encoding: .utf8)
        #expect(config.contains("model = \"mimo/mimo-v2.5\""))
        #expect(config.contains("model_provider = \"freebuff\""))
        #expect(config.contains("[model_providers.freebuff]"))
        // The previous provider table is kept, its selection replaced.
        #expect(config.contains("[model_providers.openai]"))
        #expect(!config.contains("gpt-5.5"))
        // Unrestricted models advertise capabilities but get no pinned effort.
        #expect(config.contains("# 模型能力：Unlimited · streaming · reasoning_efforts=不限"))
        #expect(!config.contains("model_reasoning_effort"))
        #expect(FileManager.default.fileExists(atPath: configURL.path + ".freebuff-backup"))
    }

    @Test
    func codexConfigWritesSmallFastModel() throws {
        let (writer, dir) = try makeSandbox()
        defer { cleanup(dir) }

        _ = try writer.writeCodexConfig(
            apiKey: "k",
            model: "z-ai/glm-5.3-flash",
            smallFastModel: "mimo/mimo-v2.5"
        )

        let configURL = dir.appendingPathComponent(".codex/config.toml")
        let config = try String(contentsOf: configURL, encoding: .utf8)
        #expect(config.contains("model = \"z-ai/glm-5.3-flash\""))
        #expect(config.contains("model_small_fast = \"mimo/mimo-v2.5\""))
        // Small-fast model keeps the same provider and is not an env-key model.
        #expect(config.contains("model_provider = \"freebuff\""))
        #expect(!config.contains("env_key"))
    }

    @Test
    func codexConfigRewriteReplacesOldSmallFastModel() throws {
        let (writer, dir) = try makeSandbox()
        defer { cleanup(dir) }

        // First write with one fast model, then rewrite with a different one.
        _ = try writer.writeCodexConfig(apiKey: "k", model: "openai/gpt-5.6-luna", smallFastModel: "mimo/mimo-v2.5")
        _ = try writer.writeCodexConfig(apiKey: "k", model: "openai/gpt-5.6-luna", smallFastModel: "deepseek/deepseek-v4-flash")

        let configURL = dir.appendingPathComponent(".codex/config.toml")
        let config = try String(contentsOf: configURL, encoding: .utf8)
        // Exactly one of each managed assignment, carrying the latest values.
        #expect(config.components(separatedBy: "model = \"").count - 1 == 1)
        #expect(config.components(separatedBy: "model_small_fast = \"").count - 1 == 1)
        #expect(config.contains("model_small_fast = \"deepseek/deepseek-v4-flash\""))
        #expect(!config.contains("model_small_fast = \"mimo/mimo-v2.5\""))
        // The stale fast model never leaks into the main `model` assignment.
        #expect(config.contains("model = \"openai/gpt-5.6-luna\""))
    }

    @Test
    func codexConfigPinsReasoningEffortPerModel() throws {
        let (writer, dir) = try makeSandbox()
        defer { cleanup(dir) }

        // luna restricts rungs to low/medium/high/max → pinned to second-highest.
        _ = try writer.writeCodexConfig(apiKey: "k", model: "openai/gpt-5.6-luna")
        let configURL = dir.appendingPathComponent(".codex/config.toml")
        var config = try String(contentsOf: configURL, encoding: .utf8)
        #expect(config.contains("model_reasoning_effort = \"high\""))

        // Rewriting for an unrestricted model removes the pinned effort.
        _ = try writer.writeCodexConfig(apiKey: "k", model: "mimo/mimo-v2.5")
        config = try String(contentsOf: configURL, encoding: .utf8)
        #expect(!config.contains("model_reasoning_effort"))
        #expect(config.contains("model = \"mimo/mimo-v2.5\""))
        #expect(config.contains("# 模型能力：Unlimited · streaming · reasoning_efforts=不限"))
    }

    @Test
    func codexConfigRewriteRemovesStackedDuplicateBlocks() throws {
        // Reproduces the failure where repeated one-click writes stacked
        // Freebuff fragments inside an already-open table (TOML keeps the
        // table open until the next header), leaving duplicate `model =` keys
        // that make Codex refuse to load the file.
        let (writer, dir) = try makeSandbox()
        defer { cleanup(dir) }
        let configURL = dir.appendingPathComponent(".codex/config.toml")
        try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try """
        openai_base_url = "http://127.0.0.1:24124/v1"

        [model_providers.opencodex]
        name = "opencodex"
        base_url = "http://127.0.0.1:24124/v1"

        # --- Freebuff 一键配置（freebuff2api 生成）---
        # 模型能力：高级 · streaming · reasoning_efforts=low/high/max
        model = "deepseek/deepseek-v4-flash"
        model_provider = "freebuff"
        model_reasoning_effort = "high"

        # --- Freebuff 一键配置（freebuff2api 生成）---
        # 模型能力：高级 · streaming · reasoning_efforts=low/high/max
        model = "deepseek/deepseek-v4-flash"
        model_provider = "freebuff"
        model_reasoning_effort = "high"

        [model_providers.freebuff]
        name = "Freebuff"
        base_url = "http://127.0.0.1:8877/v1"
        env_key = "FREE2API_KEY"
        wire_api = "responses"
        """.write(to: configURL, atomically: true, encoding: .utf8)

        _ = try writer.writeCodexConfig(apiKey: "k", model: "openai/gpt-5.6-luna")

        let config = try String(contentsOf: configURL, encoding: .utf8)
        // Exactly one of each managed assignment and one marker, no duplicates.
        #expect(config.components(separatedBy: "model = \"").count - 1 == 1)
        #expect(config.components(separatedBy: "model_provider = \"freebuff\"").count - 1 == 1)
        #expect(config.components(separatedBy: "# --- Freebuff 一键配置").count - 1 == 1)
        #expect(config.contains("model = \"openai/gpt-5.6-luna\""))
        #expect(config.contains("model_provider = \"freebuff\""))
        #expect(config.contains("[model_providers.opencodex]"))
        #expect(config.contains("[model_providers.freebuff]"))
        #expect(!config.contains("deepseek/deepseek-v4-flash"))
    }

    @Test
    func defaultReasoningEffortPicksSecondHighestRung() {
        #expect(ClientConfigWriter.defaultReasoningEffort(for: ModelCatalog.local.first { $0.id == "openai/gpt-5.6-luna" }!) == "high")
        #expect(ClientConfigWriter.defaultReasoningEffort(for: ModelCatalog.local.first { $0.id == "z-ai/glm-5.3-flash" }!) == "high")
        #expect(ClientConfigWriter.defaultReasoningEffort(for: ModelCatalog.local.first { $0.id == "deepseek/deepseek-v4-flash" }!) == "high")
        #expect(ClientConfigWriter.defaultReasoningEffort(for: ModelCatalog.local.first { $0.id == "mimo/mimo-v2.5" }!) == "")
    }

    @Test
    func codexAuthMergeKeepsExistingCredentials() throws {
        let (writer, dir) = try makeSandbox()
        defer { cleanup(dir) }

        let authURL = dir.appendingPathComponent(".codex/auth.json")
        try FileManager.default.createDirectory(at: authURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try """
        {
          "api_keys": { "OPENAI_API_KEY": "sk-existing" },
          "tokens": { "chatgpt": "abc" }
        }
        """.write(to: authURL, atomically: true, encoding: .utf8)

        let content = writer.codexAuthContent(apiKey: "free-key")
        let object = try #require(try JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
        let apiKeys = try #require(object["api_keys"] as? [String: String])
        #expect(apiKeys["OPENAI_API_KEY"] == "sk-existing")
        #expect(apiKeys["FREE2API_KEY"] == "free-key")
        #expect((object["tokens"] as? [String: String])?["chatgpt"] == "abc")
    }

    @Test
    func writesPiModelsAndSettings() throws {
        let (writer, dir) = try makeSandbox()
        defer { cleanup(dir) }

        _ = try writer.writePiConfig(apiKey: "test-key", model: "deepseek/deepseek-v4-flash")

        let modelsURL = dir.appendingPathComponent(".pi/agent/models.json")
        let settingsURL = dir.appendingPathComponent(".pi/agent/settings.json")
        #expect(FileManager.default.fileExists(atPath: modelsURL.path))
        #expect(FileManager.default.fileExists(atPath: settingsURL.path))

        let models = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: modelsURL)) as? [String: Any])
        let providers = try #require(models["providers"] as? [String: Any])
        let freebuff = try #require(providers["freebuff"] as? [String: Any])
        #expect(freebuff["name"] as? String == "Freebuff")
        #expect(freebuff["baseUrl"] as? String == "http://127.0.0.1:8877/v1")
        #expect(freebuff["api"] as? String == "openai-completions")
        #expect(freebuff["apiKey"] as? String == "test-key")
        #expect(freebuff["authHeader"] as? Bool == true)

        // Reasoning-capable models advertise `reasoning`, standard mimo does not.
        let piModels = try #require(freebuff["models"] as? [[String: Any]])
        let flash = try #require(piModels.first { $0["id"] as? String == "deepseek/deepseek-v4-flash" })
        #expect(flash["reasoning"] as? Bool == true)
        let mimo = try #require(piModels.first { $0["id"] as? String == "mimo/mimo-v2.5" })
        #expect(mimo["reasoning"] as? Bool == false)

        let settings = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any])
        #expect(settings["defaultProvider"] as? String == "freebuff")
        #expect(settings["defaultModel"] as? String == "deepseek/deepseek-v4-flash")
    }

    @Test
    func piConfigMergePreservesOtherProvidersAndSettings() throws {
        let (writer, dir) = try makeSandbox()
        defer { cleanup(dir) }

        let modelsURL = dir.appendingPathComponent(".pi/agent/models.json")
        try FileManager.default.createDirectory(at: modelsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try """
        {
          "providers": {
            "ollama": { "baseUrl": "http://localhost:11434/v1", "api": "openai-completions", "apiKey": "ollama", "models": [{ "id": "llama3.1:8b" }] }
          }
        }
        """.write(to: modelsURL, atomically: true, encoding: .utf8)

        let settingsURL = dir.appendingPathComponent(".pi/agent/settings.json")
        try """
        { "theme": "dark", "defaultProvider": "anthropic" }
        """.write(to: settingsURL, atomically: true, encoding: .utf8)

        _ = try writer.writePiConfig(apiKey: "k", model: "mimo/mimo-v2.5")

        let models = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: modelsURL)) as? [String: Any])
        let providers = try #require(models["providers"] as? [String: Any])
        #expect(providers["ollama"] != nil)
        #expect(providers["freebuff"] != nil)

        let settings = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any])
        #expect(settings["theme"] as? String == "dark")
        #expect(settings["defaultProvider"] as? String == "freebuff")
        #expect(settings["defaultModel"] as? String == "mimo/mimo-v2.5")

        // Original files must be preserved as backups next to themselves.
        #expect(FileManager.default.fileExists(atPath: modelsURL.path + ".freebuff-backup"))
        #expect(FileManager.default.fileExists(atPath: settingsURL.path + ".freebuff-backup"))
    }
}
