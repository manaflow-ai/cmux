import Foundation

extension DevSwitch {
    /// How the Chief composer's "+" menu draws its row icons (CmuxConversationUI `SendMenuIconStyle`
    /// reads it, each time the menu opens): today's Messages artwork, or one of five prototypes to try by
    /// hand. Every style keeps the 54 pt icon slot and 66 pt row, so only the icons change.
    public static let chiefPlusMenuIcons = DevSwitch("chief.plusMenuIcons", title: "Chief + Menu Icons", default: "messages", [
        "messages": "Messages art (today)", "mono": "A · Mono symbols", "tinted": "B · Tinted symbols",
        "tiles": "C · Filled tiles", "glass": "D · Glass discs", "none": "E · Text only",
    ])
}
