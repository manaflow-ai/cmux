import Foundation

extension DevSwitch {
    /// The agent chat's transcript on the list built the way Telegram's `ListView` is
    /// (CmuxMobileAgentChat `TGListView`): upside down, rows placed by hand at exact heights, only
    /// the rows near the viewport as views, every change anchored. Off keeps the collection view.
    public static let chatTelegram = DevSwitch("chat.telegram", title: "Agent Chat: Telegram-style List", default: "off", [
        "off": "Off (collection view)", "on": "On",
    ])
}
