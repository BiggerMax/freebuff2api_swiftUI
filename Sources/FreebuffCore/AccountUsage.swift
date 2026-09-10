import Foundation
import CryptoKit

/// Per-account usage observed on the local API, aggregated per local calendar
/// day. Bytes are HTTP request/response body bytes (headers excluded), the
/// same measurement the global tunnel ledger uses.
public struct AccountUsageCounters: Equatable, Sendable {
    public let requestCount: Int64
    public let bytesIn: Int64
    public let bytesOut: Int64

    public var totalBytes: Int64 { bytesIn + bytesOut }

    public static let zero = AccountUsageCounters(requestCount: 0, bytesIn: 0, bytesOut: 0)

    public init(requestCount: Int64, bytesIn: Int64, bytesOut: Int64) {
        self.requestCount = requestCount
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
    }
}

/// A usage row for one configured account: today's ledger merged with the
/// account's current session and cooling state.
public struct AccountUsageEntry: Identifiable, Sendable, Equatable {
    public let maskedToken: String
    public let requestCount: Int64
    public let bytesIn: Int64
    public let bytesOut: Int64
    public let model: String?
    public let expiresAt: Date?
    public let isCooling: Bool
    public let coolsUntil: Date?
    public let lastUsedAt: Date?
    /// 新计费（2026-09 起）：该号观测到的 Freebucks 余额与每日池余量。
    /// 未观测到 freebucks（旧服务端 / 未进入 rollout）时为 nil。
    public let freebucksBalance: Double?
    public let freebucksDailyRemaining: Double?
    public let planId: String?
    /// 该号观测到的会话单价表（模型 → 当前单价，已含高峰附加费）；
    /// 旧计费 / 未观测时为空。
    public let freebucksPrices: [String: Double]
    /// 该号是否免额度（quotaExempt）：免额度时余额不限制可开次数。
    public let freebucksQuotaExempt: Bool

    public var id: String { maskedToken }
    public var totalBytes: Int64 { bytesIn + bytesOut }

    public init(
        maskedToken: String,
        requestCount: Int64,
        bytesIn: Int64,
        bytesOut: Int64,
        model: String?,
        expiresAt: Date?,
        isCooling: Bool,
        coolsUntil: Date?,
        lastUsedAt: Date?,
        freebucksBalance: Double? = nil,
        freebucksDailyRemaining: Double? = nil,
        planId: String? = nil,
        freebucksPrices: [String: Double] = [:],
        freebucksQuotaExempt: Bool = false
    ) {
        self.maskedToken = maskedToken
        self.requestCount = requestCount
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
        self.model = model
        self.expiresAt = expiresAt
        self.isCooling = isCooling
        self.coolsUntil = coolsUntil
        self.lastUsedAt = lastUsedAt
        self.freebucksBalance = freebucksBalance
        self.freebucksDailyRemaining = freebucksDailyRemaining
        self.planId = planId
        self.freebucksPrices = freebucksPrices
        self.freebucksQuotaExempt = freebucksQuotaExempt
    }
}

