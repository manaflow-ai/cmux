import Foundation

extension DevSwitch {
    /// Where the rows a chat opens on first land. A chat opens on its loading state with the empty chat's composer;
    /// when the history comes the composer collapses without motion, and the stack's new height reaches the
    /// transcript a frame or more after the rows were drawn: every row moves down with it in one frame (46 to
    /// 47 pt). `apart`: that, today's behavior. `resting`: while the history is on its way the composer is already
    /// drawn collapsed, as it will rest, so the rows are placed once (a chat that turns out to have no turns opens
    /// its composer then). `together`: the rows wait, undrawn, for the stack's next height (0.1 s at most). Read
    /// once a launch.
    public static let chatOpenLand = DevSwitch("chat.openLand", title: "Chat Open Landing", default: "apart", [
        "apart": "Rows draw as they arrive", "resting": "Composer rests while history loads", "together": "Rows wait for the composer",
    ])
}
