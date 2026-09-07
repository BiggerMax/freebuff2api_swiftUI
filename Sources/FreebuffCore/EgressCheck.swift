import Foundation

/// 出口 IP 自检：当前出口的地理 / ASN / 代理特征，以及与本机时区的一致性。
///
/// 数据源为 ipinfo.io 的免 key 接口（`https://ipinfo.io/json`），返回调用方
/// 出口 IP 的 `ip/city/region/country/org/timezone/hostname`。注意两点局限，
/// UI 必须如实展示、不得夸大：
///
/// 1. 权威的 VPN/proxy/Tor 标记（ipinfo `privacy` 字段）需要付费 token，
///    免 key 接口拿不到；本页的"代理/机房"结论是**启发式**（org/hostname
///    关键词），只做提醒，不做定论。
/// 2. 该请求走系统代理配置：看到的即上游看到的出口（直连或 Clash 分流后），
///    这正是我们要验证的值。
public struct EgressSnapshot: Sendable, Equatable {
    public var ip: String
    public var city: String?
    public var region: String?
    public var countryCode: String?
    public var org: String?
    public var asn: String?
    public var ipTimezone: String?
    public var hostname: String?
    /// 数据来源：`ipinfo.io`（全字段）或 `cloudflare-trace`（仅 IP+国家，降级）。
    public var source: String

    public init(
        ip: String,
        city: String? = nil,
        region: String? = nil,
        countryCode: String? = nil,
        org: String? = nil,
        asn: String? = nil,
        ipTimezone: String? = nil,
        hostname: String? = nil,
        source: String = "ipinfo.io"
    ) {
        self.ip = ip
        self.city = city
        self.region = region
        self.countryCode = countryCode
        self.org = org
        self.asn = asn
        self.ipTimezone = ipTimezone
        self.hostname = hostname
        self.source = source
    }
}

public enum EgressVerdict: String, Sendable {
    case clean
    case warning
    case risk
}

public struct EgressFinding: Sendable, Equatable, Identifiable {
    public var id: String { title }
    public var title: String
    public var detail: String
    public var verdict: EgressVerdict

    public init(title: String, detail: String, verdict: EgressVerdict) {
        self.title = title
        self.detail = detail
        self.verdict = verdict
    }
}

public enum EgressCheck {
    /// 出口查询：ipinfo 全字段优先，失败/限流自动降级到 Cloudflare trace
    ///（仅 IP+国家，无 key、无配额、极稳）。走系统代理——看到的即上游所见。
    public static func fetchSnapshot(session: URLSession = .shared) async throws -> EgressSnapshot {
        do {
            return try await fetchIpinfo(session: session)
        } catch {
            // 主源失败（最常见的是共享出口把免费配额烧完 → 429）：降级保底，
            // 至少回答"出口在哪"这个最重要的问题，而不是直接报错。
            do {
                return try await fetchCloudflareTrace(session: session)
            } catch {
                throw EgressCheckError.allSourcesFailed
            }
        }
    }

