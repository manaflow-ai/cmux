import XCTest

/// I29: a Mac whose cmux was signed out (its session ended on its own) reads "Signed out — sign in on the Mac"
/// on the phone instead of "Last seen" (PROTOCOL.md "Signed-out Mac"). Mock data with the MacBook Pro's
/// `signedOutAt` set (`CMUX_MOBILE_MOCK_SIGNED_OUT_MAC=1`), in light and in dark. See `UIStateCapture.swift`.
final class SignedOutMacCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let list = ["-cmux-mobile-tab", "workspaces"]
    private static let signedOut = ["CMUX_MOBILE_MOCK_SIGNED_OUT_MAC": "1"]

    @MainActor
    func testSignedOutMac() {
        let g = "I29 Signed-out Mac"
        capture([
            // The offline Mac's fold line: "MacBook Pro · Signed out — sign in on the Mac".
            Scene(group: g, id: "fold-signed-out", args: Self.list, env: Self.signedOut) { app in C.scrollDown(app, times: 2) },
            // Before: the same fold with no mark ("Last seen 2h ago").
            Scene(group: g, id: "fold-last-seen", args: Self.list) { app in C.scrollDown(app, times: 2) },
            // A tap on one of its rows: the alert says where to sign in.
            Scene(group: g, id: "row-alert-signed-out", args: Self.list, env: Self.signedOut) { app in
                C.steps([
                    { C.scrollDown(app, times: 2) },
                    { C.tap(C.any(app, "workspaces.fold.mbp"), "offline Mac fold") },
                    { C.scrollDown(app, times: 2) },
                    { C.tap(app.buttons["workspace.row.ws-zed"], "ws-zed row") },
                    { app.alerts.firstMatch.waitForExistence(timeout: 5) ? nil : "no offline alert" },
                ])
            },
        ])
    }
}
