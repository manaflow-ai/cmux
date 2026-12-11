import Foundation

extension DevSwitch {
    /// When the root tab bar's hide or show lands after the SwiftUI update that asked for it
    /// (CmuxMobileShell `TabBarVisibilityEnforcer`). Moving the bar lays the tab out again with a
    /// new safe area. `turn`: on the main queue's next turn, which is the same frame as the update
    /// in about two opens of three: the page a tap pushes is built, and built again for the new
    /// safe area, in one frame. `frame`: on the next frame, always: the two halves are two frames.
    /// `afterPage`: a show on the next frame, a hide one frame after that. With `tabs.pageInsets`
    /// `placed` the page a push brings is built in the frame after the update, and moving the bar in
    /// that frame ran the whole build inside the bar's own layout (`setTabBarHidden` lays the tab
    /// container out at once: 52 ms of a 62 to 74 ms frame, the open bench 2026-12-11). One frame
    /// later the page is built and committed, and the bar's layout is only the tab's new safe area.
    public static let shellTabBarApply = DevSwitch("shell.tabBarApply", title: "Tab Bar Change After Update", default: "turn", [
        "turn": "On the main queue's next turn", "frame": "On the next frame",
        "afterPage": "Show on the next frame, hide a frame later",
    ])
}