    static func fetchIpinfo(session: URLSession) async throws -> EgressSnapshot {
        var request = URLRequest(
            url: URL(string: "https://ipinfo.io/json")!,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 12
        )
        request.setValue("Freebuff2API-egress-check", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw EgressCheckError.badStatus((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ip = object["ip"] as? String, !ip.isEmpty
        else {
            throw EgressCheckError.badPayload
        }
        let org = object["org"] as? String
        return EgressSnapshot(
            ip: ip,
            city: object["city"] as? String,
            region: object["region"] as? String,
            countryCode: object["country"] as? String,
            org: org,
            asn: parseASN(from: org),
            ipTimezone: object["timezone"] as? String,
            hostname: object["hostname"] as? String,
            source: "ipinfo.io"
        )
    }

    /// 保底源：Cloudflare trace（`ip=` / `loc=` 两行，无 key、无配额）。
    /// 只回答 IP+国家；ASN/时区留空，由 evaluate 按"未知"展示。
    static func fetchCloudflareTrace(session: URLSession) async throws -> EgressSnapshot {
        let request = URLRequest(
            url: URL(string: "https://www.cloudflare.com/cdn-cgi/trace")!,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 12
        )
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8),
              let snapshot = parseCloudflareTrace(text)
        else {
            throw EgressCheckError.badStatus((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return snapshot
    }

    /// 解析 Cloudflare trace 文本（`ip=` / `loc=` 两行）；缺 IP 即失败。
    public static func parseCloudflareTrace(_ text: String) -> EgressSnapshot? {
        var ip: String?
        var country: String?
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("ip=") { ip = String(trimmed.dropFirst(3)) }
            else if trimmed.hasPrefix("loc=") { country = String(trimmed.dropFirst(4)) }
        }
        guard let ip, !ip.isEmpty else { return nil }
        return EgressSnapshot(ip: ip, countryCode: country, source: "cloudflare-trace")
    }

    /// 将底层错误翻译为中文展示（不再把英文 URLError 原文抛给用户）。
    public static func friendlyMessage(for error: Error) -> String {
        if let error = error as? EgressCheckError {
            switch error {
            case .badStatus(let code):
                return "查询服务返回 \(code)，请稍后重试"
            case .badPayload:
                return "查询响应无法解析，请稍后重试"
            case .allSourcesFailed:
                return "主备查询源都失败（网络或代理未放行），请检查代理后重试"
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut:
                return "查询超时（12 秒），可能是直连被墙或代理未接管，请检查 Clash 分流后重试"
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                return "无网络连接，请检查网络后重试"
            case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed:
                return "无法连接查询服务（DNS/连接失败），请检查代理后重试"
            default:
                return "网络错误（\(ns.code)），请稍后重试"
            }
        }
        return "检测失败：\(error.localizedDescription)"
    }

    /// 从 ipinfo `org`（形如 "AS9009 M247 Europe SRL"）解析 AS 号。
    public static func parseASN(from org: String?) -> String? {
        guard let org else { return nil }
        let trimmed = org.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.uppercased().hasPrefix("AS"),
              let space = trimmed.firstIndex(of: " ")
        else { return nil }
        let number = trimmed[trimmed.startIndex..<space].dropFirst(2)
        guard !number.isEmpty, number.allSatisfy(\.isNumber) else { return nil }
        return "AS" + number
    }

    /// 机房/云 ASN 启发式关键词（命中即"疑似机房"，未命中≠干净）。
    /// 注意："host" 等短词会误伤住宅宽带的 `host-xxx` 反解，已剔除，
    /// 用 "hosting" 覆盖机房场景。
    static let hostingKeywords: [String] = [
        "hosting", "vps", "dedicated", "datacenter", "data center",
        "cloud", "compute", "server", "colo", "colocation", "cdn",
        "m247", "leaseweb", "ovh", "hetzner", "contabo", "digitalocean",
        "linode", "vultr", "choopa", "psychz", "quadranet", "frantech",
        "amazon", "aws", "google cloud", "azure", "alibaba", "tencent",
        "oracle cloud", "bandwagon",
    ]

    /// 代理/VPN/Tor 出口启发式关键词（hostname/org 生效；命中即"疑似"）。
    static let proxyKeywords: [String] = [
        "vpn", "proxy", "tor", "exit", "relay", "anonym",
    ]

    /// org/hostname 综合判定：机房疑似 / 代理疑似（均只返回命中词，便于展示）。
    public static func hostingHits(org: String?, hostname: String?) -> [String] {
        hits(keywords: hostingKeywords, in: [org, hostname])
    }

    public static func proxyHits(org: String?, hostname: String?) -> [String] {
        hits(keywords: proxyKeywords, in: [org, hostname])
    }

    private static func hits(keywords: [String], in values: [String?]) -> [String] {
        let haystack = values.compactMap { $0 }.joined(separator: " ").lowercased()
        guard !haystack.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        return keywords.filter { haystack.contains($0) }
    }

    /// 本机时区与出口时区是否一致（大小写不敏感；任一缺失返回 nil=未知）。
    public static func timezoneConsistent(ipTimezone: String?, localTimezone: String?) -> Bool? {
        guard let ip = ipTimezone?.trimmingCharacters(in: .whitespacesAndNewlines),
              !ip.isEmpty,
              let local = localTimezone?.trimmingCharacters(in: .whitespacesAndNewlines),
              !local.isEmpty
        else { return nil }
        return ip.compare(local, options: .caseInsensitive) == .orderedSame
    }

    /// 国家 → 上游 spend 档位参考（开源口径：CN 受限 $0.5/天、SG $1/天，
    /// 其余 full-access $15/天；limited 地区 $5/天。仅供参考，非实时配额）。
    public static func spendTierNote(countryCode: String?) -> String {
        switch countryCode?.uppercased() {
        case "CN": return "受限档（约 $0.5/天）——该出口不适合跑量"
        case "SG": return "关注档（约 $1/天）"
        case nil: return "未知国家，无法判断档位"
        default: return "full-access 档（约 $15/天）"
        }
    }

    /// 综合评估：返回按严重度排序的结论行。
    public static func evaluate(_ snapshot: EgressSnapshot, localTimezone: String) -> [EgressFinding] {
        var findings: [EgressFinding] = []

        let location = [snapshot.city, snapshot.region, snapshot.countryCode]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        findings.append(EgressFinding(
            title: "出口 IP",
            detail: "\(snapshot.ip)" + (location.isEmpty ? "" : "（\(location)）")
                + " · " + spendTierNote(countryCode: snapshot.countryCode),
            verdict: snapshot.countryCode?.uppercased() == "CN" ? .risk : .clean
        ))

        let orgText = [snapshot.asn, snapshot.org].compactMap { $0 }.joined(separator: " ")
        let hosting = hostingHits(org: snapshot.org, hostname: snapshot.hostname)
        if hosting.isEmpty {
            findings.append(EgressFinding(
                title: "ASN 类型",
                detail: (orgText.isEmpty ? "未知" : orgText) + " · 未见机房关键词（启发式，非定论）",
                verdict: orgText.isEmpty ? .warning : .clean
            ))
        } else {
            findings.append(EgressFinding(
                title: "ASN 类型",
                detail: (orgText.isEmpty ? "" : orgText + " · ") + "命中机房关键词：\(hosting.joined(separator: ", "))——上游可能按 hosting 限流，建议换住宅 ISP",
                verdict: .risk
            ))
        }

        let proxy = proxyHits(org: snapshot.org, hostname: snapshot.hostname)
        if proxy.isEmpty {
            findings.append(EgressFinding(
                title: "代理标记",
                detail: "org/hostname 未见代理关键词（启发式；权威 privacy 标记需付费 API 才能确认）",
                verdict: .clean
            ))
        } else {
            findings.append(EgressFinding(
                title: "代理标记",
                detail: "命中代理关键词：\(proxy.joined(separator: ", "))——注册/建 session 可能被拒（privacy_egress），建议换干净出口",
                verdict: .risk
            ))
        }

        switch timezoneConsistent(ipTimezone: snapshot.ipTimezone, localTimezone: localTimezone) {
        case .some(true):
            findings.append(EgressFinding(
                title: "时区一致性",
                detail: "本机 \(localTimezone) 与出口 \(snapshot.ipTimezone ?? "?") 一致",
                verdict: .clean
            ))
        case .some(false):
            findings.append(EgressFinding(
                title: "时区一致性",
                detail: "本机 \(localTimezone) 与出口 \(snapshot.ipTimezone ?? "?") 不一致——上游会同时看到两个矛盾信号。系统改不了时区可在本页下方设置“上报时区”覆写为 \(snapshot.ipTimezone ?? "出口时区")",
                verdict: .warning
            ))
        case .none:
            findings.append(EgressFinding(
                title: "时区一致性",
                detail: "出口时区未知，无法比对",
                verdict: .warning
            ))
        }

        let rank: [EgressVerdict: Int] = [.risk: 0, .warning: 1, .clean: 2]
        return findings.sorted { (rank[$0.verdict] ?? 9) < (rank[$1.verdict] ?? 9) }
    }
}

public enum EgressCheckError: Error, Sendable {
    case badStatus(Int)
    case badPayload
    case allSourcesFailed
}
