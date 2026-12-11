import Foundation

extension SidebarModel {
    /// `itemInfo` with the profile control applied: every account item
    /// carries `profileAvatar` and is named for the profile (its tooltip
    /// and VoiceOver label). A workspace item draws its color as its list
    /// row does (`SidebarItemInfo.showingColor`, the one color rule). What the bands draw.
    public var resolvedItemInfo: [LayoutItemID: SidebarItemInfo] {
        let (shows, style) = (showsColors, colorIndicator)
        var infos = itemInfo
        for (id, info) in infos where info.workspaceRow != nil {
            infos[id] = info.showingColor(showsColors: shows, style: style)
        }
        guard let avatar = profileAvatar else { return infos }
        for section in layout.sections {
            for item in section.items where item.ref == .builtIn(.account) {
                var info = infos[item.id] ?? SidebarBuiltIn.account.defaultInfo
                info.avatar = avatar
                info.title = avatar.name
                infos[item.id] = info
            }
        }
        return infos
    }
}
