import Foundation

public enum ModelCatalogError: LocalizedError {
    case fetchFailed(String)
    case emptyCatalog

    public var errorDescription: String? {
        switch self {
        case .fetchFailed(let file): "无法获取模型目录（\(file)）"
        case .emptyCatalog: "模型目录解析结果为空"
        }
    }
}

/// 从官方 freebuff 镜像仓库拉取并解析模型目录（对齐 workers 的动态模型注册表：
/// raw 主源 + jsDelivr 备用，失败静默回退内置基线）。
///
/// 三个源（常量分散定义）：
///   1. free-agents.ts        → FREEBUFF_ROOT_AGENT_ID_BY_MODEL（模型→agent）
///   2. freebuff-models.ts    → 模型 ID 常量 + 选择器对象（displayName 实际名称）+ 额度池
///   3. freebuff-model-ids.ts → deepseek/m3 等 ID 常量补充
public enum ModelCatalogFetcher {
    static let agentSources = [
        "https://raw.githubusercontent.com/CodebuffAI/freebuff/main/common/src/constants/free-agents.ts",
        "https://cdn.jsdelivr.net/gh/CodebuffAI/freebuff@main/common/src/constants/free-agents.ts",
    ]
    static let modelsSources = [
        "https://raw.githubusercontent.com/CodebuffAI/freebuff/main/common/src/constants/freebuff-models.ts",
        "https://cdn.jsdelivr.net/gh/CodebuffAI/freebuff@main/common/src/constants/freebuff-models.ts",
    ]
    static let stableIdSources = [
        "https://raw.githubusercontent.com/CodebuffAI/freebuff/main/common/src/constants/freebuff-model-ids.ts",
        "https://cdn.jsdelivr.net/gh/CodebuffAI/freebuff@main/common/src/constants/freebuff-model-ids.ts",
    ]
    /// 刷新间隔与单源超时（对齐 workers：6 小时 / 10 秒）。
    public static let refreshInterval: TimeInterval = 6 * 60 * 60
    static let fetchTimeout: TimeInterval = 10

    public static func fetch() async throws -> [ModelDescriptor] {
        guard let agentsText = await fetchSource(agentSources) else {
            throw ModelCatalogError.fetchFailed("free-agents.ts")
        }
        guard let modelsText = await fetchSource(modelsSources) else {
            throw ModelCatalogError.fetchFailed("freebuff-models.ts")
        }
        // stable-ids.ts 只有几百字节，缺失不致命。
        let stableIdsText = await fetchSource(stableIdSources) ?? ""
        return try parse(agentsText: agentsText, modelsText: modelsText, stableIdsText: stableIdsText)
    }

    /// 依次尝试源列表；内容 <100B 视为空文件拒绝（对齐 workers 阈值）。
    static func fetchSource(_ urls: [String]) async -> String? {
        for url in urls {
            guard let url = URL(string: url) else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = fetchTimeout
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let text = String(data: data, encoding: .utf8), text.count > 100
            else { continue }
            return text
        }
        return nil
    }

    // MARK: - 解析

    /// 官方 mimoModels.mimoV25 间接引用的兜底值。
    static let knownDefaults = ["mimoV25": "mimo/mimo-v2.5"]
    /// 跨文件/非字面量常量兜底（agent 映射里 [X] 引用它们，但定义不在拉取的
    /// 文件里；逐层追 import 链会越挖越深）。与 workers 的 extraKnownModelIds 一致。
    static let extraKnownModelIds = [
        // 定义在 common/src/constants/freebuff-model-entitlements.ts
        "FREEBUFF_SOLAR_PRO_4_MODEL_ID": "upstage/solar-pro4",
    ]
    /// 裸标识符被视为模型 ID 的形状校验（对齐 workers 正则）。
    static let modelIDPattern = "^[A-Za-z0-9_.\\-]+/[A-Za-z0-9_.:/\\-]+$"

