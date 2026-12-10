import Foundation

/// The empty pages' copy (`EmptyWorkspaceView`, `DockEmptyView`), in Resources/Localizable.xcstrings.
extension LayoutStrings {
    /// The empty workspace's line when the first terminal did not start.
    static func emptyWorkspaceFailed(_ reason: String) -> String {
        String(format: String(localized: "emptyWorkspace.failed",
                              defaultValue: "The terminal did not start: %@\nPress Return to try again.", bundle: .localizedModule), reason)
    }
    static var dockEmptyTitle: String {
        String(localized: "layout.dockEmpty.title", defaultValue: "Nothing in the Dock", bundle: .localizedModule)
    }
    static var dockEmptySubtitle: String {
        String(localized: "layout.dockEmpty.subtitle",
               defaultValue: "Start a chat or a terminal here. Add controls to .cmux/dock.json to fill the Dock when it opens.",
               bundle: .localizedModule)
    }
    static var dockEmptyNewChat: String {
        String(localized: "layout.dockEmpty.newChat", defaultValue: "New Chat", bundle: .localizedModule)
    }
    static var dockEmptyNewTerminal: String {
        String(localized: "layout.dockEmpty.newTerminal", defaultValue: "New Terminal", bundle: .localizedModule)
    }
    static var dockEmptyDocs: String {
        String(localized: "layout.dockEmpty.docs", defaultValue: "Dock Docs", bundle: .localizedModule)
    }
    /// `shortcut`: the Toggle Right Dock shortcut as the menu shows it (⌥⌘B).
    static func dockEmptyHideHint(_ shortcut: String) -> String {
        String(format: String(localized: "layout.dockEmpty.hideHint", defaultValue: "%@ hides the Dock", bundle: .localizedModule), shortcut)
    }
}
