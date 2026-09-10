import Foundation

/// Single source of truth for the app's marketing version, mirrored by
/// `Resources/Info.plist` (CFBundleShortVersionString / CFBundleVersion).
public enum AppInfo {
    public static let version = "0.5.0"
    public static let build = "1"
}

public enum LocalServerState: String, Sendable {
    case stopped
    case starting
    case running
    case failed

    public var title: String {
        switch self {
        case .stopped: "已停止"
        case .starting: "启动中"
        case .running: "运行中"
        case .failed: "启动失败"
        }
    }
}

public struct ModelDescriptor: Identifiable, Codable, Hashable, Sendable {
    /// 线路协议使用的稳定模型 ID。
    public let id: String
    /// 上游 free-mode root agent（base2-free-*）。
    public let agent: String
    /// "premium" | "standard" | "glm"（对齐官方额度池分类的原始池标记）。
    public let category: String
    /// 官方客户端显示的实际模型名称（如 “DeepSeek V4 Flash 07/31”），
    /// 来自动态目录的 displayName；内置兜底行没有此信息时为 nil。
    public let displayName: String?

    public init(id: String, agent: String, category: String, displayName: String? = nil) {
        self.id = id
        self.agent = agent
        self.category = category
        self.displayName = displayName
    }

    /// 模型权限档位，对齐 freebuff CLI 选择器的两个分组：
    /// "unlimited"（无限额度）vs "premium"（占用每日 Premium 池）。
    /// 除显式 premium 池模型外（含额度池特判的 glm 行）一律 unlimited。
    public var group: String {
        category == "premium" ? "premium" : "unlimited"
    }

    /// 权限档位的人类可读标签，与 CLI 选择器分组标题一致。
    public var groupLabel: String {
        group == "unlimited" ? "Unlimited" : "Premium"
    }

    /// 模型列表条目文案：官方显示名优先，附权限档位。
    public var pickerLabel: String {
        "\(displayName ?? id) · \(groupLabel)"
    }

    /// 状态栏/菜单栏用的模型简称：剔除 displayName 里的版本号/日期 token（含数字的
    /// 片段），保留家族名——如 “DeepSeek V4 Flash 07/31” → “DeepSeek Flash”、
    /// “GPT-5.6 Luna” → “Luna”。displayName 缺失时退回模型 ID 末段并在连字符处断词
    /// （“deepseek/deepseek-v4-flash” → “deepseek flash”）。
    public var shortName: String {
        let base = displayName ?? Self.tailOfID(id)
        let tokens = base.split(separator: " ").map(String.init)
        let kept = tokens.filter { !$0.contains(where: \.isNumber) }
        return kept.isEmpty ? (tokens.first ?? base) : kept.joined(separator: " ")
    }

    /// 取模型 ID 的末段并把连字符转空格（“deepseek/deepseek-v4-flash” → “deepseek v4 flash”）。
    private static func tailOfID(_ id: String) -> String {
        let tail = id.split(separator: "/").last.map(String.init) ?? id
        return tail.replacingOccurrences(of: "-", with: " ")
    }

    /// Reasoning effort rungs this model accepts (empty = unrestricted).
    public var reasoningEfforts: [String] {
        ModelCatalog.reasoningEfforts[id] ?? []
    }
}

public enum ModelCatalog {
    /// 默认模型：App 各 CLI 主模型默认值、界面初始选择，以及 /v1 请求未指定
    /// model 字段时使用的模型。统一选 unlimited 档 DeepSeek V4 Flash 07/31：
    /// 全时段开放（2026-08-28 重开后无 peak 窗口）、unlimited 配额不占 Premium 池。
    public static let defaultModelID = "deepseek/deepseek-v4-flash"

    /// 指定模型在所有账号上的用量耗尽（429 配额限流）时，自动降级到的兜底模型。
    /// 统一选 unlimited 档 DeepSeek V4 Flash 07/31：unlimited 配额最宽松，
    /// 内置目录中始终可用，且与默认模型一致。Flash 也耗尽时继续降到
    /// secondaryFallbackModelID（见降级链）。
    public static let fallbackModelID = "deepseek/deepseek-v4-flash"

    /// 二级保底：Flash 耗尽后最终降到的模型。选 MiMo 2.5（full+limited 通用
    /// 默认行，与 Flash 不同 lane/pool，Flash 限流时仍可能成功；unmetered 行
    /// 建 session 不消耗额度，重试成本低）。MiMo 为降级终点，不再继续降级。
    public static let secondaryFallbackModelID = "mimo/mimo-v2.5"

