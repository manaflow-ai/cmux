extension SidebarViewComponents {
    /// Opens the group editor; a name edit emits `.renameGroup`.
    public func beginRename(group id: GroupID) {
        list.inlineRename.begin(.group(id))
    }
}
