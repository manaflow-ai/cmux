import Foundation

extension DevSwitch {
    /// A tab page beside the one on screen stops following its stream change by change, and a tab's
    /// dock still keeps its wait when the tab's title changes. Off is how the tabs ran before.
    public static let tabsHiddenPause = DevSwitch("tabs.hiddenPause", title: "Pause Hidden Tab Pages", default: "off", [
        "off": "Off (as before)", "on": "On",
    ])
}