    /// 官方暂停/不可用模型（机制对齐 workers PAUSED_MODELS）：出现在此名单的
    /// 模型不进入 /v1/models，请求时显式返回 unsupported_model。
    /// 与官方 `FREEBUFF_PAUSED_FREE_MODEL_IDS`（2026-09-10，5 条）一致：
    /// - meta/muse-spark-1.3-contributor：2026-09-07 撤回（404 model_not_found）；
    /// - minimax/minimax-m3：2026-08-20 从 free mode 全量撤回（成本）；
    /// - deepseek/deepseek-v4-pro：2026-08-26 撤回（成本）；
    /// - stealth/ox-alpha：2026-08-27 撤回（免费期结束）；
    /// - z-ai/glm-5.2：仅邀请解锁的推介行，已暂停。
    /// 注意：deepseek/deepseek-v4-flash **不在**此列——它是 `off_peak_only`
    /// （高峰限流，官方也仍列在 CLI 选择器里），由上游 428/429 触发降级，
    /// 而不是从列表里抹掉。动态目录刷新后由 FREEBUFF_PAUSED_FREE_MODEL_IDS 兜底。
    /// 若官方再次下架/恢复某模型，把它的 id 加回/移出即可。
    public static let pausedModels: Set<String> = [
        "meta/muse-spark-1.3-contributor",
        "minimax/minimax-m3",
        "deepseek/deepseek-v4-pro",
        "stealth/ox-alpha",
        "z-ai/glm-5.2",
    ]

    public static func isPaused(_ id: String) -> Bool { pausedModels.contains(id) }

    /// 高峰贵窗口内的缺省模型：若缺省值本身是贵价行（DeepSeek 系，或服务端
    /// `peak.modelIds` 里的行），换成目录里第一个非贵价且未暂停的行——省 Freebucks。
    ///
    /// 只在“我们自己选模型”的场合生效（请求未指定 model、Anthropic 未知模型
    /// 兜底），**绝不替换调用方显式指定的模型**。开关关闭或不在窗口内时原样返回。
    public static func effectiveDefaultModel(peak: PeakStatus) -> String {
        guard peak.shouldAvoid(defaultModelID) else { return defaultModelID }
        return firstNonPeakModel(peak: peak) ?? defaultModelID
    }

    /// 目录里第一个非贵价、未暂停的模型（顺序即内置/官方选择器顺序，
    /// GLM 5.3 Flash 打头 —— unmetered，最省）。
    public static func firstNonPeakModel(peak: PeakStatus) -> String? {
        local.first { !isPaused($0.id) && !peak.shouldAvoid($0.id) }?.id
    }

    /// 内置目录基线 = 官方**选择器列表** `FREEBUFF_MODELS`（2026-09-10 口径，6 行）。
    /// ⚠️ 不要用 `SUPPORTED_FREEBUFF_MODELS`（~13）——那是服务端“认得”的全集，
    /// 含已暂停/下架/仅网页/god-only 的行，**不是**选择器列表。
    /// 也不是 free-agents.ts 的 root agent 映射表（那是路由映射，不是可选择集）。
    /// 顺序对齐官方选择器（GLM 5.3 Flash 为默认首行，MiMo 受 UI 开关控制）。
    /// 实时刷新成功后由 applyRemote 补 displayName / 跟随上游新增。
    public static let builtin: [ModelDescriptor] = [
        .init(id: "z-ai/glm-5.3-flash", agent: "base2-free-glm-5-3-flash", category: "glm", displayName: "GLM 5.3 Flash"),
        .init(id: "deepseek/deepseek-v4-flash", agent: "base2-free-deepseek-flash", category: "standard", displayName: "DeepSeek V4 Flash 07/31"),
        .init(id: "openai/gpt-5.6-luna", agent: "base2-free-luna", category: "premium", displayName: "GPT-5.6 Luna"),
        .init(id: "mimo/mimo-v2.5", agent: "base2-free-mimo", category: "standard", displayName: "MiMo 2.5"),
        .init(id: "upstage/solar-pro4", agent: "base2-free-solar-pro4", category: "standard", displayName: "Solar Pro 4"),
        .init(id: "meta/muse-spark-1.2-contributor", agent: "base2-free-muse-spark", category: "premium", displayName: "Muse Spark 1.2"),
    ]

