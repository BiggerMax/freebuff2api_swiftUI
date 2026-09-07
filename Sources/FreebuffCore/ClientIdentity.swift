import Foundation

/// 上报身份：发往上游的时区（device 字段、广告链）默认**自动跟随出口 IP**；
/// 系统时区不能改（如人在国内、出口在英国）时，自动同步为出口地时区，
/// 消除"设备时区 vs 出口 IP"矛盾信号。只影响上报值，不碰系统设置。
public enum TimezoneMode: String, Sendable, CaseIterable {
    /// 跟随系统时区（旧行为）。
    case system
    /// 每次出口自检后同步为出口 IP 时区（默认）。
    case auto
    /// 手动指定 IANA 时区。
    case manual
}

public enum ClientIdentity {
    private static let modeKey = "freebuff.timezoneMode"
    private static let manualKey = "freebuff.reportedTimezone"
    private static let autoKey = "freebuff.autoTimezone"

    /// 时区模式（默认 auto）。
    public static var timezoneMode: TimezoneMode {
        get {
            TimezoneMode(rawValue: UserDefaults.standard.string(forKey: modeKey) ?? "") ?? .auto
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: modeKey)
        }
    }

    /// 手动指定的时区（manual 模式用；nil/空 = 未设置）。
    /// 键名沿用旧版"上报时区覆写"，老版本升级后自动成为手动值。
    public static var reportedTimezoneOverride: String? {
        get {
            let raw = UserDefaults.standard.string(forKey: manualKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let raw, !raw.isEmpty else { return nil }
            return raw
        }
        set {
            if let value = newValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                UserDefaults.standard.set(value, forKey: manualKey)
            } else {
                UserDefaults.standard.removeObject(forKey: manualKey)
            }
        }
    }

    /// 最近一次出口自检同步到的出口时区（auto 模式用）。
    public static var autoTimezone: String? {
        get {
            let raw = UserDefaults.standard.string(forKey: autoKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let raw, !raw.isEmpty else { return nil }
            return raw
        }
        set {
            if let value = newValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                UserDefaults.standard.set(value, forKey: autoKey)
            } else {
                UserDefaults.standard.removeObject(forKey: autoKey)
            }
        }
    }

    /// 记录出口时区（非法值拒绝，保证存量永远可用）。
    /// 返回是否实际更新。
    @discardableResult
    public static func noteAutoTimezone(_ identifier: String?) -> Bool {
        guard let id = identifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty, isValidTimezone(id)
        else { return false }
        autoTimezone = id
        return true
    }

    /// 是否为系统认可的 IANA 时区。
    public static func isValidTimezone(_ identifier: String) -> Bool {
        TimeZone(identifier: identifier.trimmingCharacters(in: .whitespacesAndNewlines)) != nil
    }

    /// 纯函数：按模式解析生效时区。非法值逐级回退，最终美西保底。
    public static func resolveTimezone(
        system: String,
        mode: TimezoneMode,
        manual: String?,
        auto: String?
    ) -> String {
        switch mode {
        case .manual:
            if let m = manual?.trimmingCharacters(in: .whitespacesAndNewlines),
               !m.isEmpty, isValidTimezone(m) {
                return m
            }
        case .auto:
            if let a = auto?.trimmingCharacters(in: .whitespacesAndNewlines),
               !a.isEmpty, isValidTimezone(a) {
                return a
            }
        case .system:
            break
        }
        let s = system.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty, isValidTimezone(s) { return s }
        return "America/Los_Angeles"
    }

    /// 当前实际生效的上报时区。
    public static func effectiveTimezone() -> String {
        resolveTimezone(
            system: TimeZone.current.identifier,
            mode: timezoneMode,
            manual: reportedTimezoneOverride,
            auto: autoTimezone
        )
    }

    /// 常用预设（出口地时区）。
    public static let presets = [
        "Europe/London",
        "America/Los_Angeles",
        "America/New_York",
        "Asia/Singapore",
        "Asia/Tokyo",
    ]
}
