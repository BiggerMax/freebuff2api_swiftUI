import Foundation
import Testing
@testable import FreebuffCore

@Suite("ModelCatalogFetcher")
struct ModelCatalogFetcherTests {
    // 合成 fixtures：结构与官方源一致（常量间接引用 / 选择器对象 / 池 spread）。
    private static let agentsText = """
    export const FREEBUFF_ROOT_AGENT_ID_BY_MODEL: Record<string, string> = {
      [FREEBUFF_MIMO_V25_MODEL_ID]: 'base2-free-mimo',
      [FREEBUFF_LUNA_MODEL_ID]: 'base2-free-luna',
      [FREEBUFF_FLASH_MODEL_ID]: 'base2-free-deepseek-flash',
      [FREEBUFF_GLM_MODEL_ID]: 'base2-free-glm',
      [FREEBUFF_KIMI_MODEL_ID]: 'base2-free-kimi-k3-eco',
      [FREEBUFF_OX_ALPHA_MODEL_ID]: 'base2-free-ox-alpha',
    }
    """

    private static let modelsText = """
    export const FREEBUFF_MIMO_V25_MODEL_ID = mimoModels.mimoV25
    export const FREEBUFF_LUNA_MODEL_ID = 'openai/gpt-5.6-luna'
    export const FREEBUFF_OX_ALPHA_MODEL_ID = 'stealth/ox-alpha'

    export const FREEBUFF_PAUSED_FREE_MODEL_IDS = [
      FREEBUFF_OX_ALPHA_MODEL_ID,
    ] as const

    const LUNA_MODEL = {
      id: FREEBUFF_LUNA_MODEL_ID,
      displayName: 'GPT-5.6 Luna',
      tagline: 'Long reasoning',
      availability: 'always',
      premium: true,
    } as const satisfies FreebuffModelOption

    const FLASH_MODEL = {
      id: FREEBUFF_FLASH_MODEL_ID,
      displayName: 'DeepSeek V4 Flash 07/31',
      availability: 'off_peak_only',
      // 对齐上游 2026-08-24 后的口径：V4 Flash 回到 unmetered（unlimited）。
      premium: false,
    } as const satisfies FreebuffModelOption

    const GLM_MODEL = {
      id: FREEBUFF_GLM_MODEL_ID,
      displayName: 'GLM 5.2',
      availability: 'always',
      // 对齐上游：GLM 5.2 需邀请解锁，premium 标志为 true。
      premium: true,
    } as const satisfies FreebuffModelOption

    export const FREEBUFF_MODELS = [
      // 注释行应被忽略
      LUNA_MODEL,
      FLASH_MODEL,
      GLM_MODEL,
    ] as const satisfies readonly FreebuffModelOption[]

    export const FREEBUFF_PREMIUM_MODEL_IDS = [
      FREEBUFF_LUNA_MODEL_ID,
      FREEBUFF_GLM_MODEL_ID,
    ] as const
    """

    private static let stableIdsText = """
    export const FREEBUFF_FLASH_MODEL_ID =
      'deepseek/deepseek-v4-flash'
    export const FREEBUFF_GLM_MODEL_ID = 'z-ai/glm-5.2'
    export const FREEBUFF_KIMI_MODEL_ID = 'crof/kimi-k3-eco'
    """

