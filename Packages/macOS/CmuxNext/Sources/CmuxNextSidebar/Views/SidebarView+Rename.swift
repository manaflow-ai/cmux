extension SidebarViewComponents {
    /// Opens the group editor (cx-rcby); a name edit emits `.renameGroup`.
    public func beginRename(group id: GroupID) {
        // A group just created can reach the model before observation draws its row. Give the
        // editor its anchor now, even if the pointer held that change over the sidebar menu.
        // Otherwise an empty group looks abandoned and is deleted before it can be named.
        if list.groups[id] == nil, model.group(id) != nil {
            renderNow()
            list.releaseHeldModelChange()
        }
        list.inlineRename.begin(.group(id))
    }
}
