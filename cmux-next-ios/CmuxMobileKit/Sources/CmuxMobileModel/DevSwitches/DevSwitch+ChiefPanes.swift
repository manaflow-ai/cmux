import Foundation

extension DevSwitch {
    /// How the Chief tab shows Chief's own panes and tabs, the Mac's Home workspace less its chat
    /// dock (``ChiefArea``): not at all (today), or one of three prototypes to try by hand.
    /// A · Tabs sheet: a bar button lists Chief's tabs pane by pane; a tab opens full screen.
    /// B · Dock split: as on the Mac, the chat beside Chief's workspace on a wide display (iPhone
    /// Duo's inner one); on a phone the button opens Chief's workspace in its tab grid.
    /// C · Pane map: Chief's splits drawn as the Mac lays them out, tabs in each pane; a sheet on
    /// a phone, a column beside the chat on a wide display.
    public static let chiefPanes = DevSwitch("chief.panes", title: "Chief Panes & Tabs", default: "off", [
        "off": "Off (today)", "sheet": "A · Tabs sheet", "dock": "B · Dock split", "map": "C · Pane map",
    ])
}
