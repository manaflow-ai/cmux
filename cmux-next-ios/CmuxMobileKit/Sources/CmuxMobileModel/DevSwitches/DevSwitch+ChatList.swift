import Foundation

extension DevSwitch {
    /// The agent chat's transcript list. `telegram` is the list built the way Telegram's `ListView`
    /// is (CmuxMobileAgentChat `TGListView`): upside down, rows placed by hand at exact heights, only
    /// the rows near the viewport as views, every change anchored. `current` is the collection view.
    public static let chatList = DevSwitch("chat.list", title: "Agent Chat List", default: "current", [
        "current": "Current (collection view)", "telegram": "Telegram-style list",
    ])
}
