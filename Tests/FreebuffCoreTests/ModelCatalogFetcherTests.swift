import Foundation
import Testing
@testable import FreebuffCore

@Suite("ModelCatalogFetcher")
struct ModelCatalogFetcherTests {
    private static let modelIDsText = """
    export const FREEBUFF_DEEPSEEK_V4_FLASH_MODEL_ID =
    'deepseek/deepseek-v4-flash'
    export const FREEBUFF_DEEPSEEK_V4_PRO_MODEL_ID = 'deepseek/deepseek-v4-pro'
    export const FREEBUFF_MINIMAX_M3_MODEL_ID = 'minimax/minimax-m3'
    """

    private static let modelsText = """
    export const FREEBUFF_GPT_5_6_LUNA_MODEL_ID = 'openai/gpt-5.6-luna'
    export const FREEBUFF_GLM_V52_MODEL_ID = 'z-ai/glm-5.2'
    export const FREEBUFF_KIMI_K3_ECO_MODEL_ID = 'crof/kimi-k3-eco'
    const mimoModels = { mimoV25: 'mimo/mimo-v2.5' }
    """

    private static let agentsText = """
    export const FREEBUFF_ROOT_AGENT_ID_BY_MODEL: Record<string, string> = {
    [FREEBUFF_MIMO_V25_MODEL_ID]: 'base2-free-mimo',
    [FREEBUFF_MINIMAX_M3_MODEL_ID]: 'base2-free-minimax-m3',
    [FREEBUFF_GPT_5_6_LUNA_MODEL_ID]: 'base2-free-luna',
    [FREEBUFF_DEEPSEEK_V4_PRO_MODEL_ID]: 'base2-free-deepseek',
    [FREEBUFF_DEEPSEEK_V4_FLASH_MODEL_ID]: 'base2-free-deepseek-flash',
    [FREEBUFF_GLM_V52_MODEL_ID]: 'base2-free-glm',
    [FREEBUFF_KIMI_K3_ECO_MODEL_ID]: 'base2-free-kimi-k3-eco',
    [FREEBUFF_MUSE_SPARK_12_CONTRIBUTOR_MODEL_ID]: 'base2-free-muse-spark',
    [FREEBUFF_UNKNOWN_NEW_MODEL_ID]: 'base2-free-unknown-new',
    }
    """

    @Test
    func parsesRootAgentMapIntoDescriptors() throws {
        let descriptors = try ModelCatalogFetcher.parse(
            modelIDsText: Self.modelIDsText,
            modelsText: Self.modelsText,
            agentsText: Self.agentsText
        )
        #expect(descriptors.count == 8)
        // MiMo resolves through the mimoModels indirection and is standard.
        let mimo = try #require(descriptors.first { $0.id == "mimo/mimo-v2.5" })
        #expect(mimo.agent == "base2-free-mimo")
        #expect(mimo.category == "standard")
        #expect(mimo.group == "standard")
        // Multiline constant (Flash) resolves.
        let flash = try #require(descriptors.first { $0.id == "deepseek/deepseek-v4-flash" })
        #expect(flash.agent == "base2-free-deepseek-flash")
        // Constants referenced but not resolvable are skipped.
        #expect(!descriptors.contains { $0.id.contains("unknown") })
        // Muse Spark resolves through the built-in fallback table.
        let muse = try #require(descriptors.first { $0.id == "meta/muse-spark-1.2-contributor" })
        #expect(muse.agent == "base2-free-muse-spark")
        #expect(muse.category == "premium")
    }

    @Test
    func throwsWhenAgentMapMissing() {
        #expect(throws: ModelCatalogError.self) {
            _ = try ModelCatalogFetcher.parse(
                modelIDsText: Self.modelIDsText,
                modelsText: Self.modelsText,
                agentsText: "export const SOMETHING_ELSE = {}\n"
            )
        }
    }

    @Test
    func applyRemoteMergesOverBuiltinAndResetRestores() {
        ModelCatalog.resetToBuiltin()
        defer { ModelCatalog.resetToBuiltin() }

        #expect(ModelCatalog.local == ModelCatalog.builtin)

        let remote = [ModelDescriptor(id: "new/provider-model-1", agent: "base2-free-new", category: "premium")]
        ModelCatalog.applyRemote(remote)

        #expect(ModelCatalog.local.count == ModelCatalog.builtin.count + 1)
        #expect(ModelCatalog.local.contains { $0.id == "new/provider-model-1" })
        // Built-in rows are preserved with their verified metadata.
        #expect(ModelCatalog.local.contains { $0.id == "mimo/mimo-v2.5" && $0.agent == "base2-free-mimo" })
        #expect(ModelCatalog.local != ModelCatalog.builtin)

        ModelCatalog.resetToBuiltin()
        #expect(ModelCatalog.local == ModelCatalog.builtin)
    }
}
