import Foundation

extension InternalSettings {
    // MARK: The chat's Jump to top

    /// `UserDefaults` key: how the agent chat's Jump to top reaches the chat's first turn.
    public static let chatJumpTopKey = "cmuxMobile.internal.chatJumpTop"
    /// The choice when nothing is stored: every build's, through each older page.
    public static let chatJumpTopDefault = "pages"
    /// What the section offers, in picker order. `pages`: the list goes on through each older
    /// page. `swap`: the chat's first page is read ahead and kept, and the jump is one motion onto it.
    public static let chatJumpTops: [(value: String, title: String)] = [
        ("pages", "Through each older page"),
        ("swap", "One motion onto the first page"),
        ("fade", "Rows left dissolve, first page settles in"),
        ("cut", "Cut, first page settles in"),
    ]

    /// The stored choice, where the section is offered and the value is one it offers.
    public static func chatJumpTop(in defaults: UserDefaults = .standard, available: Bool = isAvailable) -> String? {
        guard available, let value = defaults.string(forKey: chatJumpTopKey),
              chatJumpTops.contains(where: { $0.value == value }) else { return nil }
        return value
    }
}
