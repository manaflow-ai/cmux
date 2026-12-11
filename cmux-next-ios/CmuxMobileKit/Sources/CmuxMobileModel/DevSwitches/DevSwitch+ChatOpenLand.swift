import Foundation

extension DevSwitch {
    /// When the rows a chat opens on are first drawn (`ChatTranscriptController.holdOpeningRows`).
    /// `apart`: as they arrive, on the composer's height as the transcript knows it then; the
    /// composer's own height lands a frame or more later and every row moves with it in one frame
    /// (46 to 47 pt). `together`: the rows wait, undrawn, for the composer's height (0.1 s at
    /// most) and are first drawn where they rest. Read once a launch.
    public static let chatOpenLand = DevSwitch("chat.openLand", title: "Chat Open Landing", default: "apart", [
        "apart": "Rows draw as they arrive", "together": "Rows wait for the composer",
    ])
}