    /// The effective catalog: the fetched catalog merged over the built-in
    /// baseline once a refresh succeeded, the built-in baseline otherwise.
    public static var local: [ModelDescriptor] {
        box.models ?? builtin
    }

    /// 合并动态目录到内置基线（对齐 workers mergeModelTables）：
    /// 硬编码行优先不覆盖；动态新增的模型按官方选择器顺序追加。
    /// 与 workers 的唯一增强：同 id 时若内置行缺 displayName 而动态行有，
    /// 仅补充“实际模型名称”字段——不覆盖 agent/category 等已验证元数据。
    public static func applyRemote(_ fetched: [ModelDescriptor]) {
        var merged = builtin
        var indexByID = Dictionary(uniqueKeysWithValues: merged.enumerated().map { ($1.id, $0) })
        for model in fetched {
            if let index = indexByID[model.id] {
                if merged[index].displayName == nil, let name = model.displayName {
                    merged[index] = ModelDescriptor(
                        id: merged[index].id,
                        agent: merged[index].agent,
                        category: merged[index].category,
                        displayName: name
                    )
                }
            } else {
                indexByID[model.id] = merged.count
                merged.append(model)
            }
        }
        box.models = merged
    }

    public static func resetToBuiltin() {
        box.models = nil
    }

    private static let box = ModelCatalogBox()

    private final class ModelCatalogBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [ModelDescriptor]?

        var models: [ModelDescriptor]? {
            get {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
            set {
                lock.lock()
                defer { lock.unlock() }
                storage = newValue
            }
        }
    }

    /// Allowed reasoning effort rungs per model, used both to clamp incoming
    /// `reasoning_effort` values and advertised to clients via `/v1/models`.
    public static let reasoningEfforts: [String: [String]] = [
        "deepseek/deepseek-v4-flash": ["low", "high", "max"],
        "openai/gpt-5.6-luna": ["low", "medium", "high", "max"],
        "z-ai/glm-5.3-flash": ["low", "high", "max"],
        "meta/muse-spark-1.2-contributor": ["low", "medium", "high", "xhigh"],
    ]

    /// Models ordered unlimited (Unlimited) first, then premium (Premium);
    /// alphabetical within each tier so the order is stable. Paused models are
    /// excluded（对齐 workers：暂停模型不参与任何列表与额度池归类）.
    public static func sortedByGroup() -> [ModelDescriptor] {
        local.filter { !isPaused($0.id) }.sorted { lhs, rhs in
            let leftRank = lhs.group == "unlimited" ? 0 : 1
            let rightRank = rhs.group == "unlimited" ? 0 : 1
            if leftRank != rightRank { return leftRank < rightRank }
            return lhs.id < rhs.id
        }
    }

    /// The `/v1/models` payload: tier, permission, capability and reasoning
    /// metadata per model so OpenAI-compatible clients can identify and rank
    /// them. `permission`/`permission_label` 是模型权限档位（对齐 freebuff CLI
    /// 的 unlimited / premium 分组）；`category`/`category_label` 保留原始
    /// 额度池分类供旧客户端兼容。
    public static func modelsListJSON() -> String {
        let models = sortedByGroup().map { model -> String in
            let efforts = model.reasoningEfforts.map { "\"\($0)\"" }.joined(separator: ",")
            let categoryLabel = model.category == "premium" ? "高级" : (model.category == "glm" ? "GLM" : "标准")
            return "{\"id\":\"\(model.id)\",\"object\":\"model\",\"owned_by\":\"freebuff\","
                + "\"permission\":\"\(model.group)\",\"permission_label\":\"\(model.groupLabel)\","
                + "\"category\":\"\(model.category)\",\"category_label\":\"\(categoryLabel)\","
                + "\"agent\":\"\(model.agent)\",\"streaming\":true,"
                + "\"reasoning_efforts\":[\(efforts)]}"
        }.joined(separator: ",")
        return "{\"object\":\"list\",\"data\":[\(models)]}"
    }
}

public struct ServerSnapshot: Sendable {
    public let state: LocalServerState
    public let host: String
    public let port: UInt16
    public let accountCount: Int

    public init(state: LocalServerState, host: String, port: UInt16, accountCount: Int) {
        self.state = state
        self.host = host
        self.port = port
        self.accountCount = accountCount
    }
}

