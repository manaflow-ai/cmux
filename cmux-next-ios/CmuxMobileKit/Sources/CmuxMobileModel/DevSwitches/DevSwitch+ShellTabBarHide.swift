import Foundation

extension DevSwitch {
    /// When the root tab bar hides for a workspace page pushed over the list (CmuxMobileShell
    /// `TabBarEarlyHide`). `after`: once SwiftUI's update that built the page is over, so the page is
    /// built for the bar's safe area and then built again for the screen without it, in the frame
    /// of the tap. `before`: as the path grows, before that update, so the page is built once.
    public static let shellTabBarHide = DevSwitch("shell.tabBarHide", title: "Tab Bar Hide on Push", default: "after", [
        "after": "After the page is built", "before": "Before the page is built",
    ])
}
