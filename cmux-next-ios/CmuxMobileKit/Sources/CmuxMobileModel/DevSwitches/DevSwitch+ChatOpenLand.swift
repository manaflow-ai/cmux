import Foundation

extension DevSwitch {
    /// When the rows a chat opens on are first drawn (`ChatTranscriptController.holdOpeningRows`).
    /// `apart`: as they arrive, on the empty chat's composer; the composer then takes its
    /// collapsed place without motion and every row moves down with it in one frame (46 to 47 pt).
    /// `together`: the rows wait, undrawn, for the composer's place (6 frames at most) and are
    /// first drawn where they rest. Read once a launch.
    public static let chatOpenLand = DevSwitch("chat.openLand", title: "Chat Open Landing", default: "apart", [
        "apart": "Rows draw as they arrive", "together": "Rows wait for the composer",
    ])
}
