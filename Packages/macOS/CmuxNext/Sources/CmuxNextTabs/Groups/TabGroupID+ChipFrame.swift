public import AppKit

extension TabGroupID {
    /// This group's chip in `strip`, in screen coordinates, for popups that
    /// open beside it (the App's icon picker; the group editor computes the
    /// same frame). Nil when the strip is not in a window or draws no chip
    /// for the group. Not on `TabStripView`: its line budget is frozen.
    @MainActor
    public func chipFrameOnScreen(in strip: TabStripView) -> NSRect? {
        guard let chip = strip.groups.chips[self], let window = strip.window else { return nil }
        return window.convertToScreen(strip.tabsClip.convert(chip.frame, to: nil))
    }

    /// Opens the group editor bubble under this group's chip in `strip` now, or once the strip renders it.
    @MainActor
    public func openEditorWhenReady(in strip: TabStripView) {
        strip.groupEditor.requestOpen(self, in: strip)
    }

    /// Opens the group editor bubble under this group's header row in `list` now, or once the list lays it out.
    @MainActor
    public func openEditorWhenReady(in list: VerticalTabListView) {
        list.groupEditor.requestOpen(self, in: list)
    }

    /// Opens the group editor bubble in whichever tab bar (`verticalList` when visible, else `strip`) currently shows this group.
    @MainActor
    public func openEditorWhenReady(in strip: TabStripView, verticalList: VerticalTabListView?) {
        if let verticalList, !verticalList.isHiddenOrHasHiddenAncestor {
            verticalList.relayout()
            verticalList.groupEditor.requestOpen(self, in: verticalList)
        } else {
            strip.syncFromModel()
            strip.groupEditor.requestOpen(self, in: strip)
        }
    }
}
