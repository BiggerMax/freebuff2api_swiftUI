import Foundation

public enum ModelCatalogError: LocalizedError {
    case fetchFailed(String)
    case emptyCatalog

    public var errorDescription: String? {
        switch self {
        case .fetchFailed(let file):
            return "无法获取模型目录（\(file)）"
        case .emptyCatalog:
            return "模型目录解析结果为空"
        }
    }
}

/// Re-fetches the Freebuff model catalog from the public upstream repository
/// (the same constants the official CLI/Desktop embed) and parses it into
/// `ModelDescriptor`s.
///
/// Source of truth: `FREEBUFF_ROOT_AGENT_ID_BY_MODEL` in
/// `common/src/constants/free-agents.ts` maps every first-party free root
/// agent to its model id (agent values are inline; model ids are referenced
/// through constants defined in `freebuff-model-ids.ts` / `freebuff-models.ts`).
public enum ModelCatalogFetcher {
    public static let defaultBaseURL = URL(string: "https://raw.githubusercontent.com/CodebuffAI/freebuff/main")!

    private static let files = [
        "common/src/constants/freebuff-model-ids.ts",
        "common/src/constants/freebuff-models.ts",
        "common/src/constants/free-agents.ts",
    ]

    public static func fetch(
        baseURL: URL = defaultBaseURL,
        session: URLSession = .shared,
        timeout: TimeInterval = 20
    ) async throws -> [ModelDescriptor] {
        var texts: [String] = []
        for file in files {
            let url = baseURL.appendingPathComponent(file)
            var request = URLRequest(url: url)
            request.timeoutInterval = timeout
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw ModelCatalogError.fetchFailed(file)
            }
            texts.append(String(decoding: data, as: UTF8.self))
        }
        guard texts.count == 3 else { throw ModelCatalogError.fetchFailed("all") }
        return try parse(modelIDsText: texts[0], modelsText: texts[1], agentsText: texts[2])
    }

    /// Parses the two constants files plus the root-agent map into descriptors.
    /// Kept internal (pure) so tests can exercise it without network.
    static func parse(
        modelIDsText: String,
        modelsText: String,
        agentsText: String
    ) throws -> [ModelDescriptor] {
        var constants = captureMatches(#"export const (\w+) =\s*'([^']+)'"#, in: modelIDsText)
            .reduce(into: [String: String]()) { $0[$1[0]] = $1[1] }
        for pair in captureMatches(#"export const (\w+) =\s*'([^']+)'"#, in: modelsText) {
            constants[pair[0]] = pair[1]
        }
        // MiMo's id is `mimoModels.mimoV25` (indirection) rather than an inline
        // string; resolve the tiny config block directly.
        if constants["FREEBUFF_MIMO_V25_MODEL_ID"] == nil,
           let mimo = captureMatches(#"mimoV25:\s*'([^']+)'"#, in: modelsText).first?.first {
            constants["FREEBUFF_MIMO_V25_MODEL_ID"] = mimo
        }
        for (name, id) in knownConstantFallback where constants[name] == nil {
            constants[name] = id
        }

        guard let marker = agentsText.range(of: "export const FREEBUFF_ROOT_AGENT_ID_BY_MODEL"),
              let open = agentsText[marker.upperBound...].range(of: "= {"),
              let close = agentsText[open.upperBound...].range(of: "\n}"),
              open.upperBound < close.lowerBound
        else { throw ModelCatalogError.emptyCatalog }
        let block = String(agentsText[open.upperBound..<close.lowerBound])
        let pairs = captureMatches(#"\[(\w+)\]:\s*'([^']+)'"#, in: block)
        guard !pairs.isEmpty else { throw ModelCatalogError.emptyCatalog }

        var descriptors: [ModelDescriptor] = []
        var seen = Set<String>()
        for pair in pairs {
            guard let modelID = constants[pair[0]] else { continue }
            guard seen.insert(modelID).inserted else { continue }
            let category = modelID == "mimo/mimo-v2.5" ? "standard" : "premium"
            descriptors.append(ModelDescriptor(id: modelID, agent: pair[1], category: category))
        }
        guard !descriptors.isEmpty else { throw ModelCatalogError.emptyCatalog }
        return descriptors
    }

    /// Resolves constants that are indirect references in the upstream source
    /// and therefore never match the inline-string regex.
    private static let knownConstantFallback: [String: String] = [
        "FREEBUFF_MIMO_V25_MODEL_ID": "mimo/mimo-v2.5",
        "FREEBUFF_DEEPSEEK_V4_FLASH_MODEL_ID": "deepseek/deepseek-v4-flash",
        "FREEBUFF_DEEPSEEK_V4_PRO_MODEL_ID": "deepseek/deepseek-v4-pro",
        "FREEBUFF_MINIMAX_M3_MODEL_ID": "minimax/minimax-m3",
        "FREEBUFF_GPT_5_6_LUNA_MODEL_ID": "openai/gpt-5.6-luna",
        "FREEBUFF_GLM_V52_MODEL_ID": "z-ai/glm-5.2",
        "FREEBUFF_KIMI_K3_ECO_MODEL_ID": "crof/kimi-k3-eco",
        "FREEBUFF_FABLE_5_MODEL_ID": "anthropic/claude-fable-5",
        "FREEBUFF_MUSE_SPARK_12_CONTRIBUTOR_MODEL_ID": "meta/muse-spark-1.2-contributor",
        "FREEBUFF_DEEPSEEK_V4_PRO_MAX_MODEL_ID": "deepseek/deepseek-v4-pro-max",
        "FREEBUFF_DEEPSEEK_V4_FLASH_MAX_MODEL_ID": "deepseek/deepseek-v4-flash-max",
        "FREEBUFF_GPT_5_6_LUNA_MAX_MODEL_ID": "openai/gpt-5.6-luna-max",
    ]

    private static func captureMatches(_ pattern: String, in text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard match.numberOfRanges > 1 else { return nil }
            return (1..<match.numberOfRanges).map { index in
                let r = match.range(at: index)
                guard r.location != NSNotFound, let swiftRange = Range(r, in: text) else { return "" }
                return String(text[swiftRange])
            }
        }
    }
}
