import Foundation

extension MobileHostLaunch {
    /// The person's `mobile.phoneFolderAccess` switch for hostd's `folders` service, exactly
    /// `{"type":"folder_access","enabled":true}` (or `false`) and a newline.
    static func phoneFolderAccessLine(enabled: Bool) -> Data {
        Data("{\"type\":\"folder_access\",\"enabled\":\(enabled)}\n".utf8)
    }

    /// Where the person is, for an agent's ask on the phone (CMUX-2252), exactly
    /// `{"type":"presence","away":true,"phone_alerts":"when_away"}` (or `false`; `"always"` with `ringsAlways`, the
    /// person's `mobile.phoneAlerts` `always`) and a newline.
    static func presenceLine(away: Bool, ringsAlways: Bool) -> Data {
        let alerts = ringsAlways ? "always" : "when_away"
        return Data("{\"type\":\"presence\",\"away\":\(away),\"phone_alerts\":\"\(alerts)\"}\n".utf8)
    }
}
