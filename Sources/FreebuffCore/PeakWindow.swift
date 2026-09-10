import Foundation

/// 高峰贵窗口：口径与上游 `common/src/constants/freebuff-peak-hours.ts` 一致。
///
/// ```
/// DEEPSEEK_PEAK_HOUR_RANGES_UTC = [[1, 4], [6, 10]]   两段 DeepSeek 贵价时段
/// DEEPSEEK_EXPENSIVE_WINDOW_LEAD_HOURS = 1            提前 1 小时起算
/// → DEEPSEEK_EXPENSIVE_WINDOW_UTC = [0, 10)           合并为一段
/// ```
///
/// 两点容易搞错、都不能省：
/// - **北京周末全天非高峰**（DeepSeek 只在工作日收贵价）；
/// - **两段高峰之间的 04:00–06:00 缺口照旧算在窗口内**：放行的一小时会话会直接
///   撞进第二段高峰，跳过比利用更便宜——上游把这段并成一个窗口就是为了这个。
///
/// 窗口不跨午：起点 ≥ 00:00 UTC，所以结束时刻总在同一 UTC 日的 10:00。
public enum PeakWindow {
    public static let startHourUTC = 0
    public static let endHourUTC = 10

    /// 必须显式用 UTC 日历：`Calendar.component(.hour:)` 默认按**运行进程的本地
    /// 时区**取值，写在上游那条“窗口是 UTC 的”注释旁边的坑就在这里——同一份
    /// 判定在一台 UTC+8 的机器上会把 09:59 UTC 读成 17:59，整段窗口全判错。
    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }()

    /// 北京时区（UTC+8）的周末判断——上游 `isBeijingWeekend` 的同一算法：
    /// 把瞬间平移到北京时间后，用 **UTC 日历**读星期，避免再次引入本地时区。
    static func isBeijingWeekend(_ at: Date) -> Bool {
        let beijing = Date(timeIntervalSince1970: at.timeIntervalSince1970 + 8 * 60 * 60)
        let weekday = utcCalendar.component(.weekday, from: beijing)
        // Calendar weekday: 1 = 周日, 7 = 周六
        return weekday == 1 || weekday == 7
    }

    /// 是否处于贵窗口（半开区间 `[0, 10)` UTC，所以 10:00 已经在外）。
    public static func isActive(at: Date = Date()) -> Bool {
        if isBeijingWeekend(at) { return false }
        let hour = utcCalendar.component(.hour, from: at)
        return hour >= startHourUTC && hour < endHourUTC
    }

    /// 窗口关闭时刻（同一 UTC 日的 10:00）；不在窗口内返回 nil。
    public static func endsAt(at: Date = Date()) -> Date? {
        guard isActive(at: at) else { return nil }
        var components = utcCalendar.dateComponents([.year, .month, .day], from: at)
        components.hour = endHourUTC
        components.minute = 0
        components.second = 0
        return utcCalendar.date(from: components)
    }

    /// DeepSeek 系（含 `fireworks/deepseek-*` 等转发行）：高峰附加费只挂在这些行上。
    public static func isDeepSeekFamily(_ modelID: String) -> Bool {
        modelID.range(of: "deepseek", options: .caseInsensitive) != nil
    }
}

/// 「避开高峰贵窗口」的当前判定结果：本地窗口 + 服务端权威 peak 名单 + 开关。
///
/// 判定优先级（与 workers 的 `isPeakPricedModel` 一致）：
/// 1. 服务端观测到的 `freebucks.peak.modelIds`（权威，可能含非 DeepSeek 行）；
/// 2. 本地窗口回退：DeepSeek 系 && 处于贵窗口内。
public struct PeakStatus: Sendable, Equatable {
    public let avoidPeakEnabled: Bool
    public let active: Bool
    public let endsAt: Date?
    public let observedPeakRows: [String]

    public init(avoidPeakEnabled: Bool, at: Date = Date(), observedPeakRows: Set<String> = []) {
        self.avoidPeakEnabled = avoidPeakEnabled
        self.active = PeakWindow.isActive(at: at)
        self.endsAt = PeakWindow.endsAt(at: at)
        self.observedPeakRows = observedPeakRows.sorted()
    }

    public func isPeakPriced(_ modelID: String) -> Bool {
        if observedPeakRows.contains(modelID) { return true }
        return active && PeakWindow.isDeepSeekFamily(modelID)
    }

    /// 是否应避开该模型（开关关闭时一律不避开）。
    public func shouldAvoid(_ modelID: String) -> Bool {
        avoidPeakEnabled && isPeakPriced(modelID)
    }
}