    /// 解析 `export const NAME = 'lit' | ident.member | ident`。
    /// 允许等号后的跨行空白（stable-ids.ts 的值写在下一行）。
    static func parseConstants(_ source: String) -> [String: String] {
        let source = stripComments(source)
        var table: [String: String] = extraKnownModelIds
        let pattern = #"export\s+const\s+([A-Z0-9_]+)\s*=\s*(?:'([^']*)'|([A-Za-z0-9_.]+))"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return table }
        let range = NSRange(source.startIndex..., in: source)
        for match in regex.matches(in: source, range: range) {
            func group(_ i: Int) -> String? {
                guard match.range(at: i).location != NSNotFound,
                      let r = Range(match.range(at: i), in: source) else { return nil }
                return String(source[r])
            }
            guard let name = group(1) else { continue }
            if let literal = group(2), !literal.isEmpty {
                table[name] = literal
                continue
            }
            guard let expr = group(3), !expr.isEmpty else { continue }
            if expr.contains(".") {
                let member = expr.split(separator: ".").last.map(String.init) ?? expr
                if let known = knownDefaults[member] { table[name] = known }
            } else if expr.range(of: modelIDPattern, options: .regularExpression) != nil {
                table[name] = expr
            }
        }
        return table
    }

    /// 解析 agents.ts 中 `FREEBUFF_ROOT_AGENT_ID_BY_MODEL` 块：
    /// `[CONST]: 'base2-free-xxx'` → [modelID: agent]。
    static func parseRootAgents(_ source: String, constants: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        guard let blockRange = source.range(of: "FREEBUFF_ROOT_AGENT_ID_BY_MODEL") else { return result }
        guard let open = source[blockRange.upperBound...].range(of: "{"),
              let close = source[open.upperBound...].range(of: "}")
        else { return result }
        let block = String(source[open.upperBound..<close.lowerBound])
        let linePattern = #"\[\s*([A-Z0-9_]+)\s*\]\s*:\s*'([^']+)'"#
        guard let regex = try? NSRegularExpression(pattern: linePattern) else { return result }
        let range = NSRange(block.startIndex..., in: block)
        for match in regex.matches(in: block, range: range) {
            guard match.numberOfRanges >= 3,
                  let constRange = Range(match.range(at: 1), in: block),
                  let agentRange = Range(match.range(at: 2), in: block)
            else { continue }
            let constName = String(block[constRange])
            if let modelID = constants[constName] {
                result[modelID] = String(block[agentRange])
            }
        }
        return result
    }

    /// 展开池数组条目（支持 `...SPREAD` 递归、字符串字面量；常量名引用经 constants 解析）。
    static func expandPoolItems(_ itemsText: String, constants: [String: String], constArrays: [String: [String]]) -> [String] {
        var items: [String] = []
        let pattern = #"\.\.\.([A-Za-z0-9_]+)|'([^']*)'|\b([A-Z0-9_]+)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return items }
        let range = NSRange(itemsText.startIndex..., in: itemsText)
        for match in regex.matches(in: itemsText, range: range) {
            if match.range(at: 1).location != NSNotFound,
               let spreadRange = Range(match.range(at: 1), in: itemsText) {
                let name = String(itemsText[spreadRange])
                items.append(contentsOf: constArrays[name] ?? [])
            } else if match.range(at: 2).location != NSNotFound,
                      let literalRange = Range(match.range(at: 2), in: itemsText) {
                items.append(String(itemsText[literalRange]))
            } else if match.range(at: 3).location != NSNotFound,
                      let exprRange = Range(match.range(at: 3), in: itemsText),
                      let modelID = constants[String(itemsText[exprRange])] {
                items.append(modelID)
            }
        }
        return items
    }

    /// 收集所有 `export const X = [...] as const` 数组（供 spread 展开）。
    static func parseConstArrays(_ source: String, constants: [String: String]) -> [String: [String]] {
        var constArrays: [String: [String]] = [:]
        let arrayPattern = #"export\s+const\s+([A-Z0-9_]+)\s*=\s*\[([^\]]*)\]\s*as\s*const"#
        guard let arrayRegex = try? NSRegularExpression(pattern: arrayPattern) else { return constArrays }
        let range = NSRange(source.startIndex..., in: source)
        for match in arrayRegex.matches(in: source, range: range) {
            guard match.numberOfRanges >= 3,
                  let nameRange = Range(match.range(at: 1), in: source),
                  let itemsRange = Range(match.range(at: 2), in: source)
            else { continue }
            let name = String(source[nameRange])
            constArrays[name] = expandPoolItems(String(source[itemsRange]), constants: constants, constArrays: constArrays)
        }
        return constArrays
    }

