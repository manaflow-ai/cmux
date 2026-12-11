import Foundation

extension DevSwitch {
    /// When a SwiftUI chat row's cell checks the height measured for it off screen (the steady
    /// list's first-show check). `first`: on the cell's first sizing pass, in a window or not.
    /// `window`: only once the cell is in a window: a row that sizes itself against its container
    /// (a steered message's bubble) has none before, and measured one letter wide
    /// (`ChatRowCell.preferredLayoutAttributesFitting`). Read once a launch.
    public static let chatSeedCheck = DevSwitch("chat.seedCheck", title: "Chat First-Show Check", default: "first", [
        "first": "On the cell's first sizing pass", "window": "Once the cell is in a window",
    ])
}
