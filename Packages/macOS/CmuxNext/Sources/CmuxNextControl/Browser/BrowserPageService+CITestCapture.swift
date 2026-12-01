import Foundation

extension BrowserPageService {
    /// Whether this app may answer `browser.page.screenshot` for a page served from a loopback
    /// address: a CI test build rendering the webview gallery's fake pages (Leo, d-39f32830de:
    /// "Allow in CI test builds only"). A release build never may; a debug build may only when the
    /// CI script that launched it asked for it (`CMUX_NEXT_CI_TEST_CAPTURE=1`) and its socket runs
    /// in automation mode. Remote pages stay person-only in every build (``isLoopbackPageURL(_:)``).
    public static var ciTestCaptureAllowed: Bool { ciTestCaptureAllowed(in: ProcessInfo.processInfo.environment) }

    static func ciTestCaptureAllowed(in environment: [String: String]) -> Bool {
        #if DEBUG
        return environment["CMUX_NEXT_CI_TEST_CAPTURE"] == "1" && environment["CMUX_NEXT_SOCKET_MODE"] == "automation"
        #else
        return false
        #endif
    }
}