    @Test
    func parsesDisplayNamePickerOrderAndPools() throws {
        let descriptors = try ModelCatalogFetcher.parse(
            agentsText: Self.agentsText,
            modelsText: Self.modelsText,
            stableIdsText: Self.stableIdsText
        )
        // 选择器顺序优先（Luna → Flash → GLM），随后追加 root 映射中仍被保留的模型。
        #expect(descriptors.map(\.id).prefix(3) == ["openai/gpt-5.6-luna", "deepseek/deepseek-v4-flash", "z-ai/glm-5.2"])
        // 实际模型名称来自官方 displayName。
        let flash = try #require(descriptors.first { $0.id == "deepseek/deepseek-v4-flash" })
        #expect(flash.displayName == "DeepSeek V4 Flash 07/31")
        #expect(flash.agent == "base2-free-deepseek-flash")
        // 对齐上游：V4 Flash 已转 unlimited（premium 标志 false）。
        #expect(flash.category == "standard")
        #expect(flash.group == "unlimited")
        let luna = try #require(descriptors.first { $0.id == "openai/gpt-5.6-luna" })
        #expect(luna.displayName == "GPT-5.6 Luna")
        #expect(luna.category == "premium")
        #expect(luna.group == "premium")
        // mimo 经 mimoModels.mimoV25 间接解析，standard 分类（unlimited 权限）。
        let mimo = try #require(descriptors.first { $0.id == "mimo/mimo-v2.5" })
        #expect(mimo.agent == "base2-free-mimo")
        #expect(mimo.category == "standard")
        #expect(mimo.displayName == nil)
        #expect(mimo.group == "unlimited")
        // 需邀请解锁的 GLM 5.2：premium 标志为 true → premium。
        let glm = try #require(descriptors.first { $0.id == "z-ai/glm-5.2" })
        #expect(glm.category == "premium")
        #expect(glm.group == "premium")
        // 非编码面模型（不在编码选择器、也不在内置验证列表）不进目录。
        // kimi 是 god-only / web-only，root 映射里有它但必须被过滤掉。
        #expect(!descriptors.contains { $0.id == "crof/kimi-k3-eco" })
        // 暂停/下架模型（FREEBUFF_PAUSED_FREE_MODEL_IDS）不进目录。
        #expect(!descriptors.contains { $0.id == "stealth/ox-alpha" })
    }

    @Test
    func pausedListParsedFromUpstream() throws {
        let paused = ModelCatalogFetcher.parsePausedIDs(Self.modelsText, constants: [
            "FREEBUFF_OX_ALPHA_MODEL_ID": "stealth/ox-alpha",
        ])
        #expect(paused == ["stealth/ox-alpha"])
        // 无暂停名单时返回空集。
        #expect(ModelCatalogFetcher.parsePausedIDs("export const FOO = []", constants: [:]).isEmpty)
    }

    @Test
    func throwsWhenAgentMapMissing() {
        #expect(throws: ModelCatalogError.self) {
            _ = try ModelCatalogFetcher.parse(
                agentsText: "export const SOMETHING_ELSE = {}\n",
                modelsText: Self.modelsText,
                stableIdsText: Self.stableIdsText
            )
        }
    }

    @Test
    func applyRemoteMergesOverBuiltinAndEnrichesNames() {
        ModelCatalog.resetToBuiltin()
        defer { ModelCatalog.resetToBuiltin() }

        #expect(ModelCatalog.local == ModelCatalog.builtin)

        // 内置已有的 luna 仅补充实际名称；新模型追加。
        let remote = [
            ModelDescriptor(id: "openai/gpt-5.6-luna", agent: "base2-free-luna", category: "premium", displayName: "GPT-5.6 Luna"),
            ModelDescriptor(id: "new/provider-model-1", agent: "base2-free-new", category: "premium", displayName: "New Model 09/01"),
        ]
        ModelCatalog.applyRemote(remote)

        #expect(ModelCatalog.local.count == ModelCatalog.builtin.count + 1)
        let luna = try! #require(ModelCatalog.local.first { $0.id == "openai/gpt-5.6-luna" })
        #expect(luna.displayName == "GPT-5.6 Luna")
        // agent/category 等已验证元数据不被覆盖。
        #expect(luna.agent == "base2-free-luna")
        #expect(ModelCatalog.local.contains { $0.id == "new/provider-model-1" && $0.displayName == "New Model 09/01" })

        // reset 回到内置基线。
        ModelCatalog.resetToBuiltin()
        #expect(ModelCatalog.local == ModelCatalog.builtin)
    }
}
