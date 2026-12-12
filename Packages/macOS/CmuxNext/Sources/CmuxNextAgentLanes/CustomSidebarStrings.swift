import Foundation

/// The custom sidebar toggle's menu titles and refusal (CustomSidebar.xcstrings).
nonisolated enum CustomSidebarStrings {
    static var show: String { text("customSidebar.menu.show", "Show Custom Sidebar") }
    static var hide: String { text("customSidebar.menu.hide", "Hide Custom Sidebar") }
    static var none: String { text("customSidebar.none", "There is no custom sidebar.") }

    private static func text(_ key: String, _ english: String) -> String {
        Bundle.localizedModule.localizedString(forKey: key, value: english, table: "CustomSidebar")
    }
}
