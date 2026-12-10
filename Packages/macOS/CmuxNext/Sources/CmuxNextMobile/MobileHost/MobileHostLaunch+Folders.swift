import Foundation

extension MobileHostLaunch {
    /// The person's `mobile.phoneFolderAccess` switch for hostd's `folders` service, exactly
    /// `{"type":"folder_access","enabled":true}` (or `false`) and a newline.
    static func phoneFolderAccessLine(enabled: Bool) -> Data {
        Data("{\"type\":\"folder_access\",\"enabled\":\(enabled)}\n".utf8)
    }
}
