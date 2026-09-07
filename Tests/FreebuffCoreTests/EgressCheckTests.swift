import Foundation
import Testing
@testable import FreebuffCore

struct EgressCheckTests {
    @Test
    func parsesASNFromOrg() {
        #expect(EgressCheck.parseASN(from: "AS9009 M247 Europe SRL") == "AS9009")
        #expect(EgressCheck.parseASN(from: "AS14061 DigitalOcean, LLC") == "AS14061")
        #expect(EgressCheck.parseASN(from: "Comcast Cable Communications, LLC") == nil)
        #expect(EgressCheck.parseASN(from: nil) == nil)
        #expect(EgressCheck.parseASN(from: "") == nil)
    }

    @Test
    func flagsHostingOrg() {
        #expect(!EgressCheck.hostingHits(org: "AS9009 M247 Europe SRL", hostname: nil).isEmpty)
        #expect(!EgressCheck.hostingHits(org: "AS14061 DigitalOcean, LLC", hostname: nil).isEmpty)
        #expect(EgressCheck.hostingHits(org: "AS7922 Comcast Cable Communications, LLC", hostname: nil).isEmpty)
        #expect(EgressCheck.hostingHits(org: nil, hostname: nil).isEmpty)
    }

    @Test
    func flagsProxyHints() {
        #expect(!EgressCheck.proxyHits(org: "Example VPN Services", hostname: nil).isEmpty)
        #expect(!EgressCheck.proxyHits(org: nil, hostname: "node-uk-01.exit.proxy.example").isEmpty)
        #expect(EgressCheck.proxyHits(org: "AS7922 Comcast Cable Communications, LLC", hostname: "c-73-1-2-3.hsd1.ca.comcast.net").isEmpty)
    }

    @Test
    func comparesTimezones() {
        #expect(EgressCheck.timezoneConsistent(ipTimezone: "Europe/London", localTimezone: "Europe/London") == true)
        #expect(EgressCheck.timezoneConsistent(ipTimezone: "Europe/London", localTimezone: "europe/london") == true)
        #expect(EgressCheck.timezoneConsistent(ipTimezone: "Europe/London", localTimezone: "Asia/Shanghai") == false)
        #expect(EgressCheck.timezoneConsistent(ipTimezone: nil, localTimezone: "Asia/Shanghai") == nil)
    }

    @Test
    func evaluatesCleanResidentialEgress() {
        let snapshot = EgressSnapshot(
            ip: "81.134.100.1",
            city: "London",
            region: "England",
            countryCode: "GB",
            org: "AS2856 British Telecommunications PLC",
            asn: "AS2856",
            ipTimezone: "Europe/London",
            hostname: "81-134-100-1.ip.btplc.com"
        )
        let findings = EgressCheck.evaluate(snapshot, localTimezone: "Europe/London")
        #expect(findings.count == 4)
        #expect(findings.allSatisfy { $0.verdict == .clean })
    }

    @Test
    func evaluatesRiskyEgressFirst() {
        let snapshot = EgressSnapshot(
            ip: "193.32.1.1",
            city: nil,
            region: nil,
            countryCode: "CN",
            org: "AS9009 M247 Europe SRL",
            asn: "AS9009",
            ipTimezone: "Europe/London",
            hostname: "vpn-exit.example"
        )
        let findings = EgressCheck.evaluate(snapshot, localTimezone: "Asia/Shanghai")
        // 按严重度排序：risk 在前，warning 收尾（本例无 clean 项）。
        #expect(findings.first?.verdict == .risk)
        #expect(findings.last?.verdict == .warning)
        #expect(findings.contains { $0.title == "ASN 类型" && $0.verdict == .risk })
        #expect(findings.contains { $0.title == "代理标记" && $0.verdict == .risk })
        #expect(findings.contains { $0.title == "时区一致性" && $0.verdict == .warning })
    }

    @Test
    func parsesCloudflareTrace() {
        let text = "fl=1053f110\nh=www.cloudflare.com\nip=62.164.143.250\ncolo=LHR\nloc=GB\nwarp=off\n"
        let snapshot = EgressCheck.parseCloudflareTrace(text)
        #expect(snapshot?.ip == "62.164.143.250")
        #expect(snapshot?.countryCode == "GB")
        #expect(snapshot?.source == "cloudflare-trace")
        #expect(snapshot?.org == nil)
        #expect(EgressCheck.parseCloudflareTrace("loc=GB\n") == nil)
    }

    @Test
    func friendlyMessagesAreChinese() {
        #expect(EgressCheck.friendlyMessage(for: EgressCheckError.allSourcesFailed).contains("代理"))
        #expect(EgressCheck.friendlyMessage(for: EgressCheckError.badStatus(429)).contains("429"))
        let timeout = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut, userInfo: nil)
        #expect(EgressCheck.friendlyMessage(for: timeout).contains("超时"))
    }

    @Test
    func evaluatesDegradedSourceGracefully() {
        // 降级源只有 IP+国家：ASN/时区按"未知"展示，不崩，且国家档位照常给出。
        let snapshot = EgressSnapshot(ip: "62.164.143.250", countryCode: "GB", source: "cloudflare-trace")
        let findings = EgressCheck.evaluate(snapshot, localTimezone: "Europe/London")
        #expect(findings.count == 4)
        #expect(findings.contains { $0.title == "ASN 类型" && $0.verdict == .warning })
        #expect(findings.contains { $0.title == "时区一致性" && $0.verdict == .warning })
    }
}
