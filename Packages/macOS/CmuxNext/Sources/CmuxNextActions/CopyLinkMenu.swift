public import AppKit

extension NSMenu {
    /// A tab menu opened on an agent chat tab names its Copy Tab Link for what it copies: the
    /// chat's link (`<scheme>://session/<id>`, `LinkHandlers`), so the row reads Copy Chat Link
    /// (Leo, 2026-12-06: "FOR THE COPY LINKS WE SHOULD HAVE THEM BE NAMED/FUNCTIONALITY LINKED
    /// CONTEXTUALLY"; Rust `copy_links`).
    @discardableResult
    public func namingAgentChatLink() -> NSMenu {
        for item in items {
            item.submenu?.namingAgentChatLink()
            if ActionRegistry.menuRun(of: item)?.id == Self.copyTabLinkID { item.title = Self.copyChatLinkTitle }
        }
        return self
    }

    /// The tab menu's Copy Tab Link.
    public static let copyTabLinkID: ActionID = "palette.copySurfaceLink"

    /// Copy Tab Link's title on an agent chat tab.
    public static var copyChatLinkTitle: String {
        String(localized: "menu.tab.copyChatLink", defaultValue: "Copy Chat Link", bundle: .localizedModule)
    }
}
