import CmuxNextCompat
import Foundation
import WebKit

extension WebKitTab: BrowserProcessReporting {
    /// The WebContent process of this web view (`_webProcessIdentifier`,
    /// WebKit SPI; 0 before the first load or after the process ended).
    public var contentProcesses: BrowserContentProcesses {
        guard let pid = (webView.checkedValue(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value, pid > 0 else { return .none }
        return .pids([pid])
    }
}
