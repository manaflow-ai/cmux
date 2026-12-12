import Foundation

/// A drag's drop on the sidebar document.
extension SidebarDocStore {
    /// The code a pinned row dropped on or inside an archived group is refused with (the reducer's
    /// `PlanRefusal::Pinned`): the pin refusal's own code, so the words shown are that refusal's.
    nonisolated static let pinnedDropRefusal = "pinned"

    /// Drops `items` at `target` as one change and one undo step titled `title`.
    ///
    /// The reducer plans the drop on the document as shown (`sidebar_doc::plan`, its `drop` plan). Everywhere but on
    /// or inside an archived group the plan is the one move, sent as ``move(_:to:title:)`` sends it. On or inside an
    /// archived group it is more than one op: the rows join the group and the group stays archived, where the one move
    /// unarchives it (the rule of Move to Group in a menu and from the command line, which keep it). A pinned row
    /// dropped there is refused with the pin refusal's words and nothing is sent, so the list puts the rows back. A
    /// linked library that plans no drop answers no ops and no such refusal, and the drop is the one move, as before.
    public func drop(_ items: [String], to target: SidebarDocTarget, title: String) {
        guard !items.isEmpty else { return } // nothing placed yet to move (an adopt is on the way)
        switch plan(["plan": "drop", "items": items, "to": target.jsonObject]) {
        case let .success(ops) where ops.count > 1:
            let stamps = Self.roomOps(moving: items, into: target.section, room: newItemRoom(), records: settledRecords)
            send(ops: ops + stamps, title: title)
        case let .failure(refusal) where refusal.code == Self.pinnedDropRefusal:
            showIfPerson(SidebarDocSendRefusal(code: refusal.code))
        default:
            move(items, to: target, title: title)
        }
    }
}
