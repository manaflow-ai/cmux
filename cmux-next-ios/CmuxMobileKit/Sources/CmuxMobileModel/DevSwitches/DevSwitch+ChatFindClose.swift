import Foundation

extension DevSwitch {
    /// Find in Chat's Done with the keyboard up. `remove`: the bar and its field leave in the update
    /// that gives the keyboard up, and the transcript under the keyboard goes down in one frame (the
    /// scroll bench, 2026-12-11: 294 pt, following or reading above). `resign`: the field gives the
    /// keyboard up while it is still in the window and the bar leaves once it has
    /// (`AgentChatSurface.closeFind`).
    public static let chatFindClose = DevSwitch("chat.findClose", title: "Chat Find Close", default: "remove", [
        "remove": "Remove the bar with the keyboard up", "resign": "Give the keyboard up, then remove the bar",
    ])
}
