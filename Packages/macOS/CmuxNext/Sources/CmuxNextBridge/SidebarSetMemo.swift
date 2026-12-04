public import CmuxNextSidebar

/// What a window last set on its sidebar model (`SidebarModel.setSections`), so a set of equal rows arranged alike is
/// skipped: each set arranges and compares every row (the document's marks call over all of them, each row's item), and
/// one New Workspace asked for two equal ones after its first (the daemon's row that takes the stand-in's place, then
/// the forget of the create's row), at 1,200 workspaces as at 200.
@MainActor public struct SidebarSetMemo {
    /// The rows; the document projection (`shownChanges`), the space, the spaces there are and the band they were
    /// arranged by; the model's `contentRevision` after the set (a fold, a row patch or an edit written since moves it).
    private var last: (sections: [SidebarRowSection], shown: UInt64?, room: String?, spaces: Set<String>?, elsewhere: Set<String>?, revision: UInt64)?
    /// The sets run (tests count them per change).
    public private(set) var sets = 0

    public init() {}

    /// Sets `sections` on `model` unless they equal the last set and nothing that arranges them changed since:
    /// `elsewhere` is the band groups the window leaves out (`SidebarDocProjection.bandGroupsNotListedHere`).
    public mutating func set(_ sections: [SidebarRowSection], on model: SidebarModel, elsewhere: Set<String>?) {
        let (shown, room, spaces) = (model.docDrag?.document?.shownChanges, model.docDrag?.room, model.docDrag?.spaces)
        if model.arrangementIsCurrent, let last, last.revision == model.contentRevision, last.shown == shown, last.room == room,
           last.spaces == spaces, last.elsewhere == elsewhere, last.sections == sections { return }
        sets += 1
        model.setSections(sections)
        last = (sections, shown, room, spaces, elsewhere, model.contentRevision)
    }
}
