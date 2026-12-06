import Foundation

extension MobileHostLaunch {
    /// The person's `mobile.phoneFolderAccess` switch for hostd's `folders` service, exactly
    /// `{"type":"folder_access","enabled":true}` (or `false`) and a newline.
    static func phoneFolderAccessLine(enabled: Bool) -> Data {
        Data("{\"type\":\"folder_access\",\"enabled\":\(enabled)}\n".utf8)
    }

    /// The person's `mobile.phoneAlerts` for an agent's ask on the phone (CMUX-2252), exactly
    /// `{"type":"phone_alerts","phone_alerts":"when_away"}` (`"always"` with `ringsAlways`) and a newline. hostd
    /// itself reads whether the person is at this Mac (cmux-mobile-host `presence.rs`).
    static func phoneAlertsLine(ringsAlways: Bool) -> Data {
        Data("{\"type\":\"phone_alerts\",\"phone_alerts\":\"\(ringsAlways ? "always" : "when_away")\"}\n".utf8)
    }
}
