import Foundation

extension DevSwitch {
    /// A following chat when the app comes back from the background. `chase` (today): the rows that
    /// came in while it was away are risen to by the follow's chase, whose display link does not run
    /// in the background, so the whole backlog is risen to in the first frames the reader sees.
    /// `atOnce`: the chat rests on its newest row when the app is seen again, as a tab that was off
    /// screen does.
    public static let chatForegroundLand = DevSwitch("chat.foregroundLand", title: "Chat Back From Background", default: "chase", [
        "chase": "Rise to the rows that came while away", "atOnce": "Rest on the newest row at once",
    ])
}
