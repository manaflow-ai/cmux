import Foundation

extension DevSwitch {
    /// How the transcript and the composer's stack ride a change of the composer's height.
    ///
    /// `spring` (today). A typed or deleted line, or the draft cleared by a send, is drawn by the card
    /// at once and reached by the rows over the composer's spring: for about 0.4 s the card covers the
    /// newest row, or stands apart from it, by the change (22 pt a line). The slash list and the
    /// attachment strip are animated inside the composer only, while the stack's top is placed at once:
    /// the card is drawn up by the list's height for a frame and slides back down (309 pt for a full
    /// list), and a closing list drops onto the card.
    ///
    /// `together`, read once a launch: the rows take an unanimated height in the frame the card does,
    /// and a workspace tab moves the composer's stack to its new place on the list's rows and the strip,
    /// on the composer's spring (`WorkspaceTabAccessory`). Following, room the stack gives back with no
    /// animation goes first to rows that wait under it (`ChatKeyboardDock.updateInsets`).
    public static let chatComposerRide = DevSwitch("chat.composerRide", title: "Chat Rides Composer Height", default: "spring", [
        "spring": "Rows reach the card over the spring", "together": "Rows and stack move with the card",
    ])
}
