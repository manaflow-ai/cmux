@testable import CmuxNextAccounts
import CmuxNextHomeModel
import CmuxNextPageContract
import Foundation
import Testing

/// Meet Chief's setup reads `_acpmux/account/readiness` as acpmux sends it.
struct SettingsHarnessesChiefSetupTests {
    @Test func readinessMapsByFamilyWithItsWays() throws {
        let reply = try JSONValue.parse(Data("""
        {"providers":[
          {"family":"github","state":"ready","label":"alex","ways":["device"]},
          {"family":"claude","state":"ready","label":"alex@example.com","ways":["browser","token","key"]},
          {"family":"opencode","state":"notInstalled","ways":["key"]},
          {"family":"codex","state":"signInRequired"}
        ]}
        """.utf8))
        let setups = SettingsHarnesses.chiefSetups(reply)
        #expect(setups["claude"] == ChiefHarnessSetup(state: "ready", label: "alex@example.com", ways: ["browser", "token", "key"]))
        #expect(setups["opencode"] == ChiefHarnessSetup(state: "notInstalled", ways: ["key"]))
        // An acpmux before `ways`: the ways it had.
        #expect(setups["codex"] == ChiefHarnessSetup(state: "signInRequired", ways: ["browser", "device"]))
        #expect(SettingsHarnesses.chiefSetups(.object([:])).isEmpty)
    }
}
