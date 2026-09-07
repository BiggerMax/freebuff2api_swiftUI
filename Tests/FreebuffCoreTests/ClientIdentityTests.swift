import Foundation
import Testing
@testable import FreebuffCore

struct ClientIdentityTests {
    @Test
    func validatesTimezoneIdentifiers() {
        #expect(ClientIdentity.isValidTimezone("Europe/London"))
        #expect(ClientIdentity.isValidTimezone("America/Los_Angeles"))
        #expect(!ClientIdentity.isValidTimezone("Mars/Olympus"))
        #expect(!ClientIdentity.isValidTimezone(""))
        #expect(!ClientIdentity.isValidTimezone("  "))
    }

    @Test
    func resolvesManualFirst() {
        #expect(ClientIdentity.resolveTimezone(system: "Asia/Shanghai", mode: .manual, manual: "Europe/London", auto: nil) == "Europe/London")
        // 非法手动值回退系统。
        #expect(ClientIdentity.resolveTimezone(system: "Asia/Shanghai", mode: .manual, manual: "Mars/Olympus", auto: nil) == "Asia/Shanghai")
        #expect(ClientIdentity.resolveTimezone(system: "Asia/Shanghai", mode: .manual, manual: "", auto: nil) == "Asia/Shanghai")
    }

    @Test
    func resolvesAutoEgress() {
        #expect(ClientIdentity.resolveTimezone(system: "Asia/Shanghai", mode: .auto, manual: nil, auto: "Europe/London") == "Europe/London")
        // 尚无同步值时回退系统（首检前行为）。
        #expect(ClientIdentity.resolveTimezone(system: "Asia/Shanghai", mode: .auto, manual: nil, auto: nil) == "Asia/Shanghai")
        // 非法同步值不采用。
        #expect(ClientIdentity.resolveTimezone(system: "Asia/Shanghai", mode: .auto, manual: nil, auto: "Nope/Zone") == "Asia/Shanghai")
    }

    @Test
    func resolvesSystemAndFallback() {
        #expect(ClientIdentity.resolveTimezone(system: "Asia/Shanghai", mode: .system, manual: "Europe/London", auto: "Europe/Paris") == "Asia/Shanghai")
        #expect(ClientIdentity.resolveTimezone(system: "", mode: .system, manual: nil, auto: nil) == "America/Los_Angeles")
        #expect(ClientIdentity.resolveTimezone(system: "Nope/Zone", mode: .auto, manual: nil, auto: nil) == "America/Los_Angeles")
    }

    @Test
    func noteAutoTimezoneRejectsInvalid() {
        // 不污染本机存量：先备份、测完恢复。
        let saved = ClientIdentity.autoTimezone
        defer { ClientIdentity.autoTimezone = saved }
        #expect(ClientIdentity.noteAutoTimezone("Europe/Paris"))
        #expect(ClientIdentity.autoTimezone == "Europe/Paris")
        #expect(!ClientIdentity.noteAutoTimezone("Mars/Olympus"))
        #expect(!ClientIdentity.noteAutoTimezone(nil))
        #expect(!ClientIdentity.noteAutoTimezone("  "))
        #expect(ClientIdentity.autoTimezone == "Europe/Paris")
    }

    @Test
    func presetsAreValid() {
        #expect(!ClientIdentity.presets.isEmpty)
        #expect(ClientIdentity.presets.allSatisfy(ClientIdentity.isValidTimezone))
    }
}