    /// 解析 models.ts 额度池：PREMIUM（含 WEB 变体 spread 展开）与 GLM。
    static func parsePools(_ source: String, constants: [String: String]) -> (premium: Set<String>, glm: Set<String>) {
        var premium: Set<String> = []
        var glm: Set<String> = []
        // 收集所有 `export const X = [...] as const` 数组，供 spread 展开。
        let constArrays = parseConstArrays(source, constants: constants)
        let poolPattern = #"export\s+const\s+(FREEBUFF_WEB_PREMIUM_MODEL_IDS|FREEBUFF_GLM_V52_MODEL_IDS|FREEBUFF_PREMIUM_MODEL_IDS)\s*=\s*\[([^\]]*)\]"#
        guard let poolRegex = try? NSRegularExpression(pattern: poolPattern) else { return (premium, glm) }
        let range = NSRange(source.startIndex..., in: source)
        for match in poolRegex.matches(in: source, range: range) {
            guard match.numberOfRanges >= 3,
                  let nameRange = Range(match.range(at: 1), in: source),
                  let itemsRange = Range(match.range(at: 2), in: source)
            else { continue }
            let poolName = String(source[nameRange])
            for id in expandPoolItems(String(source[itemsRange]), constants: constants, constArrays: constArrays) {
                if poolName == "FREEBUFF_GLM_V52_MODEL_IDS" { glm.insert(id) } else { premium.insert(id) }
            }
        }
        return (premium, glm)
    }

    /// 解析官方暂停/下架模型名单 `FREEBUFF_PAUSED_FREE_MODEL_IDS`。
    /// 这些模型在 free 编码模式下已不可用（例如 2026-08-27 从 free mode 撤回的
    /// Ox Alpha），应既不进入目录、也不被请求命中。
    /// 剥离注释（引号感知）。上游注释里会引用常量名与 `[...]`，直接解析会把
    /// 注释当成真实条目（例如 FREEBUFF_MODELS 的头部注释里写了
    /// “FREEBUFF_MODELS[0]”），所以解析前必须先剔除注释。
    static func stripComments(_ source: String) -> String {
        var out = ""
        var chars = Array(source)
        var i = 0
        var quote: Character? = nil
        while i < chars.count {
            let ch = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if let q = quote {
                out.append(ch)
                if ch == "\\" {
                    if let n = next { out.append(n) }
                    i += 2
                    continue
                }
                if ch == q { quote = nil }
                i += 1
                continue
            }
            if ch == "'" || ch == "\"" || ch == "`" {
                quote = ch
                out.append(ch)
                i += 1
                continue
            }
            if ch == "/" && next == "/" {
                while i < chars.count && chars[i] != "\n" { i += 1 }
                continue
            }
            if ch == "/" && next == "*" {
                i += 2
                while i < chars.count && !(chars[i] == "*" && i + 1 < chars.count && chars[i + 1] == "/") { i += 1 }
                i += 2
                continue
            }
            out.append(ch)
            i += 1
        }
        return out
    }

    static func parsePausedIDs(_ source: String, constants: [String: String]) -> Set<String> {
        var result: Set<String> = []
        let code = stripComments(source)
        // 允许类型注解：`FREEBUFF_PAUSED_FREE_MODEL_IDS: readonly string[] = [`
        let pattern = #"export\s+const\s+FREEBUFF_PAUSED_FREE_MODEL_IDS\s*(?::[^=]*)?=\s*\[([^\]]*)\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)),
              match.numberOfRanges > 1,
              let itemsRange = Range(match.range(at: 1), in: code)
        else { return result }
        let constArrays = parseConstArrays(code, constants: constants)
        for id in expandPoolItems(String(code[itemsRange]), constants: constants, constArrays: constArrays) {
            result.insert(id)
        }
        return result
    }

    struct ModelOption {
        var constantName: String
        var modelID: String?
        var displayName: String?
        var premium: Bool?
    }

