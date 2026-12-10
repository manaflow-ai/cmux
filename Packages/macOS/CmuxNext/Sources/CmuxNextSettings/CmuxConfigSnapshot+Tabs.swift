import Foundation

extension CmuxConfigSnapshot {
    /// The tab strip's `tabs.*` settings: the New Tab page, overflow, shell icons, vertical tabs, the lone chat tab and
    /// agent tab groups, each with its diagnostic.
    mutating func parseTabs(_ root: JSONValue) {
        take(NativeNewTabPageSetting.parse(root), \.nativeNewTabPage)
        take(TabOverflowSetting.parse(root), \.tabOverflow)
        take(TabShellIconThemeSetting.parse(root), \.tabShellIconTheme)
        take(VerticalTabsSetting.parse(root), \.verticalTabs)
        take(VerticalTabsSetting.parseExpandOnHover(root), \.verticalTabsExpandOnHover)
        take(LoneChatTabSetting.parse(root), \.hideLoneChatTab)
        take(AgentTabGroupsSetting.parse(root), \.agentTabGroups)
    }
}
