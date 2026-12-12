import Foundation

extension DevSwitch {
    /// How a SwiftUI chat row's cell measures itself (`ChatRowCell.preferredLayoutAttributesFitting`).
    /// `content`: its content view is laid out and measured as it is. A cell just made is not laid
    /// out yet, its content view not the cell's width: a row that sizes itself against its
    /// container (a steered message's bubble) measured one letter wide, 4 to 40 times its height,
    /// and went back a pass later. `cell`: the cell is laid out first, as the off-screen measure's
    /// is. Read once a launch.
    public static let chatCellFit = DevSwitch("chat.cellFit", title: "Chat Cell Sizing", default: "content", [
        "content": "Measure the content view as it is", "cell": "Lay the cell out first",
    ])
}
