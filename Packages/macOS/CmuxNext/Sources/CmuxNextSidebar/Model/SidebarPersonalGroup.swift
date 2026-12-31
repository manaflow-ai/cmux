/// Where a personal group stands in a sidebar's list. Group actions name personal groups; the rows, the editors and the
/// document's ops name what the sidebar shows (`SidebarModel.groupID(personal:)`).
public enum SidebarPersonalGroup {
    /// The id `model` lists personal group `group` under, nil when it lists none.
    public static func shownID(_ group: String, in model: SidebarModel) -> GroupID? {
        let shown = model.groupID(personal: group)
        return model.group(shown) != nil ? shown : nil
    }

    /// That id while the group is folded; nil when it is open or not listed. A person's New Workspace in Group opens it
    /// first: a folded group draws no member, the active one neither, so the row asked for would not show and the press
    /// would read as dead (user, 2026-12-08).
    public static func foldedID(_ group: String, in model: SidebarModel) -> GroupID? {
        shownID(group, in: model).flatMap { model.group($0)?.isCollapsed == true ? $0 : nil }
    }
}
