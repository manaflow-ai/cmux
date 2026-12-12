import Foundation

extension DevSwitch {
    /// When the root tab bar's hide or show lands after the SwiftUI update that asked for it
    /// (CmuxMobileShell `TabBarVisibilityEnforcer`). Moving the bar lays the tab out again with a
    /// new safe area. `turn`: on the main queue's next turn, which is the same frame as the update
    /// in about two opens of three: the page a tap pushes is built, and built again for the new
    /// safe area, in one frame. `frame`: on the next frame, always: the two halves are two frames.
    public static let shellTabBarApply = DevSwitch("shell.tabBarApply", title: "Tab Bar Change After Update", default: "turn", [
        "turn": "On the main queue's next turn", "frame": "On the next frame",
    ])
}
