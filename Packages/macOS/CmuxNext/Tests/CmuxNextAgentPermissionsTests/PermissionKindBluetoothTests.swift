@testable import CmuxNextAgentPermissions
import Foundation
import Testing

/// Bluetooth (iPhone Use's bluetooth driver, plans/cmux-next/iphone-use.md) is a grant of the cmux
/// Computer Use helper, asked through the same agent permission card: one wire name, its own
/// Privacy & Security list, no drag tile (macOS asks once), and a reason the check understands.
struct PermissionKindBluetoothTests {
    @Test func bluetoothIsTheHelpersGrantWithItsOwnList() {
        #expect(PermissionKind(rawValue: "bluetooth") == .bluetooth)
        #expect(PermissionKind.bluetooth.heldByComputerUseHelper)
        #expect(!PermissionKind.bluetooth.usesDragHelper)
        #expect(PermissionKind.bluetooth.grants == [.bluetooth])
        #expect(PermissionKind.bluetooth.settingsURL?.absoluteString.hasSuffix("?Privacy_Bluetooth") == true)
    }

    @Test func aPhoneReasonMatchesBluetooth() {
        let check = PermissionReasonCheck(kind: .bluetooth, reason: "Tap through Settings on your iPhone",
                                          prompt: "check the battery setting on my iPhone")
        #expect(check.verdict == .matches)
        #expect(PermissionReasonCheck(kind: .bluetooth, reason: "Read your bank statements",
                                      prompt: "fix the failing unit test in the parser").verdict == .unclear)
    }

    @Test func theCardHasATitleAndSummary() {
        let strings = PermissionStrings()
        #expect(strings.title(.bluetooth) == "Allow Bluetooth?")
        #expect(strings.summary(.bluetooth).contains("Bluetooth"))
    }
}
