// Written by scripts/ci/ios_placeholder_bounds.py --write-known from
// cmux-next-ios/design/placeholders.json (known_over_bound, known_layout_shifts); do not edit by hand.
enum PlaceholderKnownOverBound {
    /// Placeholder id -> the item and pull request that removes it.
    static let ids: [String: String] = [
        "agentChats.connection.chip": "item 3 (conn-chip-ios-surfaces), cmux#54994",
        "browser.connection.chip": "item 3 (conn-chip-ios-surfaces), cmux#54994",
        "chat.connection.chip": "item 3 (conn-chip-ios-surfaces), cmux#54994",
        "chat.user.empty": "item 1b (ios-optimistic-send), cmux#54993",
        "cloud.chat.connecting": "item 3 (conn-chip-ios-surfaces), cmux#54994",
        "feed.connecting": "item 3 (conn-chip-ios-surfaces), cmux#54994",
        "simulator.connection.chip": "item 3 (conn-chip-ios-surfaces), cmux#54994",
        "status.connection.chip": "item 3 (conn-chip-ios-surfaces), cmux#54994",
        "tabgrid.terminal.unavailable": "item 1a (mobile-open-fast), cmux#54985",
        "workspaces.mac.connecting": "item 3 (conn-chip-ios-surfaces), cmux#53778",
    ]
    /// Flow -> its layout-shift ceiling (frames; the count may only fall) and the issue that fixes it.
    static let layoutShiftFlows: [String: (maxShiftFrames: Int, issue: String)] = [
        "offline-send": (maxShiftFrames: 4, issue: "https://github.com/manaflow-ai/cmux/issues/59189"),
    ]
}
