import Foundation
import Testing
@testable import CmuxNextMobile

/// Which paired phones get their own acpmux credential. Every paired phone does, whether or not the
/// account's phone list was read: Aziz's phone ran on hostd's shared dashboard token when that read
/// failed or came after its channel opened, and hostd refused his bypassPermissions chat (T45,
/// 2026-12-05). A paired machine gets none (it keeps its own grants); nothing is decided while
/// signed out or before the iPhone-connections setting is read; connections off ends every record.
@Suite struct MobileHostPhoneCredentialedTests {
    static let identity = "04" + String(repeating: "aa", count: 64)
    static let approval = "04" + String(repeating: "bb", count: 64)

    static func paired(_ id: String, kind: String = "phone") -> MobileHostPairRequest {
        MobileHostPairRequest(phoneDeviceID: id, name: id, identityKey: identity, approvalKey: approval, kind: kind)
    }

    @Test func everyPairedPhoneGetsACredentialListedOrNot() {
        var devices = MobileHostPairedDevices(userID: "u")
        devices.approve(Self.paired("phone-listed"), at: Date(timeIntervalSince1970: 5))
        devices.approve(Self.paired("phone-not-listed"), at: Date(timeIntervalSince1970: 6))
        devices.approve(Self.paired("mac-1", kind: "mac"), at: Date(timeIntervalSince1970: 7))
        #expect(devices.credentialed(connections: true, signedIn: true) == ["phone-listed", "phone-not-listed"],
                "the account's list unread, failed or without the phone: every paired phone gets one, a machine none")
    }

    @Test func connectionsOffEndsEveryRecord() {
        var devices = MobileHostPairedDevices(userID: "u")
        devices.approve(Self.paired("phone"), at: Date(timeIntervalSince1970: 5))
        #expect(devices.credentialed(connections: false, signedIn: true) == [])
    }

    @Test func nothingIsDecidedSignedOutOrBeforeTheSettingIsRead() {
        var devices = MobileHostPairedDevices(userID: "u")
        devices.approve(Self.paired("phone"), at: Date(timeIntervalSince1970: 5))
        #expect(devices.credentialed(connections: nil, signedIn: true) == nil, "the setting unread")
        #expect(devices.credentialed(connections: true, signedIn: false) == nil, "signed out")
    }
}
