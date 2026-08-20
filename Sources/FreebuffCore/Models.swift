import Foundation

/// Single source of truth for the app's marketing version, mirrored by
/// `Resources/Info.plist` (CFBundleShortVersionString / CFBundleVersion).
public enum AppInfo {
    public static let version = "0.4.0"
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
    public let id: String
    public let agent: String
    public let category: String

    public init(id: String, agent: String, category: String) {
        self.id = id
        self.agent = agent
        self.category = category
    }

    /// Stable two-tier grouping clients can rely on: "standard" (标准) vs
    /// "premium" (高级). Everything that is not explicitly standard (including
    /// the glm lineup) belongs to the premium tier.
    public var group: String {
        category == "standard" ? "standard" : "premium"
    }

    /// Human-readable label for the tier, surfaced in the model list.
    public var groupLabel: String {
        group == "standard" ? "标准" : "高级"
    }

    /// Reasoning effort rungs this model accepts (empty = unrestricted).
    public var reasoningEfforts: [String] {
        ModelCatalog.reasoningEfforts[id] ?? []
    }
}

public enum ModelCatalog {
    /// Hand-maintained baseline catalog (ids, agent mapping, tiers).
    public static let builtin: [ModelDescriptor] = [
        .init(id: "mimo/mimo-v2.5", agent: "base2-free-mimo", category: "standard"),
        .init(id: "deepseek/deepseek-v4-flash", agent: "base2-free-deepseek-flash", category: "premium"),
        .init(id: "deepseek/deepseek-v4-pro", agent: "base2-free-deepseek", category: "premium"),
        .init(id: "minimax/minimax-m3", agent: "base2-free-minimax-m3", category: "premium"),
        .init(id: "openai/gpt-5.6-luna", agent: "base2-free-luna", category: "premium"),
        .init(id: "z-ai/glm-5.2", agent: "base2-free-glm", category: "glm"),
    ]

    /// The effective catalog: the fetched catalog once a refresh succeeded,
    /// the built-in baseline otherwise.
    public static var local: [ModelDescriptor] {
        box.models ?? builtin
    }

    /// Replaces the effective catalog with `fetched` merged over the built-in
    /// baseline (built-in rows keep their verified tier/agent; newly
    /// discovered models are appended as premium).
    public static func applyRemote(_ fetched: [ModelDescriptor]) {
        let known = Set(builtin.map(\.id))
        var merged = builtin
        for model in fetched where !known.contains(model.id) {
            merged.append(model)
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
        "deepseek/deepseek-v4-pro": ["high", "max"],
        "openai/gpt-5.6-luna": ["low", "medium", "high", "max"],
        "meta/muse-spark-1.2-contributor": ["low", "medium", "high", "xhigh"],
    ]

    /// Models ordered standard (标准) first, then premium (高级); alphabetical
    /// within each tier so the order is stable.
    public static func sortedByGroup() -> [ModelDescriptor] {
        local.sorted { lhs, rhs in
            let leftRank = lhs.group == "standard" ? 0 : 1
            let rightRank = rhs.group == "standard" ? 0 : 1
            if leftRank != rightRank { return leftRank < rightRank }
            return lhs.id < rhs.id
        }
    }

    /// The `/v1/models` payload: tier, capability and reasoning metadata per
    /// model so OpenAI-compatible clients can identify and rank them.
    public static func modelsListJSON() -> String {
        let models = sortedByGroup().map { model -> String in
            let efforts = model.reasoningEfforts.map { "\"\($0)\"" }.joined(separator: ",")
            return "{\"id\":\"\(model.id)\",\"object\":\"model\",\"owned_by\":\"freebuff\","
                + "\"category\":\"\(model.group)\",\"category_label\":\"\(model.groupLabel)\","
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
