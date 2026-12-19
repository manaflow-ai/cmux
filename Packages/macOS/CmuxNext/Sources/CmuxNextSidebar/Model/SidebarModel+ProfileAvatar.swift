import Foundation

extension SidebarModel {
    /// `itemInfo` with the profile control applied: every account item
    /// carries `profileAvatar` and is named for the profile (its tooltip
    /// and VoiceOver label). Cached per `itemInfoRevision` so repeated reads
    /// (`updateBands`, renders) do not copy the dictionary or scan `layout.sections`.
    public var resolvedItemInfo: [LayoutItemID: SidebarItemInfo] {
        access(keyPath: \.itemInfo)
        access(keyPath: \.profileAvatar)
        guard let avatar = profileAvatar else { return itemInfo }
        access(keyPath: \.layout)
        if let cached = resolvedItemInfoCache, cached.revision == itemInfoRevision { return cached.infos }
        var infos = itemInfo
        for section in layout.sections {
            for item in section.items where item.ref == .builtIn(.account) {
                var info = infos[item.id] ?? SidebarBuiltIn.account.defaultInfo
                info.avatar = avatar
                info.title = avatar.name
                infos[item.id] = info
            }
        }
        resolvedItemInfoCache = (itemInfoRevision, infos)
        return infos
    }

    var observedProfilesRevision: UInt64 { access(keyPath: \.profiles); return profilesRevision }
    var observedLayoutRevision: UInt64 { access(keyPath: \.layout); return layoutRevision }
    var observedTransientTopItemsRevision: UInt64 { access(keyPath: \.transientTopItems); return transientTopItemsRevision }
    var observedItemInfoRevision: UInt64 {
        access(keyPath: \.itemInfo)
        access(keyPath: \.profileAvatar)
        access(keyPath: \.layout)
        return itemInfoRevision
    }
}
