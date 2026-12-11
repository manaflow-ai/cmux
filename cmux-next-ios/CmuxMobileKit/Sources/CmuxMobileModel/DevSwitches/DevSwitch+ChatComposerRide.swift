import Foundation

extension DevSwitch {
    /// How the transcript rides a composer whose height changes without an animation of its own: a
    /// typed or deleted line, the draft cleared by a send, an attachment's strip coming or going.
    /// `spring` (today): the stack's new top is drawn at once and the rows reach it over the
    /// composer's spring, so for about 0.4 s the card covers the newest row (or stands apart from
    /// it) by the change: 22 pt a line, 74 pt for the strip. `together`: the rows move in the frame
    /// the card does. Changes the composer animates itself (collapsing, the slash list) ride its
    /// spring either way.
    public static let chatComposerRide = DevSwitch("chat.composerRide", title: "Chat Rides Composer Lines", default: "spring", [
        "spring": "Rows reach a typed line over the spring", "together": "Rows move with the card",
    ])
}