/// Stores one rolling usage counter per token per local calendar day.
/// Tokens are referenced by their SHA-256 hex digest — raw tokens are never
/// written to UserDefaults.
public actor AccountUsageTracker {
    public typealias DateProvider = @Sendable () -> Date

    private enum Key {
        static let date = "account.usage.date"
        static let ledger = "account.usage.ledger"
    }

    private let defaults: TunnelUsageDefaults
    private let calendar: Calendar
    private let dateProvider: DateProvider
    private var date: String
    private var ledger: [String: AccountUsageCounters]
    /// 尚未落盘的流式出站字节（节流：达到阈值或 flush 才写 UserDefaults）。
    private var pendingPersistBytes: Int64 = 0
    /// 流式字节记账的落盘阈值：长流不必每个 chunk 都写一次持久层。
    private static let persistFlushThreshold: Int64 = 64 * 1024

    public init(
        defaults: TunnelUsageDefaults = TunnelUsageDefaults(),
        calendar: Calendar = .autoupdatingCurrent,
        dateProvider: @escaping DateProvider = { Date() }
    ) {
        self.defaults = defaults
        self.calendar = calendar
        self.dateProvider = dateProvider

        let currentDate = Self.dateKey(for: dateProvider(), calendar: calendar)
        let storedDate = defaults.raw.string(forKey: Key.date)
        self.date = currentDate
        if storedDate == currentDate {
            self.ledger = Self.decode(defaults.raw.string(forKey: Key.ledger))
        } else {
            self.ledger = [:]
            defaults.raw.set(currentDate, forKey: Key.date)
            defaults.raw.removeObject(forKey: Key.ledger)
        }
    }

    /// Counts one request served by `token`, attributing the request body size.
    public func recordRequest(token: String, bytesIn: Int64) {
        rotateIfNeeded()
        let key = Self.storageKey(for: token)
        let current = ledger[key] ?? .zero
        ledger[key] = AccountUsageCounters(
            requestCount: current.requestCount + 1,
            bytesIn: current.bytesIn + max(0, bytesIn),
            bytesOut: current.bytesOut
        )
        persist()
    }

    /// Attributes response body bytes to `token`.
    public func recordBytesOut(token: String, bytes: Int64) {
        rotateIfNeeded()
        let key = Self.storageKey(for: token)
        let current = ledger[key] ?? .zero
        ledger[key] = AccountUsageCounters(
            requestCount: current.requestCount,
            bytesIn: current.bytesIn,
            bytesOut: current.bytesOut + max(0, bytes)
        )
        pendingPersistBytes += max(0, bytes)
        if pendingPersistBytes >= Self.persistFlushThreshold {
            persist()
            pendingPersistBytes = 0
        }
    }

    /// 把尚未落盘的流式记账写入持久层（流消费结束/中断时调用）。
    public func flush() {
        guard pendingPersistBytes > 0 else { return }
        persist()
        pendingPersistBytes = 0
    }

    /// Wraps a response stream so every emitted chunk is counted for `token`.
    nonisolated public func trackedStream(token: String, stream: AsyncThrowingStream<Data, Error>) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    for try await chunk in stream {
                        await self.recordBytesOut(token: token, bytes: Int64(chunk.count))
                        continuation.yield(chunk)
                    }
                    await self.flush()
                    continuation.finish()
                } catch {
                    // 流被取消/中断也要把已累计的字节落盘，避免长流丢失整段记账。
                    await self.flush()
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    /// Today's ledger keyed by token storage key.
    public func snapshot() -> [String: AccountUsageCounters] {
        rotateIfNeeded()
        return ledger
    }

    /// Stable, reversible-free key for a token (SHA-256 hex digest).
    public static func storageKey(for token: String) -> String {
        let digest = SHA256.hash(data: Data(token.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func rotateIfNeeded() {
        let currentDate = Self.dateKey(for: dateProvider(), calendar: calendar)
        guard currentDate != date else { return }
        date = currentDate
        ledger = [:]
        pendingPersistBytes = 0
        persist()
    }

    private func persist() {
        defaults.raw.set(date, forKey: Key.date)
        defaults.raw.set(Self.encode(ledger), forKey: Key.ledger)
    }

    private static func encode(_ ledger: [String: AccountUsageCounters]) -> String {
        let dict = ledger.mapValues { [$0.requestCount, $0.bytesIn, $0.bytesOut] }
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func decode(_ raw: String?) -> [String: AccountUsageCounters] {
        guard let raw, let data = raw.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        var result: [String: AccountUsageCounters] = [:]
        for (key, value) in dict {
            guard let values = value as? [Any], values.count >= 3 else { continue }
            let numbers = values.compactMap { ($0 as? NSNumber)?.int64Value }
            guard numbers.count >= 3 else { continue }
            result[key] = AccountUsageCounters(requestCount: numbers[0], bytesIn: numbers[1], bytesOut: numbers[2])
        }
        return result
    }

    private static func dateKey(for date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0
        )
    }
}
