import Foundation

extension DevSwitch {
    /// PROTOTYPE: where team switching lives (`WideTeams`), on every layout. The drawer was a second
    /// sidebar beside the Workspaces list on a wide window (iPhone Duo's inner display, iPad), and on
    /// a phone its edge swipe took the rightward swipe rows could use for leading swipe actions. The
    /// default is the team menu with the team list in Settings.
    public static let duoTeams = DevSwitch("duo.teams", title: "Team Switcher", default: "menu", [
        "menu": "Team menu and Settings list", "drawer": "Drawer (old)", "settings": "In Settings only", "tab": "Teams tab",
    ])
}
