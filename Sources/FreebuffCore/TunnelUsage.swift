import Foundation

/// A concurrency-safe handle for the UserDefaults suite used by the usage ledger.
public final class TunnelUsageDefaults: @unchecked Sendable {
    let raw: UserDefaults
    private let suiteName: String?

    public init(suiteName: String? = nil) {
        self.suiteName = suiteName
        raw = suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    public func removePersistentDomain() {
        guard let suiteName else { return }
        raw.removePersistentDomain(forName: suiteName)
    }
}

/// Usage observed while the public tunnel is enabled.
/// Traffic is measured as HTTP request and response body bytes (headers excluded).
public struct TunnelUsageSnapshot: Equatable, Sendable {
    public let date: String
    public let requestCount: Int64
    public let bytesIn: Int64
    public let bytesOut: Int64

    public var totalBytes: Int64 { bytesIn + bytesOut }

    public static let empty = TunnelUsageSnapshot(
        date: "",
        requestCount: 0,
        bytesIn: 0,
        bytesOut: 0
    )

    public init(date: String, requestCount: Int64, bytesIn: Int64, bytesOut: Int64) {
        self.date = date
        self.requestCount = requestCount
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
    }
}

/// Stores one rolling usage counter per local calendar day.
public actor TunnelUsageTracker {
    public typealias DateProvider = @Sendable () -> Date

    private enum Key {
        static let date = "tunnel.usage.date"
        static let requestCount = "tunnel.usage.requestCount"
        static let bytesIn = "tunnel.usage.bytesIn"
        static let bytesOut = "tunnel.usage.bytesOut"
    }

    private let defaults: TunnelUsageDefaults
    private let calendar: Calendar
    private let dateProvider: DateProvider
    private var date: String
    private var requestCount: Int64
    private var bytesIn: Int64
    private var bytesOut: Int64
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
            self.requestCount = Int64(defaults.raw.integer(forKey: Key.requestCount))
            self.bytesIn = Int64(defaults.raw.integer(forKey: Key.bytesIn))
            self.bytesOut = Int64(defaults.raw.integer(forKey: Key.bytesOut))
        } else {
            self.requestCount = 0
            self.bytesIn = 0
            self.bytesOut = 0
            Self.persist(
                defaults: defaults.raw,
                date: currentDate,
                requestCount: 0,
                bytesIn: 0,
                bytesOut: 0
            )
        }
    }

    public func recordRequest(bytesIn: Int64) {
        rotateIfNeeded()
        requestCount += 1
        self.bytesIn += max(0, bytesIn)
        persist()
    }

    public func recordResponse(bytesOut: Int64) {
        rotateIfNeeded()
        self.bytesOut += max(0, bytesOut)
        pendingPersistBytes += max(0, bytesOut)
        if pendingPersistBytes >= Self.persistFlushThreshold {
            persist()
            pendingPersistBytes = 0
        }
    }

    /// 把尚未落盘的流式出站字节写入持久层（流消费结束/中断时调用）。
    public func flush() {
        guard pendingPersistBytes > 0 else { return }
        persist()
        pendingPersistBytes = 0
    }

    public func snapshot() -> TunnelUsageSnapshot {
        rotateIfNeeded()
        return TunnelUsageSnapshot(
            date: date,
            requestCount: requestCount,
            bytesIn: bytesIn,
            bytesOut: bytesOut
        )
    }

    private func rotateIfNeeded() {
        let currentDate = Self.dateKey(for: dateProvider(), calendar: calendar)
        guard currentDate != date else { return }
        date = currentDate
        requestCount = 0
        bytesIn = 0
        bytesOut = 0
        pendingPersistBytes = 0
        persist()
    }

    private func persist() {
        Self.persist(
            defaults: defaults.raw,
            date: date,
            requestCount: requestCount,
            bytesIn: bytesIn,
            bytesOut: bytesOut
        )
    }

    private static func persist(
        defaults: UserDefaults,
        date: String,
        requestCount: Int64,
        bytesIn: Int64,
        bytesOut: Int64
    ) {
        defaults.set(date, forKey: Key.date)
        defaults.set(requestCount, forKey: Key.requestCount)
        defaults.set(bytesIn, forKey: Key.bytesIn)
        defaults.set(bytesOut, forKey: Key.bytesOut)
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
