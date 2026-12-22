import Foundation

extension SidebarModel {
    /// Next (+1) or previous (-1) profile, clamped at the ends. Returns
    /// false when there is none that way.
    @discardableResult
    public func stepProfile(by delta: Int) -> Bool {
        guard let target = ProfileBarLogic.step(from: activeProfileID, by: delta, in: profiles.map(\.id)) else { return false }
        send(.switchProfile(target))
        return true
    }

    /// `itemInfo` with the profile control applied, cached per `itemInfoRevision`.
    public var resolvedItemInfo: [LayoutItemID: SidebarItemInfo] {
        access(keyPath: \.itemInfo); access(keyPath: \.profileAvatar)
        guard let avatar = profileAvatar else { return itemInfo }
        access(keyPath: \.layout)
        if let cached = modelCaches.resolvedItemInfo, cached.revision == modelCaches.itemInfoRevision { return cached.infos }
        var infos = itemInfo
        for section in layout.sections {
            for item in section.items where item.ref == .builtIn(.account) {
                var info = infos[item.id] ?? SidebarBuiltIn.account.defaultInfo
                (info.avatar, info.title) = (avatar, avatar.name)
                infos[item.id] = info
            }
        }
        modelCaches.resolvedItemInfo = (modelCaches.itemInfoRevision, infos)
        return infos
    }
}
