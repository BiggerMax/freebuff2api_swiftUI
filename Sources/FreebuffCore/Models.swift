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
    /// 统一选 unlimited 档 DeepSeek V4 Flash 07/31：全时段可用、unlimited 配额
    /// 最宽松，内置目录中始终可用，且与默认模型一致。
    public static let fallbackModelID = "deepseek/deepseek-v4-flash"

    /// 官方暂停/不可用模型（机制对齐 workers PAUSED_MODELS）：出现在此名单的
    /// 模型不进入 /v1/models，请求时显式返回 unsupported_model。
    /// - stealth/ox-alpha：2026-08-27 从 free mode 撤回（免费期结束）；
    /// - minimax/minimax-m3：2026-08-20 下架（成本原因）；
    /// - deepseek/deepseek-v4-pro：2026-08-26 下架（由 GLM 5.3 Flash 接替）。
    /// 三者均为暂停而非删除——已保存过这些选择的客户端仍会请求，这里让请求
    /// 显式拒绝而不是静默失败。动态目录刷新后由 FREEBUFF_PAUSED_FREE_MODEL_IDS
    /// 兜底。若官方再次下架/恢复某模型，把它的 id 加回/移出即可。
    public static let pausedModels: Set<String> = [
        "stealth/ox-alpha",
        "minimax/minimax-m3",
        "deepseek/deepseek-v4-pro",
    ]

    public static func isPaused(_ id: String) -> Bool { pausedModels.contains(id) }

    /// Hand-maintained baseline catalog (ids, agent mapping, tiers), 对齐
    /// freebuff CLI 选择器（FREEBUFF_MODELS，2026-08-30 口径）：
    /// - Unlimited（无限额度）：GLM 5.3 Flash / MiMo 2.5 / DeepSeek V4 Flash 07/31；
    /// - Premium（每日 Premium 池）：GPT-5.6 Luna / Solar Pro 4。
    /// 顺序对齐官方选择器（GLM 5.3 Flash 为官方默认首选行）。
    /// The effective catalog is always this baseline; the model center only
    /// shows these verified models.
    public static let builtin: [ModelDescriptor] = [
        .init(id: "z-ai/glm-5.3-flash", agent: "base2-free-glm-5-3-flash", category: "glm", displayName: "GLM 5.3 Flash"),
        .init(id: "openai/gpt-5.6-luna", agent: "base2-free-luna", category: "premium", displayName: "GPT-5.6 Luna"),
        .init(id: "deepseek/deepseek-v4-flash", agent: "base2-free-deepseek-flash", category: "standard", displayName: "DeepSeek V4 Flash 07/31"),
        .init(id: "mimo/mimo-v2.5", agent: "base2-free-mimo", category: "standard", displayName: "MiMo 2.5"),
        .init(id: "upstage/solar-pro4", agent: "base2-free-solar-pro4", category: "premium", displayName: "Solar Pro 4"),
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

public struct ChatMessage: Identifiable, Codable, Hashable, Sendable {
    public enum Role: String, Codable, Sendable {
        case system
        case user
        case assistant
    }

    public let id: UUID
    public let role: Role
    public var content: String

    public init(id: UUID = UUID(), role: Role, content: String) {
        self.id = id
        self.role = role
        self.content = content
    }
}
