import Foundation

// MARK: - 正常客户端行为层（对齐 workers v1.8.8.1，逆向官方 CLI 源码）
//
//   - 稳定指纹：主机级永不变化的 fingerprintId（enhanced- 前缀，
//     官方用硬件序列号/MAC/机器ID 哈希；本地用平台+种子派生稳定哈希，
//     关键是“同机跨账号一致”——按 token 派生呈现多设备是农场特征）；
//   - 广告链：官方免费推理靠广告支撑，每次会话前 POST /ads 拉取 +
//     POST /ads/impression 上报曝光，失败静默；
//   - usage 触碰：官方客户端启动会查 /api/v1/usage，补上让调用面更完整。
//
// 本文件的节流缓存（behaviorCache）与广告 sessionId 表（adSessionIDs）、
// CLI User-Agent、指纹种子等**存储属性**保留在 FreebuffCore.swift 主文件中
//（Swift 不允许扩展声明存储属性），本文件只承载全部行为层方法。

extension FreebuffService {
    /// 稳定指纹：主机级稳定，同机跨账号一致（FNV-1a 双种子 + hex，
    /// enhanced- 前缀，与 workers 的 `hostStableFingerprint` 算法逐位一致）。
    /// 开源依据 cli/src/utils/fingerprint.ts：官方用 machineId+MAC 做确定性
    /// enhanced- 指纹；按 token 派生会让同机 N 账号呈现 N 台设备（农场形状），
    /// 主机级才是“一台机器多账号”的诚实形状。可经 FREEBUFF_FINGERPRINT_SEED 固定。
    nonisolated static func hostStableFingerprint() -> String {
        var h1: UInt32 = 0x811c_9dc5
        var h2: UInt32 = 0x0100_0193
        #if os(macOS)
        let platform = "darwin"
        #elseif os(Windows)
        let platform = "win32"
        #else
        let platform = "linux"
        #endif
        let seed = "freebuff-fp-v2:" + platform + ":" + hostFingerprintSeed
        for byte in seed.utf8 {
            h1 = (h1 ^ UInt32(byte)) &* 0x0100_0193
            h2 = (h2 ^ UInt32(byte)) &* 0x85eb_ca6b
        }
        return String(format: "enhanced-%08x%08x", h1, h2)
    }
    /// 兼容旧调用：忽略 token，永远返回主机级指纹。
    nonisolated static func stableFingerprint(_ token: String) -> String {
        hostStableFingerprint()
    }
    /// 会话级稳定 client_id：主机指纹 + instanceId 派生，同 session 内稳定。
    /// 旧代码按 runID 派生会让同 session 每个 run 不同 client，形同多端抢占。
    nonisolated static func clientIdForSession(instanceID: String) -> String {
        var h1: UInt32 = 0x811c_9dc5
        var h2: UInt32 = 0x0100_0193
        let seed = "freebuff-client-v1:" + hostStableFingerprint() + ":" + instanceID
        for byte in seed.utf8 {
            h1 = (h1 ^ UInt32(byte)) &* 0x0100_0193
            h2 = (h2 ^ UInt32(byte)) &* 0x85eb_ca6b
        }
        return String(format: "cli-%08x%08x", h1, h2)
    }
    /// 广告链浏览器-like UA（common/src/util/ad-user-agent.ts，Chrome 151；
    /// Gravity 用它做 bot 过滤，拍卖与曝光必须一致）。
    nonisolated static func browserLikeAdUserAgent() -> String {
        let v = "151.0.0.0"
        #if os(macOS)
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(v) Safari/537.36"
        #elseif os(Windows)
        return "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(v) Safari/537.36"
        #else
        return "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(v) Safari/537.36"
        #endif
    }
    nonisolated static func realDeviceInfo() -> [String: String] {
        #if os(macOS)
        let os = "macos"
        #elseif os(Windows)
        let os = "windows"
        #else
        let os = "linux"
        #endif
        // 时区走上报身份（默认跟随系统；系统改不了时可在"出口自检"页覆写）。
        let timezone = ClientIdentity.effectiveTimezone()
        let locale = Locale.current.identifier.isEmpty ? "en-US" : Locale.current.identifier
        return ["os": os, "timezone": timezone, "locale": locale]
    }
    /// 每个 token 一个稳定的广告 sessionId（官方用 chatSessionId，非每次随机）。
    func adSessionID(for token: String) -> String {
        if let id = adSessionIDs[token] { return id }
        let id = UUID().uuidString
        adSessionIDs[token] = id
        return id
    }

    func behaviorDue(_ key: String, now: Date = Date()) -> Bool {
        if let last = behaviorCache[key], now.timeIntervalSince(last) < Self.behaviorCacheTTL {
            return false
        }
        behaviorCache[key] = now
        return true
    }

    /// 广告链 + usage 触碰（30 分钟节流，失败静默——绝不因行为层失败影响业务请求）。
    /// 对齐 cli/src/hooks/use-gravity-ad.ts：body 用浏览器-like UA + 真实 device，
    /// sessionId 稳定；曝光带 userAgent/os/clientEventId + x-freebuff-event-id 去重头。
    func runNormalClientBehavior(token: String) async {
        let fingerprint = Self.hostStableFingerprint()
        if behaviorDue("ads:" + token) {
            do {
                let adUA = Self.browserLikeAdUserAgent()
                let device = Self.realDeviceInfo()
                let adBody = try JSONSerialization.data(withJSONObject: [
                    "provider": "gravity",
                    "sessionId": adSessionID(for: token),
                    "surface": "waiting_room",
                    "device": device,
                    "userAgent": adUA,
                ])
                let ad = try await upstream.request(
                    path: "/api/v1/ads",
                    method: "POST",
                    token: token,
                    body: adBody,
                    headers: ["User-Agent": Self.cliUserAgent]
                )
                if ad.statusCode == 200,
                   let object = try? jsonObject(ad.data),
                   let ads = object["ads"] as? [[String: Any]],
                   let impUrl = ads.first?["impUrl"] as? String {
                    let clientEventId = UUID().uuidString
                    let impressionBody = try JSONSerialization.data(withJSONObject: [
                        "impUrl": impUrl,
                        "mode": "free",
                        "userAgent": adUA,
                        "os": device["os"] ?? "macos",
                        "clientEventId": clientEventId,
                    ])
                    _ = try? await upstream.request(
                        path: "/api/v1/ads/impression",
                        method: "POST",
                        token: token,
                        body: impressionBody,
                        headers: ["User-Agent": Self.cliUserAgent, "x-freebuff-event-id": clientEventId]
                    )
                }
            } catch {}
        }
        if behaviorDue("usage:" + token) {
            do {
                let usageBody = try JSONSerialization.data(withJSONObject: ["fingerprintId": fingerprint])
                let resp = try await upstream.request(
                    path: "/api/v1/usage",
                    method: "POST",
                    token: token,
                    body: usageBody
                )
                // 接住响应（成功或 4xx）：解析 premium 额度并按账号存储。
                // 失败静默——绝不因行为层失败影响业务请求。
                if let object = try? jsonObject(resp.data) {
                    recordPremiumQuota(token: token, status: resp.statusCode, object: object)
                } else if resp.statusCode != 200 {
                    recordPremiumQuota(token: token, status: resp.statusCode, object: ["_raw": String(data: resp.data, encoding: .utf8) ?? ""])
                }
            } catch {}
        }
    }
}