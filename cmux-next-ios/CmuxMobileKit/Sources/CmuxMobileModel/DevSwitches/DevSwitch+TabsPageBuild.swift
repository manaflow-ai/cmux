import Foundation

extension DevSwitch {
    /// When a tab's page is built after the tabs screen that holds it comes on (CmuxMobileWorkspaces
    /// `SettledTabPage`; it acts only with `tabs.pageInsets` `settled` or `placed`). `with`: in the
    /// same frame, today's: the frame that starts a push builds the screen's bars, the composer and
    /// the chat's list together (62 to 74 ms of main-thread CPU on a reopen, the open bench
    /// 2026-12-11). `next`: the page's own views (a chat's list and rows) one frame later, so the
    /// two halves are two frames. In that one frame the page shows its background; the push has
    /// barely begun to bring it in. Read once a launch.
    public static let tabsPageBuild = DevSwitch("tabs.pageBuild", title: "Tab Page Build on Open", default: "with", [
        "with": "With the tabs screen, in one frame",
        "next": "In the frame after the tabs screen",
    ])
}
