import Foundation

extension DevSwitch {
    /// PROTOTYPE: where team switching lives on the wide layout (iPhone Duo's inner display, iPad),
    /// where the Teams drawer slid over the Workspaces list, a second sidebar beside the first.
    /// Phones and the folded Duo keep the drawer whatever this says (`WideTeams`).
    public static let duoTeams = DevSwitch("duo.teams", title: "Teams on Wide Displays", default: "drawer", [
        "drawer": "Drawer (today)", "settings": "In Settings", "tab": "Teams tab", "menu": "Team menu",
    ])
}