    /// 解析 models.ts 中每个 `const X_MODEL = { ... } as const satisfies FreebuffModelOption`
    /// 对象块，提取 id 常量名、displayName（实际模型名称）、premium 标志。
    static func parseModelOptions(_ source: String, constants: [String: String]) -> [String: ModelOption] {
        var options: [String: ModelOption] = [:]
        let marker = "} as const satisfies FreebuffModelOption"
        var segments: [String] = []
        var searchStart = source.startIndex
        while let markerRange = source.range(of: marker, range: searchStart..<source.endIndex) {
            segments.append(String(source[searchStart..<markerRange.lowerBound]))
            searchStart = markerRange.upperBound
        }
        for segment in segments {
            // 对象体从该段最后一个顶层 `const <NAME> = {` 开始。
            guard let declRange = segment.range(of: "\nconst ", options: [.backwards]) else { continue }
            let objectBody = String(segment[declRange.lowerBound...])
            func capture(_ pattern: String) -> String? {
                guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
                let range = NSRange(objectBody.startIndex..., in: objectBody)
                guard let match = regex.firstMatch(in: objectBody, range: range),
                      match.numberOfRanges > 1,
                      match.range(at: 1).location != NSNotFound,
                      let r = Range(match.range(at: 1), in: objectBody)
                else { return nil }
                return String(objectBody[r])
            }
            guard let idConstant = capture(#"id:\s*([A-Z0-9_]+)"#) else { continue }
            let constantName = capture(#"(?:^|\n)const\s+([A-Za-z0-9_]+)\s*=\s*\{"#) ?? idConstant
            let displayName = capture(#"displayName:\s*'([^']*)'"#)
            let premiumRaw = capture(#"premium:\s*(true|false)"#)
            options[idConstant] = ModelOption(
                constantName: constantName,
                modelID: constants[idConstant],
                displayName: displayName,
                premium: premiumRaw.map { $0 == "true" }
            )
        }
        return options
    }

    /// 解析官方选择器数组 `FREEBUFF_MODELS = [A_MODEL, B_MODEL, ...]`，
    /// 返回按 UI 顺序排列的对象常量名。
    /// 支持条件 spread `...(FLAG ? [X_MODEL] : [])`（MiMo 就是这种写法），
    /// 并按同一文件里 `export const FLAG = true|false` 求值。
    static func parsePickerOrder(_ source: String) -> [String] {
        let source = stripComments(source)
        guard let arrayRange = source.range(of: "export const FREEBUFF_MODELS") else { return [] }
        // 类型注解可选：跳过 `: readonly ...` 后找 `=[`
        guard let eq = source.range(of: "=", range: arrayRange.upperBound..<source.endIndex),
              let open = source[eq.upperBound...].range(of: "[") else { return [] }
        // 括号配对找数组结束（体内含条件 spread 的 []）
        var depth = 0
        var end: String.Index?
        var cursor = open.lowerBound
        while cursor < source.endIndex {
            let ch = source[cursor]
            if ch == "[" { depth += 1 }
            else if ch == "]" {
                depth -= 1
                if depth == 0 { end = cursor; break }
            }
            cursor = source.index(after: cursor)
        }
        guard let close = end else { return [] }
        let body = String(source[open.upperBound..<close])

        // flag 表：`export const FLAG = true|false`
        var flags: [String: Bool] = [:]
        if let flagRegex = try? NSRegularExpression(pattern: #"export\s+const\s+([A-Z0-9_]+)\s*=\s*(true|false)\b"#) {
            let full = NSRange(source.startIndex..., in: source)
            for match in flagRegex.matches(in: source, range: full) {
                guard let nameRange = Range(match.range(at: 1), in: source),
                      let valueRange = Range(match.range(at: 2), in: source) else { continue }
                flags[String(source[nameRange])] = source[valueRange] == "true"
            }
        }

        var order: [String] = []
        let pattern = #"\.\.\.\(\s*([A-Z0-9_]+)\s*\?\s*\[([^\]]*)\]\s*:\s*\[([^\]]*)\]\s*\)|([A-Z0-9_]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(body.startIndex..., in: body)
        for match in regex.matches(in: body, range: range) {
            func group(_ i: Int) -> String? {
                guard match.range(at: i).location != NSNotFound,
                      let r = Range(match.range(at: i), in: body) else { return nil }
                return String(body[r])
            }
            if let flag = group(1) {
                let branch = flags[flag] == false ? group(3) : group(2)
                for token in (branch ?? "").components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_")).inverted) where !token.isEmpty {
                    order.append(token)
                }
            } else if let token = group(4) {
                order.append(token)
            }
        }
        return order
    }

    /// 组装最终目录（对齐 workers buildDynamicModelTable + merge 语义）：
    /// - 以 root agent 映射为全集；
    /// - 选择器内的模型按官方 UI 顺序排前并携带 displayName（实际模型名称）；
    /// - **只保留编码代理（CLI/Desktop）实际可选择的模型**：官方编码选择器
    ///   （FREEBUFF_MODELS）中的模型，或已内置验证的模型。web-only（Muse
    ///   Spark）、god-only（Kimi K3 Eco / Luna ES）、limited-offer（Fable 5）、
    ///   provisioned（-max 变体）等“非编码面模型”一律不进目录，避免编码代理
    ///   请求到不可用/非编码模型；
    /// - 暂停/下架模型（FREEBUFF_PAUSED_FREE_MODEL_IDS，如 Ox Alpha）不进目录；
    /// - 分类（对齐上游 premium 标志与 FREEBUFF_PREMIUM_MODEL_IDS 池）：
    ///   premium 池或对象 premium 标志 → premium（如 Luna / Solar Pro 4 /
    ///   需要邀请解锁的 GLM 5.2）；否则 glm 特判 → glm；其余 → standard
    ///   （unlimited 行：GLM 5.3 Flash / MiMo / DeepSeek V4 Flash）。
    static func parse(agentsText: String, modelsText: String, stableIdsText: String) throws -> [ModelDescriptor] {
        var constants = parseConstants(stableIdsText)
        for (name, value) in parseConstants(modelsText) { constants[name] = value }
        let rootAgents = parseRootAgents(agentsText, constants: constants)
        guard !rootAgents.isEmpty else { throw ModelCatalogError.emptyCatalog }
        let pools = parsePools(modelsText, constants: constants)
        let options = parseModelOptions(modelsText, constants: constants)
        let pickerOrder = parsePickerOrder(modelsText)

        // 选择器顺序：对象常量名 → 模型 ID。
        var pickerIDs: [String] = []
        var seen = Set<String>()
        for constantName in pickerOrder {
            guard let option = options.values.first(where: { $0.constantName == constantName }),
                  let modelID = option.modelID ?? constants[constantName],
                  seen.insert(modelID).inserted
            else { continue }
            pickerIDs.append(modelID)
        }
        // root 映射中不在选择器里的模型追加在后；只有通过下方过滤（picker ∪
        // 内置验证）的模型才会真正进入目录。
        var orderedIDs = pickerIDs
        for modelID in rootAgents.keys where seen.insert(modelID).inserted {
            orderedIDs.append(modelID)
        }

        let pausedIDs = parsePausedIDs(modelsText, constants: constants)
        let builtinIDs = Set(ModelCatalog.builtin.map(\.id))
        var descriptors: [ModelDescriptor] = []
        for modelID in orderedIDs {
            guard let agent = rootAgents[modelID] else { continue }
            if ModelCatalog.isPaused(modelID) || pausedIDs.contains(modelID) { continue } // 暂停/下架模型不进目录
            // 非编码面模型过滤：不在编码选择器、也不在内置验证列表中的模型
            // （web-only / god-only / limited-offer / provisioned / 子代理专用）不进目录。
            if !pickerIDs.contains(modelID) && !builtinIDs.contains(modelID) { continue }
            let option = options.values.first { $0.modelID == modelID }
            // premium 判定优先于 glm 特判：官方 GLM 5.3 Flash 的 premium 标志为
            // false（2026-08-28 起转 unlimited），只有 premium 池/标志为真的 glm
            // 行（如需邀请解锁的 GLM 5.2）才归入 premium。
            let category: String
            if pools.premium.contains(modelID) || option?.premium == true {
                category = "premium"
            } else if modelID.hasPrefix("z-ai/glm") || pools.glm.contains(modelID) {
                category = "glm"
            } else {
                category = "standard"
            }
            descriptors.append(ModelDescriptor(
                id: modelID,
                agent: agent,
                category: category,
                displayName: option?.displayName
            ))
        }
        guard !descriptors.isEmpty else { throw ModelCatalogError.emptyCatalog }
        return descriptors
    }
}
