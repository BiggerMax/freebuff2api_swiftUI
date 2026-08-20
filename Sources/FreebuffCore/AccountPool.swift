import Foundation

public struct AccountPoolStatus: Sendable, Equatable {
    public let total: Int
    public let available: Int
    public let coolingDown: Int

    public init(total: Int, available: Int, coolingDown: Int) {
        self.total = total
        self.available = available
        self.coolingDown = coolingDown
    }
}

public struct AccountDetail: Sendable, Equatable, Identifiable {
    public let maskedID: String
    public let isCooling: Bool
    public let coolsUntil: Date?
    public let consecutiveFailures: Int
    public let lastUsed: Date?

    public var id: String { maskedID }

    public init(
        maskedID: String,
        isCooling: Bool,
        coolsUntil: Date?,
        consecutiveFailures: Int,
        lastUsed: Date?
    ) {
        self.maskedID = maskedID
        self.isCooling = isCooling
        self.coolsUntil = coolsUntil
        self.consecutiveFailures = consecutiveFailures
        self.lastUsed = lastUsed
    }
}

public struct AccountPool: Sendable {
    private var tokens: [String] = []
    private var cooldowns: [String: Date] = [:]
    private var lastUsed: [String: Date] = [:]
    private var consecutiveFailures: [String: Int] = [:]

    public init(tokens: [String] = []) {
        configure(tokens: tokens)
    }

    public var count: Int { tokens.count }

    /// All configured tokens, in configuration order.
    public var allTokens: [String] { tokens }

    public mutating func configure(tokens newTokens: [String]) {
        var seen = Set<String>()
        tokens = newTokens
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count > 8 && seen.insert($0).inserted }
        cooldowns = cooldowns.filter { tokens.contains($0.key) }
        lastUsed = lastUsed.filter { tokens.contains($0.key) }
        consecutiveFailures = consecutiveFailures.filter { tokens.contains($0.key) }
    }

    /// Accounts ranked by preference: session-owner first, then least-recently-used.
    /// If every account is cooling down, returns an empty list.
    public mutating func orderedCandidates(preferredToken: String? = nil, now: Date = Date()) -> [String] {
        cooldowns = cooldowns.filter { $0.value > now }
        let available = tokens.filter { cooldowns[$0] == nil }
        guard !available.isEmpty else { return [] }

        var result: [String] = []
        if let preferredToken, available.contains(preferredToken) {
            result.append(preferredToken)
        }
        let leastRecentlyUsed = available.sorted {
            (lastUsed[$0] ?? .distantPast) < (lastUsed[$1] ?? .distantPast)
        }
        for token in leastRecentlyUsed where !result.contains(token) {
            result.append(token)
        }
        if let primary = result.first {
            lastUsed[primary] = now
        }
        return result
    }

    public mutating func markCooldown(token: String, for duration: TimeInterval, now: Date = Date()) {
        guard tokens.contains(token), duration > 0 else { return }
        cooldowns[token] = now.addingTimeInterval(duration)
    }

    public mutating func recordUsage(token: String, now: Date = Date()) {
        guard tokens.contains(token) else { return }
        lastUsed[token] = now
        consecutiveFailures[token] = 0
    }

    public mutating func recordFailure(token: String) {
        guard tokens.contains(token) else { return }
        consecutiveFailures[token, default: 0] += 1
    }

    public mutating func removeToken(_ token: String) {
        tokens.removeAll { $0 == token }
        cooldowns.removeValue(forKey: token)
        lastUsed.removeValue(forKey: token)
        consecutiveFailures.removeValue(forKey: token)
    }

    public func retryAfter(now: Date = Date()) -> TimeInterval? {
        cooldowns.values
            .map { $0.timeIntervalSince(now) }
            .filter { $0 > 0 }
            .min()
    }

    public func status(now: Date = Date()) -> AccountPoolStatus {
        let cooling = cooldowns.values.filter { $0 > now }.count
        return AccountPoolStatus(total: tokens.count, available: tokens.count - cooling, coolingDown: cooling)
    }

    /// Per-account detail rows, ordered the same as the configured tokens.
    public func details(now: Date = Date()) -> [AccountDetail] {
        tokens.map { token in
            var isCooling = false
            var coolsUntil: Date?
            if let until = cooldowns[token], until > now {
                isCooling = true
                coolsUntil = until
            }
            return AccountDetail(
                maskedID: Self.maskedID(for: token),
                isCooling: isCooling,
                coolsUntil: coolsUntil,
                consecutiveFailures: consecutiveFailures[token] ?? 0,
                lastUsed: lastUsed[token]
            )
        }
    }

    public func token(at index: Int) -> String? {
        guard tokens.indices.contains(index) else { return nil }
        return tokens[index]
    }

    public static func maskedID(for token: String) -> String {
        guard token.count > 8 else { return String(repeating: "•", count: token.count) }
        return "\(token.prefix(4))••••\(token.suffix(4))"
    }
}
